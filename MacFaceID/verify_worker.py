"""Persistent warm YuNet + SFace verification worker for Glance.

Preloads OpenCV, NumPy, YuNet, and SFace once in memory (~0ms camera/USB usage while idle),
eliminating ~0.9-1.5s Python + ONNX startup overhead on every wake/lock unlock.
"""

import sys
sys.dont_write_bytecode = True
import json
import os
import queue
import signal
import threading

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from face_verify_core import (
    create_models,
    resolve_models_dir,
    resolve_username,
    verify_with_models,
)

_out_lock = threading.Lock()


def emit_json(payload):
    line = json.dumps(payload, separators=(",", ":"))
    with _out_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def main():
    default_user = resolve_username(sys.argv[1] if len(sys.argv) > 1 else None)
    model_dir = resolve_models_dir(SCRIPT_DIR, default_user)
    detector, recognizer = create_models(model_dir)

    cmd_queue = queue.Queue()
    state_lock = threading.Lock()
    active_cancel = {"event": None, "id": None}
    stop_all = threading.Event()

    def _on_sig(_signum, _frame):
        stop_all.set()
        with state_lock:
            ev = active_cancel["event"]
            if ev is not None:
                ev.set()
        cmd_queue.put({"cmd": "shutdown"})

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    def _stdin_reader():
        try:
            for raw in sys.stdin:
                line = raw.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                cmd = msg.get("cmd")
                if cmd == "cancel":
                    with state_lock:
                        ev = active_cancel["event"]
                        cur_id = active_cancel["id"]
                        req_id = msg.get("id")
                        if ev is not None and (req_id is None or req_id == cur_id):
                            ev.set()
                elif cmd == "shutdown":
                    stop_all.set()
                    with state_lock:
                        ev = active_cancel["event"]
                        if ev is not None:
                            ev.set()
                    cmd_queue.put(msg)
                    break
                elif cmd == "verify":
                    cmd_queue.put(msg)
        finally:
            stop_all.set()
            with state_lock:
                ev = active_cancel["event"]
                if ev is not None:
                    ev.set()
            cmd_queue.put(None)

    reader = threading.Thread(target=_stdin_reader, daemon=True)
    reader.start()

    emit_json({"event": "ready"})

    while not stop_all.is_set():
        msg = cmd_queue.get()
        if msg is None or msg.get("cmd") == "shutdown":
            break
        if msg.get("cmd") != "verify":
            continue

        req_id = msg.get("id", "")
        username = resolve_username(msg.get("username") or default_user)
        timeout = float(msg.get("timeout", 6.0))
        threshold = float(msg.get("threshold", 0.30))
        edge_light_threshold = float(msg.get("edge_light_threshold", -1.0))
        source_pref = msg.get("camera_source")

        cancel_ev = threading.Event()
        with state_lock:
            active_cancel["event"] = cancel_ev
            active_cancel["id"] = req_id

        try:
            code, profile_name, detail = verify_with_models(
                detector=detector,
                recognizer=recognizer,
                username=username,
                script_dir=SCRIPT_DIR,
                timeout=timeout,
                threshold=threshold,
                edge_light_threshold=edge_light_threshold,
                source_pref=source_pref,
                cancel_event=cancel_ev,
                on_edge_light=lambda: emit_json({"event": "edge_light", "id": req_id}),
                on_status=None,
            )
        except Exception as e:
            code, profile_name, detail = 2, None, str(e)
        finally:
            with state_lock:
                if active_cancel["id"] == req_id:
                    active_cancel["event"] = None
                    active_cancel["id"] = None

        emit_json({
            "event": "result",
            "id": req_id,
            "status": int(code),
            "profile": profile_name,
            "detail": detail,
        })


if __name__ == "__main__":
    main()
