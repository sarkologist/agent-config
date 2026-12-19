"""Catch accidental automated use of desktop Firefox and abandoned test browsers."""
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

FLAGS = re.compile(r"(?<![\w-])--?(?:headless|marionette|no-remote|profile|remote-debugging-port)\b")
DESKTOP = r"(?:/(?:System/)?Applications/Firefox\.app/Contents/MacOS/|/usr/(?:local/)?bin/)?firefox"
SHELL = re.compile(
    r"""(?:^|[;&|])\s*(?P<prefix>(?:(?:exec|env|nohup|sudo|\w+=\S+)\s+)*)"""
    rf"""(?:(?P<quote>['"]?){DESKTOP}(?P=quote)(?=\s|$)|open\s+[^;\n|]*?\bFirefox\b)(?P<args>[^;\n|]*)""",
    re.M)
PROCESS = re.compile(
    r"\b(?:Popen|run|call|check_call|check_output|spawn(?:Sync)?|execFile(?:Sync)?|system|exec)\s*"
    rf"""\(\s*\[?\s*['"]{DESKTOP}(?=['"\s])([^)]*)""")
RUNNER = re.compile(r"(?:python[\d.]*|node|bash|zsh|sh|ruby|perl)$")


def launches(source, *, shell=False):
    if "firefox" not in source.lower():
        return False
    for match in SHELL.finditer(source.replace("\\\n", " ")):
        if ("MOZ_HEADLESS=" in match["prefix"] or FLAGS.search(match["args"])
                or re.search(r"(?:^|[;\n&])\s*(?:export\s+)?MOZ_HEADLESS=\S+", source[:match.start()])):
            return True
    # Interpret program text only in scripts and interpreter input. A search
    # for a Selenium call or a desktop executable path is harmless.
    if shell and not re.search(
            r"(?:^|[;&|\n])\s*(?:\S+/)?(?:python[\d.]*|node|ruby|perl|bash|sh|zsh)\s+"
            r"(?:-[ce]\b|--eval\b|(?:-\s+)?<<)", source):
        return False
    if (re.search(r"\bwebdriver\.Firefox\s*\(", source)
            or (re.search(r"from\s+selenium\.webdriver\s+import\s+Firefox\b", source)
                and re.search(r"\bFirefox\s*\(", source))):
        return True
    if re.search(rf"""executable_?[Pp]ath['"]?\s*[:=]\s*['"]{DESKTOP}['"]""", source):
        return True
    return any(FLAGS.search(match[1]) for match in PROCESS.finditer(source))


def unsafe(command, cwd):
    if launches(command, shell=True):
        return True
    # Look one level into a directly invoked script, including "cd dir && python check.py".
    for part in re.split(r"&&|\|\||[;\n|]", command):
        try:
            args = shlex.split(part)
        except ValueError:
            continue
        while args and ("=" in args[0] or args[0] == "env"):
            args.pop(0)
        if not args:
            continue
        if args[0] == "cd" and len(args) == 2:
            cwd = cwd / Path(args[1]).expanduser()
            continue
        if RUNNER.fullmatch(Path(args[0]).name):
            args = args[1:]
            while args and args[0].startswith("-"):
                args.pop(0)
        elif "/" not in args[0]:
            continue
        if args:
            path = cwd / Path(args[0]).expanduser()
            try:
                if path.is_file() and path.stat().st_size <= 512 * 1024:
                    with path.open("rb") as script:
                        if launches(script.read(512 * 1024).decode(errors="ignore")):
                            return True
            except OSError:
                pass
    return False


def orphans():
    rows = subprocess.check_output(
        ["ps", "-ww", "-U", str(os.getuid()), "-o", "pid=,ppid=,command="],
        text=True, errors="replace", timeout=3)
    found = set()
    for row in rows.splitlines():
        fields = row.split(None, 2)
        if len(fields) != 3 or fields[1] != "1":
            continue
        pid, cmd = fields[0], fields[2]
        if (re.match(r"(?:/.*?/)?firefox(?:-bin)? ", cmd)
                and re.search(r" --?profile[ =]/(?:private/)?(?:tmp|var/folders|var/tmp)/", cmd)
                and re.search(r" --?(?:marionette|headless|juggler-pipe|no-remote)\b", cmd)
                and "-contentproc" not in cmd):
            found.add(pid)
    return found


def main(data):
    event = data["hook_event_name"]
    if event == "PreToolUse" and unsafe(data["tool_input"]["command"], Path(data["cwd"])):
        deny("Automated tests can divert web links into desktop Firefox. "
             "Use Playwright's bundled Firefox without executablePath.")
    if data.get("stop_hook_active"):
        return
    # Ignore pre-existing orphans. A Stop check covers interrupted shell calls.
    key = hashlib.sha256(data["session_id"].encode()).hexdigest()
    state = Path.home() / ".claude/state/firefox-guard" / key
    if event == "PreToolUse":
        if not state.exists():
            state.parent.mkdir(parents=True, exist_ok=True)
            baseline = orphans()
            try:
                with state.open("x") as f:
                    json.dump(sorted(baseline), f)
            except FileExistsError:
                pass
    elif state.exists():
        new = orphans() - set(json.loads(state.read_text()))
        if event == "Stop":
            state.unlink(missing_ok=True)
        if new:
            deny("Firefox cleanup check failed. New orphaned temporary-profile PID(s) "
                 + ", ".join(sorted(new)) + ". Verify ownership and profile before cleanup. "
                 "Do not close another session's browser or lose user tabs.")


def deny(message):
    print(message, file=sys.stderr)
    sys.exit(2)


if __name__ == "__main__":
    try:
        main(json.load(sys.stdin))
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        print("Firefox cleanup check unavailable:", error, file=sys.stderr)
        sys.exit(1)
