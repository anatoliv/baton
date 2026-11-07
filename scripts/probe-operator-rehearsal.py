#!/usr/bin/env python3
"""Synthetic real-service rehearsal. No host ports, network, production or real credentials.

Uses the public O/S/31 fixtures from ShareEnforcementTests and existing crypto
vectors. The CLI's injected runner binds its unchanged transport to one exact
owned container instead of its production container name. Never selects a daemon
from ambient context. Preserves the stopped container, store and receipts.
"""
import argparse
import base64
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import time

IMAGE = "sha256:82f239dbc2a9eaacaba3d41e32aaf35c2cf4ed5659ea2cc2cfc043d47b3655a8"
SOURCE = "e9bed1a7f5b89c5667a91d85a52d46e431f98991"
CONTEXT = "desktop-linux"
NAME = "baton-tbx-8703-rehearsal-20261028"
ROOT = Path(__file__).resolve().parents[1]


def docker(*args, input=None):
    result = subprocess.run(["docker", "--context", CONTEXT, *args], input=input,
                            capture_output=True, timeout=30)
    if result.returncode:
        raise subprocess.CalledProcessError(result.returncode, args[0], stderr=result.stderr)
    return result.stdout


def save(path, value):
    with path.open("x", encoding="utf-8") as stream:
        os.chmod(path, 0o600)
        json.dump(value, stream, indent=2)
        stream.write("\n")


