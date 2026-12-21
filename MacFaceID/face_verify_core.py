"""Shared YuNet + SFace verification core used by verify_face.py (PAM/CLI) and verify_worker.py (Glance warm worker)."""

from datetime import datetime
import getpass
import os
import pwd
import time

os.environ.setdefault("OPENCV_LOG_LEVEL", "FATAL")
import cv2

try:
    cv2.utils.logging.setLogLevel(cv2.utils.logging.LOG_LEVEL_ERROR)
except Exception:
    pass

import numpy as np

from face_profiles import enabled_template_specs
from ir_camera import (
    IRCaptureStream,
    is_lid_closed,
    read_camera_preference,
    resolve_ir_capture_binary,
)

LOG_FILE = "/tmp/macfaceid.log"


def log(msg):
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    entry = f"[{timestamp}] {msg}"
    try:
        with open(LOG_FILE, "a") as f:
            f.write(entry + "\n")
    except Exception:
        pass


def resolve_username(raw_user=None):
    username = None
    if raw_user and raw_user not in ("root", "None", ""):
        username = raw_user
    if not username:
        username = os.environ.get("SUDO_USER")
    if not username:
        username = os.environ.get("USER")
    if not username or username == "root":
        try:
            st = os.stat("/dev/console")
            console_name = pwd.getpwuid(st.st_uid).pw_name
            if console_name and console_name != "root":
                username = console_name
        except Exception:
            pass
    if not username or username == "root":
        username = getpass.getuser()
    return username


def resolve_home_dir(username):
    try:
        return pwd.getpwnam(username).pw_dir
    except Exception:
        return os.path.expanduser("~")


