import sys
sys.dont_write_bytecode = True
import argparse
import getpass
import os
import uuid
import cv2
import numpy as np
import time
import subprocess

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from face_profiles import (
    filenames_for_profile,
    home_templates_dir,
    load_or_migrate_profiles,
    safe_profile_id,
    upsert_enrolled_profile,
)
from ir_camera import IRCaptureStream, is_ir_camera_available, is_lid_closed, read_camera_preference

def play_sound(sound_name):
    sound_path = f"/System/Library/Sounds/{sound_name}.aiff"
    if os.path.exists(sound_path):
        subprocess.Popen(["afplay", sound_path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def speak(text):
    subprocess.Popen(["say", "-r", "200", text], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def main():
    parser = argparse.ArgumentParser(description="Glance MacFaceID multi-face enrollment")
    parser.add_argument("username", nargs="?", default=os.environ.get("SUDO_USER") or os.environ.get("USER") or getpass.getuser())
    parser.add_argument("--profile-id", dest="profile_id", default=None)
    parser.add_argument("--name", dest="profile_name", default=None)
    parser.add_argument("--source", dest="source", default=None, choices=["auto", "ir", "rgb"])
    parser.add_argument("--new", action="store_true")
    args, _ = parser.parse_known_args()

    username = args.username
    script_dir = _SCRIPT_DIR
    home = os.path.expanduser("~")

    template_dir = os.path.join(script_dir, "templates")
    home_template_dir = home_templates_dir(username)
    os.makedirs(home_template_dir, exist_ok=True)
    search_dirs = [home_template_dir, template_dir]
    existing_profiles, _, _ = load_or_migrate_profiles(username, search_dirs)

    if args.profile_id:
        profile_id = safe_profile_id(args.profile_id)
    elif args.new or existing_profiles:
        profile_id = uuid.uuid4().hex[:8]
    else:
        profile_id = "primary"

    existing_match = next((p for p in existing_profiles if p.get("id") == profile_id), None)
    profile_name = args.profile_name or (existing_match.get("name") if existing_match else None)
    if not profile_name:
        profile_name = "Primary" if not existing_profiles and profile_id == "primary" else f"Face {len(existing_profiles) + 1}"

    npy_filename, preview_filename = filenames_for_profile(username, profile_id)
    template_path = os.path.join(home_template_dir, npy_filename)
    preview_path = os.path.join(home_template_dir, preview_filename)
    
    # Load Models
    candidate_model_dirs = [
        os.path.join(script_dir, "models"),
        os.path.join(home, ".macfaceid", "models"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/models",
        "/Applications/FaceScanner.app/Contents/Resources/MacFaceID/models",
    ]
    model_dir = candidate_model_dirs[0]
    found_models = False
    for m_dir in candidate_model_dirs:
        if os.path.exists(os.path.join(m_dir, "face_detection_yunet_2023mar.onnx")) and \
           os.path.exists(os.path.join(m_dir, "face_recognition_sface_2021dec.onnx")):
            model_dir = m_dir
            found_models = True
            break

    if not found_models:
        print("[*] Downloading biometrics models...")
        try:
            import download_models
            download_models.download_models(model_dir)
        except Exception as e:
            print(f"Failed to auto-download models: {e}")

    detector = cv2.FaceDetectorYN.create(
        os.path.join(model_dir, "face_detection_yunet_2023mar.onnx"),
        "", (320, 320), score_threshold=0.30
    )
    recognizer = cv2.FaceRecognizerSF.create(
        os.path.join(model_dir, "face_recognition_sface_2021dec.onnx"), ""
    )
    
    source_pref = args.source
    if not source_pref:
        source_pref, _ = read_camera_preference(username)

    use_ir = False
    if source_pref == "ir":
        use_ir = is_ir_camera_available()
    elif source_pref == "auto":
        if not is_lid_closed() and is_ir_camera_available():
            use_ir = True

    active_source = "rgb"
    cap = None
    if use_ir:
        print("Opening Windows Hello IR camera...")
        ir_cap = IRCaptureStream()
        if ir_cap.isOpened() and ir_cap.wait_for_ready(timeout=2.0):
            cap = ir_cap
            active_source = "ir"
        else:
            ir_cap.release()
            if source_pref == "ir":
                print("Error: Could not open Windows Hello IR sensor.")
                sys.exit(1)
            print("Windows Hello IR unavailable, falling back to RGB webcam...")

    if cap is None:
        print("Opening live RGB camera window...")
        cap = cv2.VideoCapture(0, cv2.CAP_AVFOUNDATION)
        if not cap.isOpened():
            cap = cv2.VideoCapture(0)
        if not cap.isOpened():
            print("Error: Could not open webcam.")
            sys.exit(1)
        for _ in range(5):
            cap.read()
    else:
        cap.read()

    print("TIP: Tilt your laptop screen so your face is centered, and look directly at the webcam.")

    ret, frame = cap.read()
    if not ret or frame is None:
        print("Error: Could not read from camera.")
        cap.release()
        sys.exit(1)

    h, w, _ = frame.shape
    detector.setInputSize((w, h))

    source_badge = "Windows Hello IR" if active_source == "ir" else "RGB Webcam"
    window_name = f"Glance-V2 Face Scanner ({source_badge}) - {profile_name}"
    cv2.namedWindow(window_name, cv2.WINDOW_NORMAL)
    cv2.resizeWindow(window_name, 640, 480)
    try:
        cv2.setWindowProperty(window_name, cv2.WND_PROP_TOPMOST, 1)
    except Exception:
        pass

    try:
        subprocess.Popen(["osascript", "-e", f'tell application "System Events" to set frontmost of first process whose unix id is {os.getpid()} to true'])
        subprocess.Popen(["osascript", "-e", 'tell application "FaceScanner" to activate'])
    except Exception:
        pass
    
    speak("Please adjust your screen and look at the camera")
    
    collected_features = []
    best_preview = None
    last_capture_time = 0.0
    start_time = time.time()
    
    print("\nA window has opened on your screen showing your camera feed.")
    print("Hold still and look directly at the green box.")
    print("Press 'q' in the window at any time to cancel.\n")
    
    clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))

    while len(collected_features) < 5:
        # 60 second overall timeout
        if time.time() - start_time > 60.0:
            print("\nEnrollment timed out after 60 seconds.")
            break
            
        ret, frame = cap.read()
        if not ret or frame is None:
            time.sleep(0.04)
            continue

        if active_source == "ir":
            gray_ir = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
            # Gentle display visibility stretch while keeping YuNet/SFace accurate
            p2, p99 = np.percentile(gray_ir, (1.0, 99.5))
            vis_gray = np.clip((gray_ir.astype(np.float32) - p2) * (255.0 / max(1.0, p99 - p2)), 0, 255).astype(np.uint8)
            display_frame = cv2.cvtColor(vis_gray, cv2.COLOR_GRAY2BGR)
        else:
            display_frame = frame.copy()
        
        # Mirror display for natural selfie view
        display_frame = cv2.flip(display_frame, 1)
        
        # Detect on the original frame
        _, faces = detector.detect(frame)
        
        # Fallback with enhancement if backlit or low-light IR
        if faces is None or len(faces) == 0:
            if active_source == "ir":
                gray_ir = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
                boosted = cv2.cvtColor(clahe.apply(gray_ir), cv2.COLOR_GRAY2BGR)
                _, faces = detector.detect(boosted)
            else:
                gamma_table = np.array([((i / 255.0) ** (1.0 / 1.6)) * 255 for i in range(256)]).astype('uint8')
                boosted = cv2.LUT(frame, gamma_table)
                _, faces = detector.detect(boosted)
            
        face_found = False
        if faces is not None and len(faces) > 0:
            # Pick largest face
            largest_face = max(faces, key=lambda f: f[2] * f[3])
            area = largest_face[2] * largest_face[3]
            
            # Make sure it's at least a moderate size (foreground)
            if area > (w * h * 0.003):
                face_found = True
                x, y, fw, fh = [int(v) for v in largest_face[:4]]
                
                # Mirror bounding box coordinates for mirrored display
                disp_x = w - (x + fw)
                cv2.rectangle(display_frame, (disp_x, y), (disp_x + fw, y + fh), (0, 255, 0), 2)
                
                # Draw landmarks on display
                for p in range(5):
                    lx = int(largest_face[4 + p * 2])
                    ly = int(largest_face[5 + p * 2])
                    disp_lx = w - lx
                    cv2.circle(display_frame, (disp_lx, ly), 3, (0, 255, 255), -1)
                
                # Capture frame if 0.35s has passed since last sample
                if time.time() - last_capture_time >= 0.35:
                    face_align = recognizer.alignCrop(frame, largest_face)
                    feat = recognizer.feature(face_align)
                    collected_features.append(feat)
                    last_capture_time = time.time()
                    play_sound("Tink")
                    
                    if best_preview is None:
                        best_preview = cv2.cvtColor(vis_gray, cv2.COLOR_GRAY2BGR) if active_source == "ir" else frame.copy()
                        cv2.rectangle(best_preview, (x, y), (x + fw, y + fh), (0, 255, 0), 2)
                        cv2.putText(best_preview, f"Enrolled: {profile_name} ({active_source.upper()})", (x, max(30, y - 10)),
                                    cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 255, 0), 2)
                        
                    print(f"  [+] Sample {len(collected_features)}/5 captured!")
                    
        # On-screen HUD instructions
        if face_found:
            status_text = f"Capturing: {len(collected_features)}/5 - HOLD STILL"
            cv2.putText(display_frame, status_text, (30, 45),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.9, (0, 255, 0), 2)
        else:
            status_text = "LOOK UP AT THE WEBCAM (Face Not Centered)"
            cv2.putText(display_frame, status_text, (30, 45),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.75, (0, 165, 255), 2)
            cv2.putText(display_frame, "Tilt screen so your eyes & nose are visible", (30, 80),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.6, (200, 200, 200), 1)
            
        progress_w = int((len(collected_features) / 5.0) * (w - 60))
        cv2.rectangle(display_frame, (30, h - 35), (w - 30, h - 20), (50, 50, 50), -1)
        if progress_w > 0:
            cv2.rectangle(display_frame, (30, h - 35), (30 + progress_w, h - 20), (0, 255, 0), -1)
            
        cv2.imshow(window_name, display_frame)
        key = cv2.waitKey(20) & 0xFF
        if key == ord('q') or key == 27: # q or Esc
            print("\nEnrollment canceled by user.")
            break
            
    cap.release()
    cv2.destroyAllWindows()
    cv2.waitKey(1)
    
    if len(collected_features) >= 3:
        feature_matrix = np.vstack(collected_features)

        target_template_dirs = []
        for candidate in (home_template_dir, os.path.expanduser("~/.macfaceid/templates")):
            if candidate and candidate not in target_template_dirs:
                target_template_dirs.append(candidate)
        if not ("/Contents/Resources" in template_dir or "/Applications" in template_dir):
            if template_dir not in target_template_dirs:
                target_template_dirs.append(template_dir)

        for t_dir in target_template_dirs:
            try:
                os.makedirs(t_dir, exist_ok=True)
                t_path = os.path.join(t_dir, npy_filename)
                np.save(t_path, feature_matrix)
                if best_preview is not None:
                    p_path = os.path.join(t_dir, preview_filename)
                    cv2.imwrite(p_path, best_preview)
            except Exception:
                pass

        saved_entry = upsert_enrolled_profile(
            username=username,
            profile_id=profile_id,
            profile_name=profile_name,
            search_dirs=search_dirs,
            camera_source=active_source,
        )

        play_sound("Glass")
        speak(f"{profile_name} enrolled successfully")
        print("\n" + "=" * 50)
        print(f" SUCCESS! Face template '{saved_entry['name']}' enrolled.")
        print(f" Template saved: {template_path}")
        print(f" Captured {len(collected_features)} high-resolution feature vectors.")
        print("=" * 50)
        sys.exit(0)
    else:
        print("\n" + "!" * 50)
        print(" Failed: insufficient face samples captured.")
        print(" Please ensure your face is well-lit and facing the camera.")
        print("!" * 50)
        sys.exit(1)

if __name__ == "__main__":
    main()
