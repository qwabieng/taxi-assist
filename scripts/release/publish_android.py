#!/usr/bin/env python3
"""Publish an Android build to the app-downloads bucket of the matching Supabase project.

    scripts/release/publish_android.py <rider|driver> <staging|production> [--notes "..."] [--force]

Reads dist/android/<app>/<env>/<version>/ (from build-android.sh) and uploads:
    <app>/android/releases/<version>/<file>.apk|.aab   (never overwritten unless --force)
    <app>/android/releases/<version>/metadata.json
    manifest.json                                       (entry for this app+version replaced)

The service role key comes from $SUPABASE_SERVICE_ROLE_KEY, or from
`supabase projects api-keys --project-ref <ref>` (your CLI login). It is never printed.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import urllib.error
import urllib.request

REFS = {"staging": "twemeqotfdbgfbrrztcd", "production": "uizzvjborqiclmuzadgq"}
BUCKET = "app-downloads"
MAX_OBJECT_BYTES = 50 * 1024 * 1024
ROOT = pathlib.Path(__file__).resolve().parents[2]


def service_key(ref: str) -> str:
    key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "")
    if not key:
        out = subprocess.run(
            ["supabase", "projects", "api-keys", "--project-ref", ref, "-o", "json"],
            check=True, capture_output=True, text=True,
        ).stdout
        key = next(k["api_key"] for k in json.loads(out) if k.get("name") == "service_role")
    import base64
    claims = json.loads(base64.urlsafe_b64decode(key.split(".")[1] + "=="))
    if claims.get("ref") != ref or claims.get("role") != "service_role":
        sys.exit(f"service key is not the service_role key of {ref}")
    return key


class Storage:
    def __init__(self, ref: str, key: str):
        self.base = f"https://{ref}.supabase.co/storage/v1/object/{BUCKET}"
        self.headers = {"Authorization": f"Bearer {key}", "apikey": key}

    def get(self, path: str) -> bytes | None:
        req = urllib.request.Request(f"{self.base}/{path}", headers=self.headers)
        try:
            with urllib.request.urlopen(req) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code in (400, 404):
                return None
            raise

    def put(self, path: str, data: bytes, content_type: str, upsert: bool) -> None:
        headers = dict(self.headers, **{"Content-Type": content_type, "x-upsert": "true" if upsert else "false"})
        # manifest.json / metadata.json change on every release: never let the storage CDN
        # serve a stale copy (Supabase's default is max-age=3600). APKs are immutable per path.
        headers["cache-control"] = "no-cache" if content_type == "application/json" else "max-age=31536000"
        req = urllib.request.Request(f"{self.base}/{path}", data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req) as r:
                r.read()
        except urllib.error.HTTPError as e:
            body = e.read().decode(errors="replace")
            if not upsert and ("Duplicate" in body or "already exists" in body or e.code == 409):
                sys.exit(f"{path} already exists; refusing to overwrite a published release (use --force)")
            sys.exit(f"upload of {path} failed: HTTP {e.code} {body[:300]}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("app", choices=["rider", "driver"])
    ap.add_argument("env", choices=["staging", "production"])
    ap.add_argument("--notes", default="")
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()

    pubspec = (ROOT / f"apps/{args.app}_app/pubspec.yaml").read_text()
    full = re.search(r"^version:\s*(\S+)", pubspec, re.M).group(1)  # 0.1.1+2
    version, _, build = full.partition("+")
    src = ROOT / f"dist/android/{args.app}/{args.env}/{version}"
    abis = ["arm64-v8a", "armeabi-v7a"]  # first is the default download
    apks = {abi: src / f"trip-{args.app}-{args.env}-{full}-{abi}.apk" for abi in abis}
    aab = src / f"trip-{args.app}-{args.env}-{full}.aab"
    missing = [str(p) for p in apks.values() if not p.exists()]
    if missing:
        sys.exit(f"missing {missing}; run scripts/release/build-android.sh {args.app} {args.env} first")

    ref = REFS[args.env]
    store = Storage(ref, service_key(ref))
    prefix = f"{args.app}/android/releases/{version}"

    def sha256(p: pathlib.Path) -> str:
        h = hashlib.sha256()
        with p.open("rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest()

    variants = []
    for abi, apk in apks.items():
        v = {"abi": abi, "fileName": apk.name, "path": f"{prefix}/{apk.name}",
             "sizeBytes": apk.stat().st_size, "sha256": sha256(apk)}
        print(f"uploading {apk.name} ({v['sizeBytes']} bytes) to {args.env}")
        store.put(v["path"], apk.read_bytes(), "application/vnd.android.package-archive", args.force)
        variants.append(v)

    primary = variants[0]
    entry = {
        "app": args.app,
        "platform": "android",
        "environment": args.env,
        "version": version,
        "buildNumber": int(build or 0),
        "releasedAt": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "fileName": primary["fileName"],
        "path": primary["path"],
        "sizeBytes": primary["sizeBytes"],
        "sha256": primary["sha256"],
        "abi": primary["abi"],
        "variants": variants,
        "notes": args.notes,
    }
    # Supabase caps object size (50 MB on this plan); the AAB is for Play upload, so a
    # too-large bundle stays a CI artifact / local file instead of failing the release.
    if aab.exists() and aab.stat().st_size > MAX_OBJECT_BYTES:
        print(f"skipping {aab.name} ({aab.stat().st_size} bytes): over the storage object limit")
    elif aab.exists():
        entry["bundlePath"] = f"{prefix}/{aab.name}"
        entry["bundleSha256"] = sha256(aab)
        entry["bundleSizeBytes"] = aab.stat().st_size
        print(f"uploading {aab.name} ({entry['bundleSizeBytes']} bytes)")
        store.put(entry["bundlePath"], aab.read_bytes(), "application/octet-stream", args.force)

    store.put(f"{prefix}/metadata.json", json.dumps(entry, indent=2).encode(), "application/json", True)

    raw = store.get("manifest.json")
    manifest = json.loads(raw) if raw else {"schema": 1, "environment": args.env, "builds": []}
    if manifest.get("environment") != args.env:
        sys.exit(f"manifest.json in {ref} says environment={manifest.get('environment')}; refusing to mix")
    manifest["builds"] = [
        b for b in manifest["builds"] if not (b["app"] == args.app and b["version"] == version)
    ] + [entry]
    manifest["updatedAt"] = entry["releasedAt"]
    store.put("manifest.json", json.dumps(manifest, indent=2).encode(), "application/json", True)

    (src / "metadata.json").write_text(json.dumps(entry, indent=2))
    print(json.dumps({k: entry[k] for k in ("app", "environment", "version", "buildNumber", "sizeBytes", "sha256")}))


if __name__ == "__main__":
    main()
