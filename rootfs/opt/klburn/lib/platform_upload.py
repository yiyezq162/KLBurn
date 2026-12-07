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
import fcntl
import hashlib
import signal
import shutil
import uuid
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_state import LIVE, atomic, read

CHUNK = 8 << 20  # the portal rejects bigger chunks (CDN body limit)
MAX_BYTES = 1 << 30  # a single run is tens of MiB; anything this big is wrong
RETRIES = 3


class UploadError(Exception):
    pass


class OffsetConflict(UploadError):
    def __init__(self, detail):
        super().__init__("archive offset changed")
        self.detail = detail


def load_config(path):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if (
        not isinstance(data, dict)
        or data.get("schema") != 1
        or not all(isinstance(data.get(k), str) for k in ("url", "token", "build_id"))
    ):
        raise UploadError("upload config is invalid")
    # https only; plain http is accepted for loopback so the test suite can
    # run a local fake portal.
    if not (
        re.fullmatch(r"https://[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?", data["url"])
        or re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}", data["url"])
    ):
        raise UploadError("upload URL is invalid")
    if not re.fullmatch(r"[0-9a-f]{64}", data["token"]):
        raise UploadError("upload token is invalid")
    if not re.fullmatch(
        r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", data["build_id"]
    ):
        raise UploadError("invalid build identifier")
    return data


def pack(run_dir, dest):
    run_dir = Path(run_dir)
    with tarfile.open(dest, "w:gz", compresslevel=6) as tar:
        tar.add(
            str(run_dir),
            arcname=run_dir.name,
            filter=lambda ti: None if ti.issym() or ti.islnk() else ti,
        )
    return os.path.getsize(dest)


class Portal:
    def __init__(self, cfg, version, deadline):
        self.base = cfg["url"]
        self.headers = {
            "Authorization": "Bearer " + cfg["token"],
            "User-Agent": "KLBurn/" + (version or "unknown"),
        }
        self.deadline = deadline
        self.online_marker = None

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
            req = urllib.request.Request(
                self.base + path, data=data, method=method, headers=headers
            )
            try:
                with urllib.request.urlopen(req, timeout=min(60, left)) as resp:
                    result = json.loads(resp.read() or b"{}")
                    if self.online_marker:
                        atomic(self.online_marker, time.monotonic(), durable=False)
                    return result
            except urllib.error.HTTPError as err:
                try:
                    detail = json.loads(err.read() or b"{}")
                except ValueError:
                    detail = {}
                # The platform said no: retrying will not change its mind.
                if err.code in (401, 403):
                    raise UploadError(
                        "platform refused the upload token (build revoked?)"
                    )
                if (err.code == 409 and method == "PUT" and "/archive?" in path
                        and detail.get("code") == "CHUNK_REJECTED"):
                    raise OffsetConflict(detail) from err
                if err.code == 507:
                    raise UploadError("platform log storage is full")
                if 400 <= err.code < 500:
                    raise UploadError(
                        "platform rejected the upload: HTTP %d %s"
                        % (err.code, detail.get("code", ""))
                    )
                last = "HTTP %d" % err.code
            except (urllib.error.URLError, OSError, ValueError) as err:
                last = str(getattr(err, "reason", err))
            if self.online_marker:
                self.online_marker.unlink(missing_ok=True)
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
            raise UploadError(
                "run directory is too large to upload (%d MiB)" % (size >> 20)
            )
        portal = Portal(cfg, version, deadline)
        start = portal.call(
            "POST", "/api/ingest/uploads", body={"filename": name, "bytes": size}
        )
        upload_id = str(start.get("id", ""))
        if not re.fullmatch(r"[0-9a-f-]{36}", upload_id):
            raise UploadError("platform returned an invalid upload id")
        chunk = min(CHUNK, int(start.get("chunkMax") or CHUNK))
        offset = int(start.get("received") or 0)
        with archive.open("rb") as stream:
            while offset < size:
                stream.seek(offset)
                got = portal.call(
                    "PUT",
                    "/api/ingest/uploads/%s?offset=%d" % (upload_id, offset),
                    raw=stream.read(chunk),
                )
                received = int(got.get("received", -1))
                if received <= offset:
                    raise UploadError(
                        "platform did not accept the chunk at offset %d" % offset
                    )
                offset = received
        portal.call("POST", "/api/ingest/uploads/%s/complete" % upload_id, body={})
        return size