def run(directory):
    directory.mkdir(mode=0o700)
    (directory / "store").mkdir(mode=0o700)
    config = directory / "fixture.env"
    # Public test fixtures, granting access only inside this networkless container.
    token = "O" * 48
    owner = base64.urlsafe_b64encode(bytes([31]) * 32).decode().rstrip("=")
    values = {"BATON_SHARE_DATA": "/fixturestore", "BATON_SHARE_BIND": "127.0.0.1",
              "BATON_SHARE_PUBLIC_BASE": "https://fixture.invalid", "BATON_SHARE_BLOB_DELIVERY": "direct",
              "BATON_SHARE_ENFORCEMENT_ENABLED": "1", "BATON_SHARE_OPERATOR_TOKEN": token,
              "BATON_SHARE_ADMIN_TOKEN": "S" * 48, "BATON_SHARE_ENFORCEMENT_RETENTION_SECONDS": "3600",
              "BATON_SHARE_ENFORCEMENT_AUDIT_SECONDS": "7200", "BATON_SHARE_ENFORCEMENT_REASON_CODES": "review,correction"}
    with config.open("x") as stream:
        os.chmod(config, 0o600)
        stream.write("".join(k + "=" + v + "\n" for k, v in values.items()))
    vectors = json.loads((ROOT / "specs/share-crypto/vectors.json").read_text())
    vector = next(v for v in vectors["positive"] if v["purpose"] == "audio" and len(v["ciphertext"]) > 100)
    audio = base64.b64decode(vector["ciphertext"], validate=True)
    (directory / "audio.bsh").write_bytes(audio)
    os.chmod(directory / "audio.bsh", 0o600)
    spec = importlib.util.spec_from_file_location("operator_cli", ROOT / "scripts/share-enforce.py")
    cli = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(cli)
    name = NAME + "-" + directory.name.rsplit("-", 1)[-1]
    volume = name + "-data"
    assert not docker("volume", "ls", "--filter", "name=^" + volume + "$", "--format", "{{.Name}}").strip()
    docker("volume", "create", "--label", "baton.rehearsal=TBX-8703", volume)
    cid = docker("create", "--name", name, "--network", "none", "--read-only",
                 "--label", "baton.rehearsal=TBX-8703", "--cap-drop", "ALL",
                 "--security-opt", "no-new-privileges:true", "--user", "0:0",
                 "--tmpfs", "/tmp:rw,noexec,nosuid", "--mount", f"type=volume,src={volume},dst=/fixturestore",
                 "--env-file", str(config), IMAGE).decode().strip()
    assert re.fullmatch(r"[a-f0-9]{64}", cid)
    save(directory / "container.json", {"id": cid, "image": IMAGE, "source": SOURCE, "context": CONTEXT, "volume": volume})
    summary = {"source": SOURCE, "image": IMAGE, "synthetic": True, "checks": [],
               "production_actions": 0, "published_ports": 0, "network": "none", "whole_task_complete": False}

    def check(name, predicate):
        assert predicate, name
        summary["checks"].append(name)

    def http(method, path, body=None, auth=None, upload=False):
        settings = 'request = ' + json.dumps(method) + '\n'
        if auth:
            settings += 'header = ' + json.dumps("Authorization: Bearer " + auth) + '\n'
        if body is not None:
            settings += 'header = "Content-Type: application/json"\ndata = ' + json.dumps(json.dumps(body)) + '\n'
        if upload:
            settings += 'header = "Content-Type: application/octet-stream"\ndata-binary = "@/tmp/rehearsal.bsh"\n'
        raw = docker("exec", "-i", cid, "curl", "--disable", "--noproxy", "*", "-sS", "--max-time", "10",
                     "--write-out", "\n%{http_code}", "--config", "-", "http://127.0.0.1:8790" + path,
                     input=settings.encode())
        payload, code = raw.rsplit(b"\n", 1)
        return int(code), payload

    lost_response = {"enabled": False, "apply_calls": 0, "recovery_calls": 0}

    def cli_runner(argv, **kwargs):
        assert argv[:5] == ["docker", "exec", "-i", "baton-share", "curl"]
        result = subprocess.run(["docker", "--context", CONTEXT, "exec", "-i", cid, *argv[4:]], **kwargs)
        if argv[-1].endswith("/apply"):
            lost_response["apply_calls"] += 1
            if lost_response["enabled"]:
                lost_response["enabled"] = False
                raise subprocess.TimeoutExpired("synthetic lost response after real apply", 15)
        if "/operations/" in argv[-1]:
            lost_response["recovery_calls"] += 1
        return result

    original_fetch = cli.fetch
    # apply() supplies its ordinary default runner explicitly: bind that too.
    cli.fetch = lambda tok, route, body=None, runner=None: original_fetch(tok, route, body, runner=cli_runner)

    def command(args):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            rc = cli.main(["--env-file", str(config), *args])
        assert rc == 0, "CLI phase refused"
        return json.loads(output.getvalue())

    def plan(action, share=None, reference=None):
        out = directory / (action + "-" + str(time.time_ns()) + ".json")
        args = ["--action", action, "--case-reference", "synthetic_8703", "--reason-code", "review", "--output", str(out)]
        args += ["--share-id", share] if share else ["--suspension-reference", reference]
        command(args)
        return out

    try:
        docker("start", cid)
        docker("exec", "-i", cid, "sh", "-c", "cat > /tmp/rehearsal.bsh", input=audio)
        health = False
        for _ in range(3):
            try:
                health = http("GET", "/health")[0] == 200
            except subprocess.CalledProcessError:
                continue
            if health:
                break
        check("fixture health", health)
        network = docker("inspect", "--format", "{{.HostConfig.NetworkMode}} {{json .HostConfig.PortBindings}}", cid).decode().strip()
        check("network none and no published ports", network in ["none {}", "none null"])
        created = http("POST", "/v1/share/shares", {"expiresInSeconds": 86400, "playCap": 100,
                       "preview": {"title": "Synthetic rehearsal", "durationSeconds": 40},
                       "audioBytes": len(audio), "audioSHA256": hashlib.sha256(audio).hexdigest(),
                       "client": {"platform": "macos", "appVersion": "rehearsal"}}, owner)
        check("synthetic share created", created[0] == 201)
        share = json.loads(created[1])["id"]
        check("ciphertext upload", http("PUT", "/v1/share/shares/" + share + "/audio", auth=owner, upload=True)[0] == 200)
        check("finalize", http("POST", "/v1/share/shares/" + share + "/finalize", auth=owner)[0] == 200)
        disable = plan("disable-share", share)
        check("plan is read only", http("GET", "/v1/share/p/" + share)[0] == 200)
        lost_response["enabled"] = True
        applied = command(["--apply", "--plan", str(disable)])
        check("lost apply response recovered without second apply", lost_response["apply_calls"] == 1 and lost_response["recovery_calls"] == 1)
        check("disable applied", applied["outcome"] == "applied" and applied["affectedCount"] == 1)
        check("metadata and audio denied", all(http("GET", "/v1/share/p/" + share + suffix)[0] == 410 for suffix in ["", "/audio"]))
        recovered = command(["--recover", applied["operationID"]])
        check("receipt recovered with no cleanup failures", recovered["operationID"] == applied["operationID"] and recovered["cleanupFailed"] == 0)
        replayed = command(["--apply", "--plan", str(disable)])
        check("replay same immutable receipt", replayed == applied)
        restore = plan("restore-share", share)
        check("restore applied", command(["--apply", "--plan", str(restore)])["outcome"] == "applied")
        code, restored = http("GET", "/v1/share/p/" + share + "/audio")
        check("same ciphertext restored", code == 200 and restored == audio)
        suspend = command(["--apply", "--plan", str(plan("suspend-sharer", share))])
        reference = suspend["suspensionReference"]
        inventory = command(["--list-suspensions"])
        check("suspension reference retained", any(x["reference"] == reference for x in inventory["suspensions"]))
        docker("restart", "--time", "5", cid)
        check("suspension persists through service restart", http("GET", "/v1/share/p/" + share)[0] == 410)
        unsuspend = command(["--apply", "--plan", str(plan("unsuspend-sharer", reference=reference))])
        check("reference reversal applied", unsuspend["outcome"] == "applied")
        check("unsuspend does not restore held share", http("GET", "/v1/share/p/" + share)[0] == 410)
        check("active suspension inventory empty", command(["--list-suspensions"])["suspensions"] == [])
        summary["result"] = "PASS"
    except Exception as error:
        summary["result"] = "FAIL"
        summary["failed_type"] = type(error).__name__
        if getattr(error, "stderr", None):
            save(directory / "failure-diagnostic.json", {"stderr": error.stderr.decode(errors="replace")})
        raise
    finally:
        docker("stop", "--time", "5", cid)
        state = docker("inspect", "--format", "{{.State.Running}} {{.State.Pid}}", cid).decode().strip()
        summary["cleanup_qualified"] = state == "false 0"
        summary["passed"] = len(summary["checks"])
        summary["failed"] = int(summary.get("result") != "PASS")
        summary["skipped"] = 0
        save(directory / "summary.json", summary)
        print(json.dumps(summary))
        if not summary["cleanup_qualified"]:
            raise RuntimeError("fixture cleanup unqualified; retain ownership")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    assert args.directory.parent == Path("/private/tmp") and re.fullmatch(r"baton-8703-[a-z0-9-]+", args.directory.name)
    run(args.directory)
