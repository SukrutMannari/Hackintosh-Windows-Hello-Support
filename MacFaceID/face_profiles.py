"""Shared multi-face profile manifest & migration helpers for Glance MacFaceID."""

import json
import os
import pwd
import re
import time


def resolve_home_dir(username):
    try:
        return pwd.getpwnam(username).pw_dir
    except KeyError:
        return os.path.expanduser("~")


def home_templates_dir(username):
    return os.path.join(resolve_home_dir(username), ".macfaceid", "templates")


def manifest_path(templates_dir, username):
    return os.path.join(templates_dir, f"profiles_{username}.json")


def safe_profile_id(profile_id):
    cleaned = re.sub(r"[^a-zA-Z0-9_-]", "", str(profile_id or ""))
    return cleaned or "primary"


def filenames_for_profile(username, profile_id):
    pid = safe_profile_id(profile_id)
    if pid == "primary":
        return f"{username}.npy", f"preview_{username}.jpg"
    return f"{username}_{pid}.npy", f"preview_{username}_{pid}.jpg"


def _find_in_dirs(filename, search_dirs):
    for d in search_dirs:
        if not d:
            continue
        candidate = os.path.join(d, filename)
        if os.path.exists(candidate):
            return candidate
    return None


def load_or_migrate_profiles(username, search_dirs=None):
    """Return profile dicts from manifest if present, else synthesize from legacy <username>.npy."""
    dirs = list(search_dirs or [])
    home_dir = home_templates_dir(username)
    if home_dir not in dirs:
        dirs.insert(0, home_dir)

    for d in dirs:
        mpath = manifest_path(d, username)
        if os.path.exists(mpath):
            try:
                with open(mpath, "r", encoding="utf-8") as f:
                    raw = json.load(f)
                if isinstance(raw, list):
                    valid = [
                        item for item in raw
                        if isinstance(item, dict) and item.get("id") and item.get("file")
                    ]
                    return valid, mpath, True
            except Exception:
                pass

    legacy_npy = _find_in_dirs(f"{username}.npy", dirs)
    if legacy_npy:
        created_at = float(os.path.getmtime(legacy_npy))
        legacy_preview = f"preview_{username}.jpg"
        migrated = [{
            "id": "primary",
            "name": "Primary",
            "file": f"{username}.npy",
            "preview": legacy_preview,
            "createdAt": created_at,
            "isEnabled": True,
        }]
        return migrated, manifest_path(home_dir, username), False

    return [], manifest_path(home_dir, username), False


def save_profiles(username, profiles):
    t_dir = home_templates_dir(username)
    os.makedirs(t_dir, exist_ok=True)
    mpath = manifest_path(t_dir, username)
    tmp_path = f"{mpath}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(profiles, f, indent=2)
    os.replace(tmp_path, mpath)
    return mpath


def enabled_template_specs(username, search_dirs=None):
    """Return (all_profiles, [(id, name, abs_npy_path), ...]) for enabled faces."""
    dirs = list(search_dirs or [])
    home_dir = home_templates_dir(username)
    if home_dir not in dirs:
        dirs.insert(0, home_dir)

    profiles, _, _ = load_or_migrate_profiles(username, dirs)
    specs = []
    for p in profiles:
        if not p.get("isEnabled", True):
            continue
        npy_path = _find_in_dirs(p["file"], dirs)
        if npy_path:
            specs.append((p["id"], p.get("name") or p["id"], npy_path))
    return profiles, specs


def upsert_enrolled_profile(username, profile_id, profile_name, search_dirs=None, camera_source=None):
    """Ensure legacy primary is migrated, then insert or update profile_id in ~/.macfaceid/templates."""
    pid = safe_profile_id(profile_id)
    npy_file, preview_file = filenames_for_profile(username, pid)
    profiles, _, _ = load_or_migrate_profiles(username, search_dirs)

    now_ts = float(time.time())
    updated = False
    target_entry = None
    for idx, entry in enumerate(profiles):
        if entry.get("id") == pid:
            new_entry = dict(entry)
            if profile_name:
                new_entry["name"] = profile_name
            new_entry["file"] = npy_file
            new_entry["preview"] = preview_file
            new_entry["createdAt"] = now_ts
            if camera_source in ("ir", "rgb"):
                new_entry["cameraSource"] = camera_source
            new_entry.setdefault("isEnabled", True)
            profiles[idx] = new_entry
            target_entry = new_entry
            updated = True
            break

    if not updated:
        default_name = profile_name or ("Primary" if not profiles else f"Face {len(profiles) + 1}")
        target_entry = {
            "id": pid,
            "name": default_name,
            "file": npy_file,
            "preview": preview_file,
            "createdAt": now_ts,
            "isEnabled": True,
        }
        if camera_source in ("ir", "rgb"):
            target_entry["cameraSource"] = camera_source
        profiles.append(target_entry)

    save_profiles(username, profiles)
    return target_entry
