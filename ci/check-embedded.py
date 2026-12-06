#!/usr/bin/env python3
"""Check the scripts embedded in warp-setup.sh heredocs.

The installer writes several files from heredocs (`cat > path <<'EOS'`).
A typo inside one of them is invisible to `bash -n` on the outer script, so
this walks the heredocs and validates each one by type:
  * .json            -> json.loads
  * <<'PY'           -> py_compile
  * shell scripts    -> bash -n
  * .service/.timer/.rules -> skipped (not shell/python/json)
"""
import json
import os
import re
import subprocess
import sys
import tempfile

HEREDOC = re.compile(r"\s*cat > (\S+) <<'(\w+)'")


def blocks(path):
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    i = 0
    while i < len(lines):
        match = HEREDOC.match(lines[i])
        if not match:
            i += 1
            continue
        target = match.group(1).strip('"')
        delim = match.group(2)
        i += 1
        body = []
        while i < len(lines) and lines[i] != delim:
            body.append(lines[i])
            i += 1
        yield target, delim, "\n".join(body) + "\n"
        i += 1


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: check-embedded.py <script>")
    bad = 0
    for target, delim, body in blocks(sys.argv[1]):
        if target.endswith(".json"):
            try:
                json.loads(body)
                ok = True
            except ValueError as exc:
                print(f"FAIL json {target}: {exc}")
                ok = False
        elif delim == "PY":
            with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as tmp:
                tmp.write(body)
                name = tmp.name
            ok = subprocess.run([sys.executable, "-m", "py_compile", name]).returncode == 0
            os.unlink(name)
        elif delim == "EOS" and not target.endswith((".service", ".timer", ".rules")):
            ok = subprocess.run(["bash", "-n"], input=body.encode()).returncode == 0
        else:
            continue
        print(("OK   " if ok else "FAIL ") + target)
        if not ok:
            bad = 1
    sys.exit(bad)


if __name__ == "__main__":
    main()
