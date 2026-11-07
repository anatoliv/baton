#!/usr/bin/env python3
"""Refuse new compiled service hosts; user-entered addresses have no literal host."""
import fnmatch
import ipaddress
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit

ROOT = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
ALLOWLIST = Path(__file__).with_name("service-host-allowlist.txt")
SOURCE_ROOTS = ("app/Sources/", "ios/Sources/", "watch/Sources/", "Shared/")
EXTENSIONS = {".swift", ".plist", ".entitlements", ".xcconfig"}
URL = re.compile(r"https?://[^\s\"'`<>,;)]+", re.I)
PRIVATE = re.compile(r"\b(?:[A-Za-z0-9-]+\.)+ts\.net\b|\b172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b", re.I)


def in_scope(path):
    name = path.as_posix()
    source = name.startswith(SOURCE_ROOTS) or re.match(r"Packages/[^/]+/Sources/", name)
    config = name in {"app/project.yml", "ios/project.yml"} or (
        len(path.parts) == 2 and path.parts[0] in {"app", "ios"}
        and path.suffix == ".entitlements")
    return bool(config or (source and path.suffix in EXTENSIONS))


def source_files():
    # Honor ignores, especially private release inputs. Include untracked source so the
    # merge lint sees a new file before it has been staged. Planted trees need no Git repo.
    top = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--show-toplevel"],
                         capture_output=True, text=True)
    if top.returncode == 0 and Path(top.stdout.strip()).resolve() == ROOT:
        result = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--cached",
                                 "--others", "--exclude-standard"], capture_output=True, check=True)
        names = {Path(x.decode()) for x in result.stdout.split(b"\0") if x}
    else:
        names = {p.relative_to(ROOT) for p in ROOT.rglob("*") if p.is_file()}
    return sorted(p for p in names if in_scope(p) and (ROOT / p).is_file())


def main():
    rules = []
    for n, line in enumerate(ALLOWLIST.read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split()
        if len(fields) != 3 or fields[1] not in {
            "website", "appcast", "link-host", "third-party", "example", "loopback-detect"
        }:
            raise ValueError("invalid host allowlist row %d" % n)
        rules.append(fields)
    failures = []
    files = source_files()
    if not files:
        raise ValueError("no source/config files found")
    for relative in files:
        stack = []
        lines = (ROOT / relative).read_text().splitlines()
        for number, line in enumerate(lines, 1):
            context = "\n".join(lines[max(0, number - 8):number])
            text = line.strip()
            if text.startswith(("//", "/*", "*", "<!--")):
                continue
            if text.startswith("#if "):
                condition = text[4:].split("//", 1)[0].strip()
                stack.append("||" not in condition and any(
                    term.strip().strip("() ") == "DEBUG" for term in condition.split("&&")))
            elif text.startswith("#elseif ") and stack:
                stack[-1] = text[8:].strip() == "DEBUG"
            elif text == "#else" and stack:
                stack[-1] = False
            elif text == "#endif" and stack:
                stack.pop()
            # CIDR notation is a network definition, never an endpoint grant.
            for match in PRIVATE.finditer(line):
                suffix = line[match.end():]
                if not re.match(r"/\d{1,2}(?:\b|$)", suffix):
                    failures.append((relative, number, "private/tailnet host"))
            for match in URL.finditer(line):
                literal = match.group().rstrip(".")
                try:
                    host = urlsplit(literal).hostname
                except ValueError:
                    host = None
                if not host or host in {"…", "..."} or not re.search(r"[A-Za-z0-9]", host):
                    continue  # Scheme-only instructions such as "start with https://".
                host = host.lower()
                if "\\(" in host:
                    continue  # The host itself is supplied at runtime, unlike a dynamic port.
                try:
                    loopback = ipaddress.ip_address(host).is_loopback
                except ValueError:
                    loopback = host == "localhost"
                approved = [purpose for allowed, purpose, file in rules
                            if host == allowed and fnmatch.fnmatchcase(relative.as_posix(), file)]
                if loopback:
                    placeholder = (relative.as_posix() == "Packages/BatonSpeech/Sources/BatonSpeech/SpeechConfig.swift"
                                   and re.search(r"static let (?:kokoro|chatterbox|whisper)Placeholder\s*=", line))
                    if any(stack) or placeholder:
                        continue
                    # Even in an approved detection file, a new default getter is not
                    # a detection probe. The planted nil-coalescing regression pins this.
                    detection_constant = re.search(r"static let (?:ollama|lmStudio|kokoro)BaseURL\s*=", line)
                    own_mcp_endpoint = (relative.as_posix() == "app/Sources/Baton/MCP/AgentAccessInfo.swift"
                                        and line.strip() == '"http://127.0.0.1:\\(port)/mcp"')
                    if "loopback-detect" in approved and "??" not in context and (detection_constant or own_mcp_endpoint):
                        continue
                    failures.append((relative, number, "loopback outside detection/placeholder/DEBUG"))
                elif not approved:
                    failures.append((relative, number, "unlisted literal host " + host))
                elif host == "batonmusic.app" and re.search(r"(?:Share\w*Client|defaultBase)", context):
                    failures.append((relative, number, "developer host used as a client base"))
    for path, line, reason in failures:
        print("%s:%d: %s" % (path, line, reason))
    if failures:
        return 1
    print("service hosts: %d source/config files checked, clean" % len(files))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print("service-host lint unavailable: %s" % type(error).__name__, file=sys.stderr)
        sys.exit(2)