def sync_run(portal, cfg, run, manifest, live=False, freeze_only=False, queued=None):
    """Durable local bytes, contiguous event acknowledgements, archive receipt."""
    uid = str(uuid.UUID(manifest["client_run_id"]))
    if (
        uid != manifest["client_run_id"]
        or manifest["platform_build_id"] != cfg["build_id"]
    ):
        raise UploadError("run identity does not match this build")
    queue = queued or (run.parent / ".klburn-outbox" / cfg["build_id"] / uid)
    queue.mkdir(parents=True, exist_ok=True)
    with (queue / "worker.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise UploadError("run is already transferring")
        status_path = queue / "status.json"
        state = read(status_path, {"stage": 1, "ack_seq": 0})
        archive = queue / "archive.tar.gz"
        if state.get("receipt"):
            expected = {
                "client_run_id": uid,
                "bytes": state.get("bytes"),
                "sha256": state.get("sha256"),
            }
            if "artifact_id" in state["receipt"]:
                expected["artifact_id"] = str(uuid.UUID(state["receipt"]["artifact_id"]))
            if (
                state["receipt"] != expected
                or not expected["bytes"]
                or not expected["sha256"]
            ):
                raise UploadError("stored archive receipt mismatch")
            archive.unlink(missing_ok=True)
            return state["receipt"]["bytes"]
        if manifest["state"] in ("complete", "interrupted"):
            if not archive.exists():
                if queued:
                    raise UploadError("missing frozen archive")
                tmp = queue / "archive.part"
                pack(run, tmp)
                with tmp.open("rb") as f:
                    os.fsync(f.fileno())
                os.replace(tmp, archive)
            size = archive.stat().st_size
            if size > MAX_BYTES:
                raise UploadError("run directory is too large")
            if not state.get("sha256"):
                with archive.open("rb") as f:
                    digest = hashlib.sha256()
                    for block in iter(lambda: f.read(1 << 20), b""):
                        digest.update(block)
                state["sha256"] = digest.hexdigest()
            if not (queue / "manifest.json").exists():
                with (
                    (run / "events.jsonl").open("rb") as src,
                    (queue / "events.part").open("wb") as dst,
                ):
                    shutil.copyfileobj(src, dst)
                    dst.flush()
                    os.fsync(dst.fileno())
                os.replace(queue / "events.part", queue / "events.jsonl")
                atomic(queue / "manifest.json", manifest)
            state.update(stage=3, bytes=size)
            atomic(status_path, state)
        if freeze_only:
            return 0
        atomic(status_path, state)
        base = "/api/ingest/v2/runs/" + uid
        init = portal.call("POST", base + "/init", body={})
        if init.get("client_run_id") != uid:
            raise UploadError("init returned a different run")
        share = init.get("share_url", "")
        if not re.fullmatch(
            re.escape(cfg["url"] + "/s/") + r"[A-Za-z0-9_-]{32,100}", share
        ):
            raise UploadError("invalid share URL")
        ack = int(init["ack_seq"])
        if ack < 0:
            raise UploadError("invalid event acknowledgement")
        state.update(share_url=share, stage=2, ack_seq=ack)
        atomic(status_path, state)
        event_file = (
            queue if manifest["state"] in ("complete", "interrupted") else run
        ) / "events.jsonl"
        with event_file.open() as events:
            for line in events:
                if not line.endswith("\n"):
                    break
                event = json.loads(line)
                seq = event.pop("seq")
                if seq <= ack:
                    continue
                reply = portal.call(
                    "POST", base + "/events", body={"seq": seq, "event": event}
                )
                if reply.get("ack_seq") != seq:
                    raise UploadError("event was not committed")
                ack = seq
                state["ack_seq"] = ack
                atomic(status_path, state)
        if live or manifest["state"] == "running":
            return 0
        if ack != manifest["last_seq"]:
            raise UploadError("incomplete final event stream")
        state["stage"] = 3
        atomic(status_path, state)
        size = state["bytes"]
        spec = {"bytes": size, "sha256": state["sha256"]}
        start = portal.call("POST", base + "/archive", body=spec)
        offset = int(start["received"])
        chunk = min(CHUNK, int(start["chunkMax"]))
        if not 0 <= offset <= size or chunk < 1:
            raise UploadError("invalid archive offset")
        with archive.open("rb") as stream:
            conflicts = 0
            while offset < size:
                stream.seek(offset)
                part = stream.read(chunk)
                if not part:
                    raise UploadError("frozen archive ended early")
                try:
                    reply = portal.call("PUT", base + "/archive?offset=" + str(offset), raw=part)
                except OffsetConflict as err:
                    received = err.detail.get("received")
                    if (not start.get("artifact_id") or err.detail.get("artifact_id") != start["artifact_id"]
                            or type(received) is not int or not 0 <= received <= size):
                        raise UploadError("invalid archive conflict") from err
                    conflicts += 1
                    if conflicts > RETRIES:
                        raise UploadError("archive offset repeatedly conflicted") from err
                    offset = received
                    continue
                conflicts = 0
                if reply.get("received") != offset + len(part):
                    raise UploadError("chunk was not committed")
                offset += len(part)
        portal.call("POST", base + "/complete", body={})
        while True:
            receipt = portal.call("GET", base + "/receipt")
            if receipt.get("status") == "DONE":
                if any(
                    receipt.get(k) != v
                    for k, v in dict(spec, client_run_id=uid).items()
                ):
                    raise UploadError("archive receipt mismatch")
                verified = dict(spec, client_run_id=uid)
                if "artifact_id" in receipt:
                    verified["artifact_id"] = str(uuid.UUID(receipt["artifact_id"]))
                state.update(stage=3, receipt=verified)
                atomic(status_path, state)
                archive.unlink()
                return size
            if receipt.get("status") not in ("QUEUED", "PROCESSING"):
                raise UploadError("archive not verified")
            time.sleep(1)


def drain(cfg, run, version, seconds, live=False):
    deadline = time.monotonic() + seconds
    portal = Portal(cfg, version, deadline)
    portal.online_marker = LIVE / (read(run / "run_manifest.json")["client_run_id"] + ".online")
    # Only v2 manifests created for this build may travel under its credential.
    dirs = [run] + sorted(
        p.parent for p in run.parent.glob("*/run_manifest.json") if p.parent != run
    )
    total = 0
    errors = []
    attempted = set()
    for directory in dirs:
        if directory.is_symlink():
            continue
        try:
            m = read(directory / "run_manifest.json")
        except (OSError, ValueError) as err:
            errors.append(str(err))
            continue
        if not m or m.get("platform_build_id") != cfg["build_id"]:
            continue
        if live and directory != run and m.get("state") == "running":
            continue
        try:
            attempted.add(m["client_run_id"])
            total += sync_run(portal, cfg, directory, m, live=live and directory == run)
        except (UploadError, OSError, ValueError, KeyError) as err:
            errors.append(str(err))
        if time.monotonic() >= deadline:
            break
    outbox = run.parent / ".klburn-outbox" / cfg["build_id"]
    for path in sorted(outbox.glob("*/manifest.json")):
        if time.monotonic() >= deadline:
            break
        if (
            path.parent.name in attempted
            or path.is_symlink()
            or path.parent.is_symlink()
        ):
            continue
        try:
            saved = read(path)
            if saved["client_run_id"] != path.parent.name:
                raise UploadError("invalid outbox identity")
            total += sync_run(portal, cfg, run, saved, queued=path.parent)
        except (UploadError, OSError, ValueError, KeyError) as err:
            errors.append(str(err))
    if errors:
        portal.online_marker.unlink(missing_ok=True)
        raise UploadError(errors[0])
    return total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--run-dir", required=True)
    parser.add_argument("--version", default="")
    parser.add_argument("--seconds", type=int, default=300)
    parser.add_argument("--freeze", action="store_true")
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    marker = None
    try:
        cfg = load_config(args.config)
        if not Path(args.run_dir).is_dir():
            raise UploadError("run directory not found")
        run = Path(args.run_dir)
        if args.freeze:
            sync_run(None, cfg, run, read(run / "run_manifest.json"), freeze_only=True)
            return 0
        if not args.freeze and (run / "run_manifest.json").is_file():
            marker = LIVE / (str(uuid.UUID(read(run / "run_manifest.json")["client_run_id"])) + ".online")
        if args.live:
            def stop(_signum, _frame):
                raise SystemExit(0)
            signal.signal(signal.SIGTERM, stop)
            while read(run / "run_manifest.json")["state"] == "running":
                try:
                    drain(cfg, run, args.version, 20, live=True)
                except (UploadError, OSError, ValueError) as err:
                    print("event transfer:", err, file=sys.stderr, flush=True)
                time.sleep(10)
            return 0
        if (run / "run_manifest.json").is_file():
            size = drain(cfg, run, args.version, args.seconds)
        else:
            size = upload(cfg, args.run_dir, args.version, args.seconds)
    except (UploadError, OSError, ValueError) as err:
        print(str(err))
        return 1
    finally:
        if marker is not None:
            marker.unlink(missing_ok=True)
    print("uploaded %.1f MiB" % (size / (1 << 20)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
