"""Universal Windows Hello IR UVC camera & USB sensor checker helper for Glance MacFaceID."""

import ctypes
import getpass
import json
import os
import pwd
import struct
import subprocess
import threading
import time

import cv2
import numpy as np

IR_HEADER_STRUCT = struct.Struct("<4sHHBBHf")


def resolve_home_dir(username):
    try:
        return pwd.getpwnam(username).pw_dir
    except KeyError:
        return os.path.expanduser("~")


def _default_console_user():
    for key in ("SUDO_USER", "USER"):
        val = os.environ.get(key, "").strip()
        if val and val != "root":
            return val
    try:
        st = os.stat("/dev/console")
        name = pwd.getpwuid(st.st_uid).pw_name
        if name and name != "root":
            return name
    except Exception:
        pass
    try:
        return getpass.getuser()
    except Exception:
        return "root"


def read_camera_preference(username=None):
    """Return ('auto'|'ir'|'rgb', optional camera uniqueID/name)."""
    env_mode = os.environ.get("GLANCE_CAMERA_SOURCE", "").strip().lower()
    env_id = os.environ.get("GLANCE_CAMERA_ID", "").strip()
    if env_mode in ("auto", "ir", "rgb"):
        return env_mode, env_id or None

    user = username or _default_console_user()
    cfg_paths = [
        os.path.join(resolve_home_dir(user), ".macfaceid", "config.json"),
        os.path.expanduser("~/.macfaceid/config.json"),
    ]
    for path in cfg_paths:
        if os.path.exists(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    data = json.load(f)
                mode = str(data.get("camera_source", "auto")).strip().lower()
                cam_id = data.get("camera_id")
                if mode in ("auto", "ir", "rgb"):
                    return mode, (str(cam_id).strip() if cam_id else None)
            except Exception:
                pass
    return "auto", None


def resolve_ir_capture_binary():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    candidates = [
        os.path.join(script_dir, "ir_capture"),
        "/Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture",
        os.path.expanduser("~/.macfaceid/ir_capture"),
        "/usr/local/bin/ir_capture",
    ]
    for path in candidates:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def is_lid_closed():
    """Fast sysctl/ioreg check whether laptop clamshell lid is shut."""
    if os.environ.get("GLANCE_ALLOW_CLAMSHELL_IR") == "1":
        return False
    try:
        iokit = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/IOKit.framework/IOKit")
        cf = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        iokit.IOServiceMatching.restype = ctypes.c_void_p
        iokit.IOServiceMatching.argtypes = [ctypes.c_char_p]
        iokit.IOServiceGetMatchingService.restype = ctypes.c_uint32
        iokit.IOServiceGetMatchingService.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
        iokit.IORegistryEntryCreateCFProperty.restype = ctypes.c_void_p
        iokit.IORegistryEntryCreateCFProperty.argtypes = [ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32]
        iokit.IOObjectRelease.argtypes = [ctypes.c_uint32]
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFBooleanGetValue.restype = ctypes.c_bool
        cf.CFBooleanGetValue.argtypes = [ctypes.c_void_p]
        cf.CFRelease.argtypes = [ctypes.c_void_p]

        match = iokit.IOServiceMatching(b"AppleACPILid")
        if not match:
            return False
        svc = iokit.IOServiceGetMatchingService(0, match)
        if not svc:
            return False
        try:
            key = cf.CFStringCreateWithCString(None, b"AppleClamshellState", 0x08000100)
            val = iokit.IORegistryEntryCreateCFProperty(svc, key, None, 0)
            cf.CFRelease(key)
            if val:
                closed = bool(cf.CFBooleanGetValue(val))
                cf.CFRelease(val)
                return closed
        finally:
            iokit.IOObjectRelease(svc)
    except Exception:
        pass
    return False


def is_ir_camera_available():
    binary = resolve_ir_capture_binary()
    if not binary:
        return False
    try:
        res = subprocess.run(
            [binary, "--check"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=1.5,
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False


def scan_usb_ir_sensors():
    """Return parsed JSON dictionary from `ir_capture --scan-json`, or None."""
    binary = resolve_ir_capture_binary()
    if not binary:
        return None
    try:
        res = subprocess.run(
            [binary, "--scan-json"],
            capture_output=True,
            text=True,
            timeout=3.0,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            return json.loads(res.stdout)
    except Exception:
        pass
    return None


class IRCaptureStream:
    """Drop-in VideoCapture-like reader backed by the static ir_capture USB helper."""

    is_ir = True

    def __init__(self, binary_path=None):
        self.binary = binary_path or resolve_ir_capture_binary()
        self.proc = None
        self._cond = threading.Condition()
        self._latest_bgr = None
        self._latest_mean = 0.0
        self._frame_seq = 0
        self._last_read_seq = 0
        self._closed = False
        self._reader_thread = None
        self.last_mean_luma = 0.0

        if not self.binary:
            self._closed = True
            return

        try:
            self.proc = subprocess.Popen(
                [self.binary, "--stream"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
            )
            self._reader_thread = threading.Thread(target=self._read_loop, daemon=True)
            self._reader_thread.start()
        except Exception:
            self._closed = True
            self.proc = None

    def _read_exact(self, pipe, size):
        chunks = bytearray()
        while len(chunks) < size and not self._closed:
            chunk = pipe.read(size - len(chunks))
            if not chunk:
                return None
            chunks.extend(chunk)
        return bytes(chunks) if len(chunks) == size else None

    def _read_loop(self):
        pipe = self.proc.stdout if self.proc else None
        if not pipe:
            with self._cond:
                self._closed = True
                self._cond.notify_all()
            return

        try:
            while not self._closed:
                hdr_bytes = self._read_exact(pipe, IR_HEADER_STRUCT.size)
                if not hdr_bytes:
                    break
                magic, width, height, _fid, _is_lit, _res, mean_luma = IR_HEADER_STRUCT.unpack(hdr_bytes)
                if magic != b"IRF1" or width == 0 or height == 0 or width > 2048 or height > 2048:
                    break
                payload = self._read_exact(pipe, width * height)
                if not payload:
                    break
                gray = np.frombuffer(payload, dtype=np.uint8).reshape((height, width))
                bgr = cv2.cvtColor(gray, cv2.COLOR_GRAY2BGR)
                with self._cond:
                    self._latest_bgr = bgr
                    self._latest_mean = float(mean_luma)
                    self._frame_seq += 1
                    self._cond.notify_all()
        finally:
            with self._cond:
                self._closed = True
                self._cond.notify_all()

    def isOpened(self):
        return self.proc is not None and not self._closed

    def wait_for_ready(self, timeout=2.0):
        deadline = time.time() + timeout
        with self._cond:
            while self._frame_seq == 0 and not self._closed:
                rem = deadline - time.time()
                if rem <= 0:
                    return False
                self._cond.wait(timeout=rem)
            return self._frame_seq > 0

    def read(self, timeout=0.6):
        deadline = time.time() + timeout
        with self._cond:
            if self._latest_bgr is None and not self._closed:
                while self._latest_bgr is None and not self._closed:
                    rem = deadline - time.time()
                    if rem <= 0:
                        break
                    self._cond.wait(timeout=rem)
            if self._latest_bgr is None:
                return False, None
            self._last_read_seq = self._frame_seq
            self.last_mean_luma = self._latest_mean
            return True, self._latest_bgr.copy()

    def read_fresh(self, timeout=0.35):
        deadline = time.time() + timeout
        with self._cond:
            while self._frame_seq == self._last_read_seq and not self._closed:
                rem = deadline - time.time()
                if rem <= 0:
                    break
                self._cond.wait(timeout=rem)
            if self._latest_bgr is None or self._frame_seq == self._last_read_seq:
                return False, None
            self._last_read_seq = self._frame_seq
            self.last_mean_luma = self._latest_mean
            return True, self._latest_bgr.copy()

    def release(self):
        with self._cond:
            if self._closed and self.proc is None:
                return
            self._closed = True
            self._cond.notify_all()
        proc = self.proc
        self.proc = None
        if proc is not None:
            try:
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=1.2)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=0.5)
                except Exception:
                    pass
            try:
                if proc.stdout:
                    proc.stdout.close()
            except Exception:
                pass
        if self._reader_thread and self._reader_thread.is_alive():
            self._reader_thread.join(timeout=0.5)
