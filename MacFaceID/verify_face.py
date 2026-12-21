import sys
sys.dont_write_bytecode = True
import os
import signal

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from face_verify_core import (
    create_models,
    resolve_models_dir,
    resolve_username,
    verify_with_models,
)


def tty_status(msg, end="\n"):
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
    username = resolve_username(sys.argv[1] if len(sys.argv) > 1 else None)
    try:
        timeout = float(sys.argv[2]) if len(sys.argv) > 2 else 7.0
    except (ValueError, IndexError):
        timeout = 7.0

    threshold = 0.30
    if len(sys.argv) > 3:
        try:
            threshold = float(sys.argv[3])
        except ValueError:
            pass

    try:
        edge_light_threshold = float(os.environ.get("GLANCE_EDGE_LIGHT_THRESHOLD", "-1.0"))
    except ValueError:
        edge_light_threshold = -1.0

    import threading
    cancel_event = threading.Event()

    def _on_sig(_signum, _frame):
        cancel_event.set()

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    model_dir = resolve_models_dir(SCRIPT_DIR, username)
    detector, recognizer = create_models(model_dir)

    def _on_edge_light():
        sys.stdout.write("EDGE_LIGHT_ON\n")
        sys.stdout.flush()

    status_code, matched_profile, _ = verify_with_models(
        detector=detector,
        recognizer=recognizer,
        username=username,
        script_dir=SCRIPT_DIR,
        timeout=timeout,
        threshold=threshold,
        edge_light_threshold=edge_light_threshold,
        cancel_event=cancel_event,
        on_edge_light=_on_edge_light,
        on_status=tty_status,
    )

    if status_code == 0 and os.environ.get("GLANCE_REPORT_PROFILE") == "1" and matched_profile:
        sys.stdout.write(f"MATCHED_PROFILE:{matched_profile}\n")
        sys.stdout.flush()

    sys.exit(status_code)


if __name__ == "__main__":
    main()
