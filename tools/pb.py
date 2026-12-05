#!/usr/bin/env python3
"""Owner-side tool for the public builder.

  pb.py run   [--os macos-15] [--no-wait]   run from inside a private repo checkout
  pb.py log   <ALIAS> <run_id> [--attempt N] [--outputs DIR]   fetch + decrypt a private log
  pb.py keygen                                                    one-time: make the log key pair
  pb.py r2-setup                                                  one-time: R2 bucket/token -> local config + builder secrets

`run` is the only door to the public build: it runs the repo's local gate (compile + lint),
refuses if that fails or if HEAD is not on the private remote, then dispatches the build,
waits, and prints the decrypted log's tail on failure.

The private repo carries .public-builder/config.json:
  {"alias": "RBT", "os": "macos-15", "gate": [["cargo", "clippy", "--workspace", "--locked", "--", "-D", "warnings"]]}

Local config (never committed): ~/.config/public-builder/
  log-key.pem    the RSA private key that opens every log (the public half is keys/log-recipient.pem)
  r2.json        {"endpoint": ..., "bucket": ..., "access_key_id": ..., "secret_access_key": ...}
                 read-only R2 token is enough here
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import io
import json
import os
import pathlib
import subprocess
import sys
import tarfile
import tempfile
import time

BUILDER = os.environ.get("PB_BUILDER_REPO", "LunarWerxs/public-builder")
CONF = pathlib.Path.home() / ".config" / "public-builder"
KEY = CONF / "log-key.pem"
PUB = pathlib.Path(__file__).resolve().parent.parent / "keys" / "log-recipient.pem"


def sh(*cmd: str, cwd: str | None = None, capture: bool = True, env: dict | None = None) -> str:
    r = subprocess.run(cmd, cwd=cwd, capture_output=capture, text=True, env=env)
    if r.returncode:
        raise SystemExit(f"failed: {' '.join(cmd[:3])} ...\n{(r.stderr or '')[-2000:]}")
    return (r.stdout or "").strip()


def r2_env() -> tuple[dict, dict]:
    cfg = json.loads((CONF / "r2.json").read_text())
    env = dict(os.environ, AWS_ACCESS_KEY_ID=cfg["access_key_id"],
               AWS_SECRET_ACCESS_KEY=cfg["secret_access_key"], AWS_DEFAULT_REGION="auto",
               AWS_REQUEST_CHECKSUM_CALCULATION="when_required",
               AWS_RESPONSE_CHECKSUM_VALIDATION="when_required")
    env.pop("AWS_PROFILE", None)
    return cfg, env


def unseal(blob: bytes) -> bytes:
    with tarfile.open(fileobj=io.BytesIO(blob)) as t:
        part = {m.name: t.extractfile(m).read() for m in t.getmembers()}
    if part["format.txt"].strip() != b"pbenc1":
        raise SystemExit("unknown sealed format")
    with tempfile.TemporaryDirectory() as d:
        kb = pathlib.Path(d, "key.bin"); kb.write_bytes(part["key.bin"])
        k, iv, m = sh("openssl", "pkeyutl", "-decrypt", "-inkey", str(KEY), "-pkeyopt",
                      "rsa_padding_mode:oaep", "-in", str(kb)).split()
        want = part["mac.txt"].decode().strip()
        got = hmac.new(m.encode(), part["data.ct"], hashlib.sha256).hexdigest()
        if not hmac.compare_digest(want, got):
            raise SystemExit("MAC mismatch: the sealed file was altered")
        ct = pathlib.Path(d, "data.ct"); ct.write_bytes(part["data.ct"])
        out = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-K", k, "-iv", iv, "-in", str(ct)],
                             capture_output=True, check=True)
        return out.stdout


def fetch(key: str) -> bytes | None:
    """S3 store (~/.config/public-builder/store.json) with AWS creds from the env (e.g. a vault
    lease: Connections shell, instance storage.connection); else the R2 config."""
    store = CONF / "store.json"
    if store.exists():
        cfg = json.loads(store.read_text())
        cmd = ["aws", "s3", "cp", "--only-show-errors", "--region", cfg["region"], f"s3://{cfg['bucket']}/{key}"]
        env = os.environ
    else:
        cfg, env = r2_env()
        cmd = ["aws", "s3", "cp", "--only-show-errors", f"s3://{cfg['bucket']}/{key}"]
    with tempfile.TemporaryDirectory() as d:
        dst = pathlib.Path(d, "f")
        extra = [] if store.exists() else ["--endpoint-url", cfg["endpoint"]]
        r = subprocess.run(cmd + [str(dst)] + extra, env=env, capture_output=True, text=True)
        if r.returncode:
            sys.stderr.write(r.stderr[-500:])
            return None
        return dst.read_bytes()


def cmd_log(a) -> int:
    base = f"{a.alias}/{a.run_id}-{a.attempt}"
    blob = fetch(f"{base}/log.pbenc")
    if blob is None:
        print(f"no log at {base}/log.pbenc"); return 1
    sys.stdout.write(unseal(blob).decode("utf-8", "replace"))
    if a.outputs:
        ob = fetch(f"{base}/outputs.pbenc")
        if ob is None:
            print("\n(no outputs for this run)")
        else:
            dst = pathlib.Path(a.outputs); dst.mkdir(parents=True, exist_ok=True)
            with tarfile.open(fileobj=io.BytesIO(unseal(ob)), mode="r:gz") as t:
                t.extractall(dst, filter="data")
            print(f"\noutputs -> {dst}")
    return 0


def cmd_keygen(_a) -> int:
    CONF.mkdir(parents=True, exist_ok=True)
    if KEY.exists():
        print(f"{KEY} already exists; not overwriting"); return 1
    sh("openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:4096", "-out", str(KEY))
    sh("openssl", "pkey", "-in", str(KEY), "-pubout", "-out", str(PUB))
    print(f"private: {KEY}  (back it up somewhere private; without it no log can be read)\npublic:  {PUB}")
    return 0


def cmd_run(a) -> int:
    root = sh("git", "rev-parse", "--show-toplevel")
    cfg = json.loads(pathlib.Path(root, ".public-builder", "config.json").read_text())
    alias, os_ = cfg["alias"], a.os or cfg.get("os", "macos-15")
    if sh("git", "status", "--porcelain", "--untracked-files=no", cwd=root):
        raise SystemExit("REFUSED: uncommitted changes; the builder builds a pushed commit")
    sha = sh("git", "rev-parse", "HEAD", cwd=root)
    sh("git", "fetch", "-q", "origin", cwd=root)
    if not sh("git", "branch", "-r", "--contains", sha, cwd=root):
        raise SystemExit(f"REFUSED: {sha[:12]} is not on origin yet; push it first")
    print(f"gate: {len(cfg.get('gate', []))} local check(s) for {alias}@{sha[:12]}")
    for step in cfg.get("gate", []):
        print("  $", " ".join(step))
        if subprocess.run(step, cwd=root).returncode:
            raise SystemExit("REFUSED: local gate failed; nothing was sent to GitHub")
    since = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 5))
    sh("gh", "workflow", "run", "build.yml", "-R", BUILDER, "-f", f"project={alias}", "-f", f"ref={sha}",
       "-f", f"os={os_}")
    run_id = None
    for _ in range(30):
        time.sleep(3)
        runs = json.loads(sh("gh", "run", "list", "-R", BUILDER, "-w", "build.yml", "-e", "workflow_dispatch",
                             "--json", "databaseId,createdAt,displayTitle", "-L", "10"))
        hit = [r for r in runs if r["createdAt"] >= since and r["displayTitle"] == f"build {alias} {os_}"]
        if hit:
            run_id = hit[-1]["databaseId"]; break
    if not run_id:
        raise SystemExit("dispatched, but could not find the run")
    print(f"run {run_id}: https://github.com/{BUILDER}/actions/runs/{run_id}")
    if a.no_wait:
        return 0
    subprocess.run(["gh", "run", "watch", str(run_id), "-R", BUILDER, "--exit-status", "-i", "30"],
                   capture_output=True)
    info = json.loads(sh("gh", "run", "view", str(run_id), "-R", BUILDER, "--json", "conclusion,attempt"))
    print(f"conclusion: {info['conclusion']}")
    print(f"log: python {pathlib.Path(__file__).name} log {alias} {run_id} --attempt {info['attempt']}")
    return 0 if info["conclusion"] == "success" else 1


def cmd_r2_setup(_a) -> int:
    """Prompt for the R2 bucket + token (hidden input), write r2.json, set the builder's secrets."""
    import getpass
    acct = input("Cloudflare account id: ").strip()
    bucket = input("R2 bucket name [public-builder-logs]: ").strip() or "public-builder-logs"
    kid = input("R2 token Access Key ID: ").strip()
    sec = getpass.getpass("R2 token Secret Access Key (hidden): ").strip()
    endpoint = f"https://{acct}.r2.cloudflarestorage.com"
    CONF.mkdir(parents=True, exist_ok=True)
    (CONF / "r2.json").write_text(json.dumps({"endpoint": endpoint, "bucket": bucket,
                                              "access_key_id": kid, "secret_access_key": sec}))
    for name, val in (("PB_R2_ENDPOINT", endpoint), ("PB_R2_BUCKET", bucket),
                      ("PB_R2_ACCESS_KEY_ID", kid), ("PB_R2_SECRET_ACCESS_KEY", sec)):
        subprocess.run(["gh", "secret", "set", name, "-R", BUILDER], input=val, text=True, check=True,
                       capture_output=True)
    print(f"wrote {CONF / 'r2.json'} and set 4 secrets on {BUILDER}")
    cfg, env = r2_env()
    probe = CONF / "probe.txt"; probe.write_text("ok")
    r = subprocess.run(["aws", "s3", "cp", "--only-show-errors", str(probe), f"s3://{bucket}/_probe.txt",
                        "--endpoint-url", endpoint], env=env, capture_output=True, text=True)
    probe.unlink()
    print("R2 write probe:", "ok" if r.returncode == 0 else f"FAILED {r.stderr.strip()[:300]}")
    return r.returncode


def main() -> int:
    p = argparse.ArgumentParser()
    s = p.add_subparsers(dest="cmd", required=True)
    r = s.add_parser("run"); r.add_argument("--os"); r.add_argument("--no-wait", action="store_true")
    l = s.add_parser("log"); l.add_argument("alias"); l.add_argument("run_id")
    l.add_argument("--attempt", default="1"); l.add_argument("--outputs")
    s.add_parser("keygen"); s.add_parser("r2-setup")
    a = p.parse_args()
    return {"run": cmd_run, "log": cmd_log, "keygen": cmd_keygen, "r2-setup": cmd_r2_setup}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