def resolve_models_dir(script_dir, username=None):
    home = os.path.expanduser("~")
    pw_dir = resolve_home_dir(username) if username else home
    candidates = [
        os.path.join(script_dir, "models"),
        os.path.join(pw_dir, ".macfaceid", "models"),
        os.path.join(home, ".macfaceid", "models"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/models",
        "/Applications/FaceScanner.app/Contents/Resources/MacFaceID/models",
    ]
    for m_dir in candidates:
        if os.path.exists(os.path.join(m_dir, "face_detection_yunet_2023mar.onnx")) and \
           os.path.exists(os.path.join(m_dir, "face_recognition_sface_2021dec.onnx")):
            return m_dir
    return candidates[0]


def create_models(model_dir):
    detector = cv2.FaceDetectorYN.create(
        os.path.join(model_dir, "face_detection_yunet_2023mar.onnx"),
        "", (320, 320), score_threshold=0.30,
    )
    recognizer = cv2.FaceRecognizerSF.create(
        os.path.join(model_dir, "face_recognition_sface_2021dec.onnx"), "",
    )
    return detector, recognizer


def load_active_profiles(username, script_dir):
    home = os.path.expanduser("~")
    pw_dir = resolve_home_dir(username)
    candidate_template_dirs = [
        os.path.join(pw_dir, ".macfaceid", "templates"),
        os.path.join(home, ".macfaceid", "templates"),
        os.path.join(script_dir, "templates"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/templates",
        "/Applications/FaceScanner.app/Contents/Resources/MacFaceID/templates",
    ]
    all_profiles, template_specs = enabled_template_specs(username, candidate_template_dirs)
    if not template_specs:
        return all_profiles, [], 0

    loaded_profiles = []
    total_vectors = 0
    for pid, pname, t_path in template_specs:
        try:
            raw_template = np.load(t_path)
            if raw_template.ndim == 1:
                vectors = [raw_template.reshape(1, 128).astype(np.float32)]
            elif raw_template.ndim == 2 and raw_template.shape[1] == 128:
                vectors = [raw_template[i:i + 1, :].astype(np.float32) for i in range(raw_template.shape[0])]
            else:
                vectors = [raw_template.astype(np.float32)]
            if vectors:
                loaded_profiles.append((pid, pname, vectors))
                total_vectors += len(vectors)
        except Exception as e:
            log(f"Warning: Error loading template {t_path}: {e}")

    return all_profiles, loaded_profiles, total_vectors


def _open_rgb_capture():
    c = cv2.VideoCapture(0, cv2.CAP_AVFOUNDATION)
    if not c.isOpened():
        c = cv2.VideoCapture(0)
    return c


def verify_with_models(
    detector,
    recognizer,
    username,
    script_dir,
    timeout=6.0,
    threshold=0.30,
    edge_light_threshold=-1.0,
    source_pref=None,
    cancel_event=None,
    on_edge_light=None,
    on_status=None,
):
    """Run one face-verification cycle using preloaded models. Returns (exit_code, matched_profile_name, detail)."""
    log(f"Starting verification for user: {username}")
    all_profiles, loaded_profiles, total_vectors = load_active_profiles(username, script_dir)
    if not loaded_profiles:
        if all_profiles:
            msg = f"All {len(all_profiles)} enrolled face profile(s) for {username} are disabled."
        else:
            msg = f"No face template found for {username}."
        log(f"Error: {msg}")
        return 2, None, msg
    log(f"Active profiles: {len(loaded_profiles)}, total embeddings: {total_vectors}")

    if source_pref not in ("auto", "ir", "rgb"):
        source_pref, _ = read_camera_preference(username)

    ir_bin = resolve_ir_capture_binary()
    try_ir = False
    fallback_to_rgb = False
    if source_pref == "ir":
        try_ir = bool(ir_bin)
    elif source_pref == "auto":
        if ir_bin and not is_lid_closed():
            try_ir = True
            fallback_to_rgb = True

    log(f"Opening camera (pref={source_pref}, ir={try_ir}, timeout={timeout}s, match_threshold={threshold}, edge_light={edge_light_threshold})...")
    cam_start = time.time()
    cap = None
    active_is_ir = False

    if try_ir:
        ir_cap = IRCaptureStream(binary_path=ir_bin)
        if ir_cap.isOpened() and ir_cap.wait_for_ready(timeout=1.1):
            cap = ir_cap
            active_is_ir = True
        else:
            ir_cap.release()
            if source_pref == "ir":
                log("Cannot open Windows Hello IR camera")
                return 2, None, "Cannot open Windows Hello IR camera"
            log("Windows Hello IR stream unavailable; falling back to RGB webcam.")

    if cancel_event is not None and cancel_event.is_set():
        if cap is not None:
            cap.release()
        return 143, None, "cancelled"

    if cap is None:
        cap = _open_rgb_capture()
        if not cap.isOpened():
            log("Cannot open camera")
            return 2, None, "Cannot open camera"

    cam_init_time = time.time() - cam_start
    log(f"Camera opened ({'Windows Hello IR' if active_is_ir else 'RGB'}) in {cam_init_time:.2f}s. Active scanning started.")

    # Use frame 1 immediately in IR mode (already illuminated by ir_capture); warm RGB briefly for auto-exposure.
    pending_first_frame = None
    if active_is_ir:
        ret, f0 = cap.read(timeout=0.35)
        if ret and f0 is not None and f0.shape[0] > 0:
            pending_first_frame = f0
            h, w, _ = f0.shape
            detector.setInputSize((w, h))
        else:
            detector.setInputSize((640, 360))
    else:
        f_rgb = None
        for _ in range(2):
            if cancel_event is not None and cancel_event.is_set():
                cap.release()
                return 143, None, "cancelled"
            ret, fw = cap.read()
            if ret and fw is not None and fw.shape[0] > 0:
                f_rgb = fw
        if f_rgb is not None:
            h, w, _ = f_rgb.shape
            detector.setInputSize((w, h))
            pending_first_frame = f_rgb
        else:
            detector.setInputSize((640, 480))

    if on_status:
        on_status("📷 Verifying Face ID...", "\r")

    start_time = time.time()
    frame_count = 0
    best_score_seen = -1.0
    dark_samples = 0
    edge_lit = False
    ir_clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))
    gamma_table = np.array([((i / 255.0) ** (1.0 / 1.6)) * 255 for i in range(256)]).astype("uint8")
    did_rgb_fallback = False

    try:
        while time.time() - start_time < timeout:
            if cancel_event is not None and cancel_event.is_set():
                return 143, None, "cancelled"

            elapsed = time.time() - start_time
            if active_is_ir and fallback_to_rgb and not did_rgb_fallback:
                remaining = timeout - elapsed
                if elapsed >= min(timeout * 0.55, 2.2) and remaining >= 1.5:
                    log(f"No IR match after {elapsed:.2f}s; switching to RGB webcam fallback...")
                    cap.release()
                    rgb_cap = _open_rgb_capture()
                    if rgb_cap.isOpened():
                        cap = rgb_cap
                        active_is_ir = False
                        did_rgb_fallback = True
                        pending_first_frame = None
                        fw = None
                        for _ in range(2):
                            rw, ftmp = cap.read()
                            if rw and ftmp is not None and ftmp.shape[0] > 0:
                                fw = ftmp
                        if fw is not None:
                            h, w, _ = fw.shape
                            detector.setInputSize((w, h))
                            pending_first_frame = fw
                    else:
                        did_rgb_fallback = True
                        break

            if pending_first_frame is not None:
                ret, frame = True, pending_first_frame
                pending_first_frame = None
            elif active_is_ir:
                ret, frame = cap.read_fresh(timeout=0.25)
            else:
                ret, frame = cap.read()

            if not ret or frame is None:
                time.sleep(0.015)
                continue

            frame_count += 1

            # Edge Light applies only to visible RGB cameras; Windows Hello IR already illuminates invisibly.
            if (not active_is_ir) and edge_light_threshold > 0.0 and not edge_lit:
                small = cv2.resize(frame, (32, 18), interpolation=cv2.INTER_AREA)
                gray = cv2.cvtColor(small, cv2.COLOR_BGR2GRAY)
                luma = float(gray.mean()) / 255.0
                if luma < edge_light_threshold:
                    dark_samples += 1
                    if dark_samples >= 2:
                        edge_lit = True
                        log(f"Low light detected (luma={luma:.3f} < {edge_light_threshold:.3f}) -> triggering Edge Light")
                        if on_edge_light:
                            on_edge_light()
                        time.sleep(0.12)
                else:
                    dark_samples = 0

            detect_frame = frame
            _, faces = detector.detect(detect_frame)
            if faces is None or len(faces) == 0:
                if active_is_ir:
                    gray_ir = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
                    detect_frame = cv2.cvtColor(ir_clahe.apply(gray_ir), cv2.COLOR_GRAY2BGR)
                    _, faces = detector.detect(detect_frame)
                else:
                    boosted = cv2.LUT(frame, gamma_table)
                    _, faces = detector.detect(boosted)

            if faces is not None and len(faces) > 0:
                sorted_faces = sorted(faces, key=lambda f: f[2] * f[3], reverse=True)
                for idx, face in enumerate(sorted_faces):
                    conf = face[-1]
                    face_align = recognizer.alignCrop(frame, face)
                    face_feature = recognizer.feature(face_align)

                    score = -1.0
                    matched_profile_name = None
                    for _, pname, vectors in loaded_profiles:
                        for tmpl in vectors:
                            s = float(recognizer.match(tmpl, face_feature, cv2.FaceRecognizerSF_FR_COSINE))
                            if s > score:
                                score = s
                                matched_profile_name = pname

                    if active_is_ir and score < threshold and detect_frame is not frame:
                        c_align = recognizer.alignCrop(detect_frame, face)
                        c_feat = recognizer.feature(c_align)
                        for _, pname, vectors in loaded_profiles:
                            for tmpl in vectors:
                                s = float(recognizer.match(tmpl, c_feat, cv2.FaceRecognizerSF_FR_COSINE))
                                if s > score:
                                    score = s
                                    matched_profile_name = pname

                    if score > best_score_seen:
                        best_score_seen = score

                    cam_tag = "IR" if active_is_ir else "RGB"
                    log(f"Frame #{frame_count} [{cam_tag}]: Face {idx} (det_conf={conf:.2f}, area={face[2]*face[3]:.0f}, profile='{matched_profile_name}') -> match_score={score:.4f}")

                    if score >= threshold:
                        log(f"SUCCESS [{cam_tag}]: Face verified! Profile='{matched_profile_name}', Score {score:.4f} >= {threshold} (took {time.time()-start_time:.2f}s active scan)")
                        if on_status:
                            on_status("\033[2K\r✓ Face ID verified.", "\n")
                        return 0, matched_profile_name, "matched"

            if not active_is_ir:
                time.sleep(0.015)
    finally:
        try:
            cap.release()
        except Exception:
            pass

    log(f"FAILURE: Face verification timed out after {timeout:.1f}s. Frames checked: {frame_count}, Best score seen: {best_score_seen:.4f}")
    if on_status:
        on_status("\033[2K\r", "")
    return 1, None, "no_match"
