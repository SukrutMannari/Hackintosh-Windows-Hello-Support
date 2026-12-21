import sys
sys.dont_write_bytecode = True
import os
os.environ["OPENCV_LOG_LEVEL"] = "FATAL"
import cv2
try:
    cv2.utils.logging.setLogLevel(cv2.utils.logging.LOG_LEVEL_ERROR)
except Exception:
    pass
import numpy as np
import time
import signal
from datetime import datetime
import getpass
import pwd

LOG_FILE = "/tmp/macfaceid.log"

def log(msg):
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    entry = f"[{timestamp}] {msg}"
    try:
        with open(LOG_FILE, "a") as f:
            f.write(entry + "\n")
    except Exception:
        pass

def status(msg, end="\n"):
    try:
        if sys.stdout.isatty():
            sys.stdout.write(msg + end)
            sys.stdout.flush()
        else:
            with open("/dev/tty", "w") as tty:
                tty.write(msg + end)
                tty.flush()
    except Exception:
        pass

def main():
    username = None
    if len(sys.argv) > 1 and sys.argv[1] not in ("root", "None", ""):
        username = sys.argv[1]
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

    script_dir = os.path.dirname(os.path.abspath(__file__))
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    from face_profiles import enabled_template_specs
    from ir_camera import IRCaptureStream, is_ir_camera_available, is_lid_closed, read_camera_preference

    home = os.path.expanduser("~")
    try:
        pw_dir = pwd.getpwnam(username).pw_dir
    except Exception:
        pw_dir = home

    candidate_template_dirs = [
        os.path.join(pw_dir, ".macfaceid", "templates"),
        os.path.join(home, ".macfaceid", "templates"),
        os.path.join(script_dir, "templates"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/templates",
        "/Applications/FaceScanner.app/Contents/Resources/MacFaceID/templates",
    ]

    all_profiles, template_specs = enabled_template_specs(username, candidate_template_dirs)

    log(f"Starting verification for user: {username}")

    if not template_specs:
        if all_profiles:
            log(f"Error: All {len(all_profiles)} enrolled face profile(s) for {username} are disabled.")
        else:
            log(f"Error: No face template found for {username} in candidate dirs: {candidate_template_dirs}")
        sys.exit(2)

    loaded_profiles = []
    total_vectors = 0
    for pid, pname, t_path in template_specs:
        try:
            raw_template = np.load(t_path)
            if raw_template.ndim == 1:
                vectors = [raw_template.reshape(1, 128).astype(np.float32)]
            elif raw_template.ndim == 2:
                if raw_template.shape[1] == 128:
                    vectors = [raw_template[i:i+1, :].astype(np.float32) for i in range(raw_template.shape[0])]
                else:
                    vectors = [raw_template.astype(np.float32)]
            else:
                vectors = [raw_template.astype(np.float32)]
            if vectors:
                loaded_profiles.append((pid, pname, vectors))
                total_vectors += len(vectors)
                log(f"Loaded {len(vectors)} embedding(s) for profile '{pname}' ({pid}) from {t_path}")
        except Exception as e:
            log(f"Warning: Error loading template {t_path}: {e}")

    if not loaded_profiles:
        log(f"Error: Failed to load any valid face template for {username}")
        sys.exit(2)
    log(f"Active profiles: {len(loaded_profiles)}, total embeddings: {total_vectors}")

    # Timeout setup (default 7.0s)
    try:
        timeout = float(sys.argv[2]) if len(sys.argv) > 2 else 7.0
    except (ValueError, IndexError):
        timeout = 7.0

    # Match threshold: default 0.30 (SFace threshold for reliable webcam recognition)
    threshold = 0.30
    if len(sys.argv) > 3:
        try:
            threshold = float(sys.argv[3])
        except ValueError:
            pass

    # Optional Edge Light luma threshold from GlanceSettings (0..1, or <=0 if disabled)
    edge_light_threshold = -1.0
    try:
        edge_light_threshold = float(os.environ.get("GLANCE_EDGE_LIGHT_THRESHOLD", "-1.0"))
    except ValueError:
        edge_light_threshold = -1.0

    # Load Models
    candidate_model_dirs = [
        os.path.join(pw_dir, ".macfaceid", "models"),
        os.path.join(home, ".macfaceid", "models"),
        os.path.join(script_dir, "models"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/models",
        "/Applications/FaceScanner.app/Contents/Resources/MacFaceID/models",
    ]
    model_dir = candidate_model_dirs[0]
    for m_dir in candidate_model_dirs:
        if os.path.exists(os.path.join(m_dir, "face_detection_yunet_2023mar.onnx")) and \
           os.path.exists(os.path.join(m_dir, "face_recognition_sface_2021dec.onnx")):
            model_dir = m_dir
            break

    detector = cv2.FaceDetectorYN.create(
        os.path.join(model_dir, "face_detection_yunet_2023mar.onnx"),
        "", (320, 320), score_threshold=0.30
    )
    recognizer = cv2.FaceRecognizerSF.create(
        os.path.join(model_dir, "face_recognition_sface_2021dec.onnx"), ""
    )

    source_pref, _preferred_cam_id = read_camera_preference(username)
    use_ir = False
    fallback_to_rgb = False
    if source_pref == "ir":
        use_ir = is_ir_camera_available()
    elif source_pref == "auto":
        if not is_lid_closed() and is_ir_camera_available():
            use_ir = True
            fallback_to_rgb = True

    def open_rgb_capture():
        c = cv2.VideoCapture(0, cv2.CAP_AVFOUNDATION)
        if not c.isOpened():
            c = cv2.VideoCapture(0)
        return c

    log(f"Opening camera (pref={source_pref}, ir={use_ir}, timeout={timeout}s, match_threshold={threshold}, edge_light={edge_light_threshold})...")
    cam_start = time.time()
    cap = None
    active_is_ir = False

    if use_ir:
        ir_cap = IRCaptureStream()
        if ir_cap.isOpened() and ir_cap.wait_for_ready(timeout=1.5):
            cap = ir_cap
            active_is_ir = True
        else:
            ir_cap.release()
            if source_pref == "ir":
                log("Cannot open Windows Hello IR camera")
                sys.exit(2)
            log("Windows Hello IR stream unavailable; falling back to RGB webcam.")

    if cap is None:
        cap = open_rgb_capture()
        if not cap.isOpened():
            log("Cannot open camera")
            sys.exit(2)

    def handle_sigterm(_signum, _frame):
        try:
            if cap is not None:
                cap.release()
        except Exception:
            pass
        sys.exit(143)

    signal.signal(signal.SIGTERM, handle_sigterm)
    signal.signal(signal.SIGINT, handle_sigterm)

    cam_init_time = time.time() - cam_start
    log(f"Camera opened ({'Windows Hello IR' if active_is_ir else 'RGB'}) in {cam_init_time:.2f}s. Warming up sensors...")

    # Warm up: IR emitter stabilizes within 1-2 frames; RGB needs 3 frames for auto-exposure.
    warmup_count = 1 if active_is_ir else 3
    frame = None
    for _ in range(warmup_count):
        ret, frame = cap.read()
        if not ret:
            time.sleep(0.05)

    if frame is not None and frame.shape[0] > 0:
        h, w, _ = frame.shape
        detector.setInputSize((w, h))
        log(f"Sensors ready ({'IR' if active_is_ir else 'RGB'}). Frame resolution: {w}x{h}. Active scanning started.")
    else:
        log("Warning: could not get initial frame dimensions, using 640x480")
        detector.setInputSize((640, 480))

    # User-facing prompt in terminal
    status("📷 Verifying Face ID...", end="\r")

    # START THE SCANNING TIMEOUT HERE (after camera is fully warmed up)
    start_time = time.time()
    frame_count = 0
    best_score_seen = -1.0
    dark_samples = 0
    edge_lit = False
    ir_clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))
    did_rgb_fallback = False

    try:
        while time.time() - start_time < timeout:
            elapsed = time.time() - start_time
            if active_is_ir and fallback_to_rgb and not did_rgb_fallback:
                remaining = timeout - elapsed
                if elapsed >= min(timeout * 0.60, 2.8) and remaining >= 1.8:
                    log(f"No IR match after {elapsed:.2f}s; switching to RGB webcam fallback...")
                    cap.release()
                    rgb_cap = open_rgb_capture()
                    if rgb_cap.isOpened():
                        cap = rgb_cap
                        active_is_ir = False
                        did_rgb_fallback = True
                        for _ in range(3):
                            ret_w, f_w = cap.read()
                            if ret_w and f_w is not None and f_w.shape[0] > 0:
                                frame = f_w
                        if frame is not None and frame.shape[0] > 0:
                            h, w, _ = frame.shape
                            detector.setInputSize((w, h))
                        continue
                    else:
                        did_rgb_fallback = True
                        break

            ret, frame = cap.read()
            if not ret or frame is None:
                time.sleep(0.04)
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
                        sys.stdout.write("EDGE_LIGHT_ON\n")
                        sys.stdout.flush()
                        time.sleep(0.15)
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
                    gamma_table = np.array([((i / 255.0) ** (1.0 / 1.6)) * 255 for i in range(256)]).astype('uint8')
                    boosted = cv2.LUT(frame, gamma_table)
                    _, faces = detector.detect(boosted)

            if faces is not None and len(faces) > 0:
                # Sort faces by area (width * height) descending so foreground user is evaluated first
                sorted_faces = sorted(faces, key=lambda f: f[2] * f[3], reverse=True)
                for idx, face in enumerate(sorted_faces):
                    conf = face[-1]
                    face_align = recognizer.alignCrop(frame, face)
                    face_feature = recognizer.feature(face_align)

                    # Check against all enabled profiles and their template vectors
                    score = -1.0
                    matched_profile_name = None
                    for _, pname, vectors in loaded_profiles:
                        for tmpl in vectors:
                            s = float(recognizer.match(tmpl, face_feature, cv2.FaceRecognizerSF_FR_COSINE))
                            if s > score:
                                score = s
                                matched_profile_name = pname

                    # In IR low light, also score CLAHE-normalized crop if raw was close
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
                        if os.environ.get("GLANCE_REPORT_PROFILE") == "1" and matched_profile_name:
                            sys.stdout.write(f"MATCHED_PROFILE:{matched_profile_name}\n")
                            sys.stdout.flush()
                        status("\033[2K\r✓ Face ID verified.")
                        sys.exit(0)

            time.sleep(0.03)
    finally:
        try:
            cap.release()
        except Exception:
            pass

    log(f"FAILURE: Face verification timed out after {timeout:.1f}s. Frames checked: {frame_count}, Best score seen: {best_score_seen:.4f}")
    status("\033[2K\r", end="")
    sys.exit(1)

if __name__ == "__main__":
    main()
