"""Check local Codex hook registrations and trust. --install only appends missing groups."""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

EXAMPLE = Path(__file__).parent / "codex/hooks.example.json"
LIVE = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "hooks.json"


def command(value):
    return value.replace("bash ~/.claude/", f"bash {Path.home()}/.claude/", 1)


def registrations(doc):
    for event, groups in doc.get("hooks", {}).items():
        for group in groups:
            for hook in group["hooks"]:
                yield (event, group.get("matcher"), command(hook.get("command", ""))), hook


def missing(doc):
    # Order is part of the trust key. Never sort, replace, or insert before a live group.
    example = json.loads(EXAMPLE.read_text())
    wanted = dict(registrations(example))
    commands = {k[2] for k in wanted}
    seen = set()
    for key, hook in registrations(doc):
        if key[2] not in commands:
            continue
        if key in seen or key not in wanted or dict(hook, command=key[2]) != dict(wanted[key], command=key[2]):
            raise ValueError(f"duplicate or changed entry for {key}. Review {LIVE} before installing")
        seen.add(key)
    return {key: hook for key, hook in wanted.items() if key not in seen}


def install(path, original, doc, additions):
    if not additions:
        return
    for (event, matcher, _), hook in additions.items():
        group = {"hooks": [hook]}
        if matcher:
            group["matcher"] = matcher
        doc.setdefault("hooks", {}).setdefault(event, []).append(group)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
        f.write((json.dumps(doc, indent=2) + "\n").encode())
    try:
        if path.is_symlink() or (path.read_bytes() if path.exists() else None) != original:
            raise ValueError(f"{path} changed or is a link. Left it alone")
        tmp.replace(path)
    finally:
        if tmp.exists():
            tmp.unlink()


def discovered():
    # Ask Codex itself. A trust record can still exist after its hash stopped matching.
    def timeout(*_):
        raise TimeoutError("hooks/list timed out")

    signal.signal(signal.SIGALRM, timeout)
    with subprocess.Popen(["codex", "app-server"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as proc:
        signal.alarm(15)
        try:
            def request(method, params, ident=None):
                msg = {"method": method, "params": params}
                if ident is not None:
                    msg["id"] = ident
                print(json.dumps(msg), file=proc.stdin, flush=True)
                if ident is None:
                    return
                for line in proc.stdout:
                    reply = json.loads(line)
                    if reply.get("id") == ident:
                        if "error" in reply:
                            raise ValueError(reply["error"])
                        return reply["result"]
                raise ValueError(f"Codex closed before replying to {method}")

            request("initialize", {"clientInfo": {"name": "link-check", "version": "1"},
                                   "capabilities": {"experimentalApi": True}}, 1)
            request("initialized", {})
            return request("hooks/list", {"cwds": [str(Path.cwd())]}, 2)["data"][0]
        finally:
            signal.alarm(0)
            proc.kill()


def inactive(doc, result):
    if result.get("errors"):
        raise ValueError(result["errors"])
    active = {(h["eventName"], h["matcher"], command(h["command"]))
              for h in result["hooks"] if h["source"] == "user" and h.get("handlerType") == "command"
              and h["enabled"] and h["trustStatus"] == "trusted" and not h.get("async")}
    for (event, matcher, cmd), _ in registrations(doc):
        if (event[0].lower() + event[1:], matcher, cmd) not in active:
            yield event, matcher, cmd


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", action="store_true", help="append missing registrations without changing trust")
    args = parser.parse_args()
    if LIVE.is_symlink():
        raise ValueError(f"{LIVE} is a link. Keep hooks.json a regular file")
    original = LIVE.read_bytes() if LIVE.exists() else None
    doc = json.loads(original) if original is not None else {}
    additions = missing(doc)
    if args.install and additions:
        install(LIVE, original, doc, additions)
        print(f"Added {len(additions)} groups to {LIVE}. Review them in codex /hooks.")
        return
    bad = False
    for key in additions:
        print("MISSING  ", *key, "(python3 codex-hooks.py --install)")
        bad = True
    for key in inactive(json.loads(EXAMPLE.read_text()), discovered()):
        if key not in additions:
            print("INACTIVE ", *key, "(review in codex /hooks)")
            bad = True
    sys.exit(int(bad))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
        sys.exit(f"Cannot verify Codex hooks: {error}")
