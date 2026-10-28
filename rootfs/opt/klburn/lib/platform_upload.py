#!/usr/bin/env python3
"""Send this run's directory to the KLBurn platform (platform builds only).

Only ISOs built by the platform carry /opt/klburn/platform-upload.json; the
public source never has one. This is best-effort by design: the USB stick is
the record, so any failure here only prints one line and exits non-zero.

Protocol (the same chunked upload the website uses, authorised by the
per-build upload token instead of a login):
  POST {url}/api/ingest/uploads                {"filename", "bytes"} -> {"id", "received", "chunkMax"}
  PUT  {url}/api/ingest/uploads/{id}?offset=N  raw bytes            -> {"received"}
  POST {url}/api/ingest/uploads/{id}/complete
"""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

CHUNK = 8 << 20          # the portal rejects bigger chunks (CDN body limit)
MAX_BYTES = 1 << 30      # a single run is tens of MiB; anything this big is wrong
RETRIES = 3


class UploadError(Exception):
    pass


def load_config(path):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if (not isinstance(data, dict) or data.get("schema") != 1
            or not all(isinstance(data.get(k), str) for k in ("url", "token", "build_id"))):
        raise UploadError("upload config is invalid")
    # https only; plain http is accepted for loopback so the test suite can
    # run a local fake portal.
    if not (re.fullmatch(r"https://[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?", data["url"])
            or re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}", data["url"])):
        raise UploadError("upload URL is invalid")
    if not re.fullmatch(r"[0-9a-f]{64}", data["token"]):
        raise UploadError("upload token is invalid")
    return data


def pack(run_dir, dest):
    run_dir = Path(run_dir)
    with tarfile.open(dest, "w:gz", compresslevel=6) as tar:
        tar.add(str(run_dir), arcname=run_dir.name, filter=lambda ti: None if ti.issym() or ti.islnk() else ti)
    return os.path.getsize(dest)


class Portal:
    def __init__(self, cfg, version, deadline):
        self.base = cfg["url"]
        self.headers = {"Authorization": "Bearer " + cfg["token"],
                        "User-Agent": "KLBurn/" + (version or "unknown")}
        self.deadline = deadline

    def call(self, method, path, body=None, raw=None):
        last = None
        for attempt in range(RETRIES):
            left = self.deadline - time.monotonic()
            if left <= 1:
                raise UploadError("timed out" + (" (" + last + ")" if last else ""))
            headers = dict(self.headers)
            data = raw
            if body is not None:
                data = json.dumps(body).encode()
                headers["Content-Type"] = "application/json"
            elif raw is not None:
                headers["Content-Type"] = "application/octet-stream"
            req = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=min(60, left)) as resp:
                    return json.loads(resp.read() or b"{}")
            except urllib.error.HTTPError as err:
                try:
                    detail = json.loads(err.read() or b"{}")
                except ValueError:
                    detail = {}
                # The platform said no: retrying will not change its mind.
                if err.code in (401, 403):
                    raise UploadError("platform refused the upload token (build revoked?)")
                if err.code == 507:
                    raise UploadError("platform log storage is full")
                if 400 <= err.code < 500:
                    raise UploadError("platform rejected the upload: HTTP %d %s" % (err.code, detail.get("code", "")))
                last = "HTTP %d" % err.code
            except (urllib.error.URLError, OSError, ValueError) as err:
                last = str(getattr(err, "reason", err))
            print("  attempt %d failed: %s" % (attempt + 1, last), file=sys.stderr)
            time.sleep(min(2 * (attempt + 1), max(0, self.deadline - time.monotonic())))
        raise UploadError(last or "unknown error")


def upload(cfg, run_dir, version, seconds):
    deadline = time.monotonic() + seconds
    with tempfile.TemporaryDirectory(prefix="klburn-upload-") as tmp:
        name = Path(run_dir).name + ".tar.gz"
        archive = Path(tmp) / name
        size = pack(run_dir, archive)
        if size > MAX_BYTES:
            raise UploadError("run directory is too large to upload (%d MiB)" % (size >> 20))
        portal = Portal(cfg, version, deadline)
        start = portal.call("POST", "/api/ingest/uploads", body={"filename": name, "bytes": size})
        upload_id = str(start.get("id", ""))
        if not re.fullmatch(r"[0-9a-f-]{36}", upload_id):
            raise UploadError("platform returned an invalid upload id")
        chunk = min(CHUNK, int(start.get("chunkMax") or CHUNK))
        offset = int(start.get("received") or 0)
        with archive.open("rb") as stream:
            while offset < size:
                stream.seek(offset)
                got = portal.call("PUT", "/api/ingest/uploads/%s?offset=%d" % (upload_id, offset), raw=stream.read(chunk))
                received = int(got.get("received", -1))
                if received <= offset:
                    raise UploadError("platform did not accept the chunk at offset %d" % offset)
                offset = received
        portal.call("POST", "/api/ingest/uploads/%s/complete" % upload_id, body={})
        return size


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--run-dir", required=True)
    parser.add_argument("--version", default="")
    parser.add_argument("--seconds", type=int, default=300)
    args = parser.parse_args()
    try:
        cfg = load_config(args.config)
        if not Path(args.run_dir).is_dir():
            raise UploadError("run directory not found")
        size = upload(cfg, args.run_dir, args.version, args.seconds)
    except (UploadError, OSError, ValueError) as err:
        print(str(err))
        return 1
    print("uploaded %.1f MiB" % (size / (1 << 20)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
