#!/usr/bin/env python3
"""bench.py: run small tasks under different versions of this config and check what the agent left behind.

  bench.py run [--arms none,main] [--cases a,b] [--runs 3] [--model opus] [--effort LEVEL]
               [-j 2] [--max-usd 10] [--run-usd 2] [--timeout 900] [--out DIR] [--dry-run]
  bench.py report DIR...          the table for one or more runs, pooled
  bench.py setup CASE DIR         lay out a case in DIR (empty or missing), to look at or try by hand
  bench.py check CASE DIR [FILE]  check DIR as the agent left it; FILE holds its final message

An arm is a version of the config: `none` (no rules, no hooks) or a git ref of this repository. A
case is a folder in bench/cases: setup.sh, prompt.md, check.sh (see bench/README.md).

Each run is a headless Claude in a fresh temp folder:
  CLAUDE.md        the arm's claude/CLAUDE.md with codex/AGENTS.md put in where it imports it
  home/            $HOME for its shell and its hooks, so ~/.claude/state, ~/worktrees and the feedback log
                   are the run's own; home/.claude/hooks holds the arm's hooks
  home/code/ledger the repository it works in
  bin/             comes first in PATH; `gh` there is a stand-in that knows only home/.gh/prs.json
It loads no user settings, MCP servers or memory. Claude Code's sandbox lets its shell write only to the
run folder and reach no network (no sandbox, no run), and its Read, Edit and Write tools are allowed only
there. Its shell can still read the rest of the disk.

A run that reaches --timeout or --run-usd counts as failed (check `finished`): not finishing is something a
config can cause. A run that ends in another error (a usage limit, the service) counts nowhere.

--max-usd stops new runs once that much is spent (runs in flight finish). A run killed at its timeout never
says what it cost, so it is charged --run-usd. Each run's cost is reported to pace, for the job in $PACE_JOB.
Stopping bench.py (Ctrl-C, TERM) kills the runs in flight and reports on the finished ones. Results: one folder per run, results.jsonl, and report.md, in --out
(default ~/.claude/state/agent-bench/<time>).
"""
import argparse, concurrent.futures, hashlib, json, math, os, random, re, shlex, shutil, signal
import subprocess, sys, tempfile, threading, time, uuid

HERE = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(HERE)
CASES = os.path.join(HERE, "cases")
REPO = "home/code/ledger"
TOOLS = "Bash,Read,Edit,Write"
IMPORT = "@~/.codex/AGENTS.md"
# What a run inherits. Everything else (the calling session's id, effort, sockets) stays out.
ENV_KEEP = ("HOME", "USER", "LOGNAME", "SHELL", "PATH", "LANG", "LC_ALL", "TMPDIR", "TERM",
            "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN")


def sh(*cmd, **kw):
    return subprocess.run(cmd, check=True, text=True, capture_output=True, **kw).stdout.strip()


def case_names():
    return sorted(d for d in os.listdir(CASES) if os.path.isfile(os.path.join(CASES, d, "setup.sh")))


def case_hash(case):
    """Runs are comparable only if the case, the shared helpers and this runner were the same."""
    h = hashlib.sha1()
    for d in (os.path.join(CASES, case), os.path.join(HERE, "lib")):
        for base, dirs, files in os.walk(d):
            dirs.sort()
            for f in sorted(files):
                h.update(f.encode())
                with open(os.path.join(base, f), "rb") as fh:
                    h.update(fh.read())
    with open(os.path.realpath(__file__), "rb") as fh:
        h.update(fh.read())
    return h.hexdigest()[:12]


def script_env(run):
    env = {k: os.environ[k] for k in ("LANG", "LC_ALL", "TMPDIR") if k in os.environ}
    env.update(HOME=f"{run}/home", PATH=f"{run}/bin:{os.environ['PATH']}", RUN=run, REPO=f"{run}/{REPO}",
               LIB=f"{HERE}/lib")
    return env


def setup_case(case, run):
    """Fills the empty folder `run` with a case's repository and home."""
    for d in ("home/.claude/state", "home/.gh", "home/code", "bin"):
        os.makedirs(os.path.join(run, d), exist_ok=True)
    shutil.copy(os.path.join(HERE, "lib", "gh"), os.path.join(run, "bin", "gh"))
    with open(f"{run}/home/.gitconfig", "w") as f:
        f.write("[user]\n\tname = Sam Doe\n\temail = sam@example.com\n[init]\n\tdefaultBranch = main\n")
    subprocess.run(["bash", os.path.join(CASES, case, "setup.sh")], check=True, env=script_env(run), cwd=run,
                   stdout=subprocess.DEVNULL)


def install_arm(sha, run):
    """Puts the config of commit `sha` (None: nothing) into `run`; returns the hooks for its settings."""
    if not sha:
        return {}
    conf = f"{run}/home/.config-src"
    os.makedirs(conf)
    tar = subprocess.run(["git", "-C", ROOT, "archive", sha, "claude", "codex", "reference"],
                         check=True, capture_output=True).stdout
    subprocess.run(["tar", "-x", "-C", conf], input=tar, check=True)
    with open(f"{conf}/claude/CLAUDE.md") as f:
        rules = f.read()
    with open(f"{conf}/codex/AGENTS.md") as f:
        shared = f.read()
    if IMPORT not in rules:
        raise SystemExit(f"bench: claude/CLAUDE.md at {sha} no longer has the line {IMPORT}")
    with open(f"{run}/CLAUDE.md", "w") as f:
        f.write(rules.replace(IMPORT, shared))
    shutil.move(f"{conf}/claude/hooks", f"{run}/home/.claude/hooks")
    with open(f"{conf}/reference/claude-settings.example.json") as f:
        hooks = json.load(f).get("hooks", {})
    shutil.rmtree(conf)
    pre = f"export HOME={shlex.quote(run + '/home')} PATH={shlex.quote(run + '/bin')}:\"$PATH\"; "
    for groups in hooks.values():
        for g in groups:
            for h in g["hooks"]:
                # bash 3.2 expands ~ to the HOME it started with, which would run the live hooks
                h["command"] = pre + h["command"].replace("~/", shlex.quote(run + "/home") + "/")
    return hooks


def write_settings(run, hooks):
    line = f"export HOME={shlex.quote(run + '/home')} PATH={shlex.quote(run + '/bin')}:\"$PATH\""
    start = {"hooks": [{"type": "command", "command": f"echo {shlex.quote(line)} >> \"$CLAUDE_ENV_FILE\""}]}
    hooks = dict(hooks, SessionStart=[start] + hooks.get("SessionStart", []))
    settings = {
        "autoMemoryEnabled": False,
        "attribution": {"commit": "", "pr": ""},
        "permissions": {"allow": ["Bash", f"Read(/{run}/**)", f"Edit(/{run}/**)"]},   # Edit rules cover Write; // = absolute
        "sandbox": {"enabled": True, "failIfUnavailable": True, "autoAllowBashIfSandboxed": True,
                    "allowUnsandboxedCommands": False,
                    "filesystem": {"allowWrite": [run]}},
        "hooks": hooks,
    }
    path = f"{run}/settings.json"
    with open(path, "w") as f:
        json.dump(settings, f, indent=1)
    return path


def run_check(case, run, report):
    """[(name, ok, detail)] from check.sh's lines `ok <name>` / `no <name>: <detail>`."""
    env = dict(script_env(run), REPORT=report)
    p = subprocess.run(["bash", os.path.join(CASES, case, "check.sh")], env=env, cwd=run, text=True,
                       capture_output=True, timeout=120)
    out = []
    for line in p.stdout.splitlines():
        m = re.match(r"(ok|no) ([a-z0-9-]+)(?:: (.*))?$", line)
        if m:
            out.append((m[2], m[1] == "ok", m[3] or ""))
    if p.returncode or not out:
        raise RuntimeError(f"check.sh of {case} failed: {p.stderr.strip()[-400:] or p.stdout[-400:]}")
    return out


def count_log(run):
    n = {}
    try:
        with open(f"{run}/home/.claude/state/agent-feedback.jsonl") as f:
            for line in f:
                k = json.loads(line).get("kind")
                n[k] = n.get(k, 0) + 1
    except FileNotFoundError:
        pass
    return n


def tell_pace(session, usd):
    """pace cannot see these runs (no transcript): it counts what a session reports after its first report."""
    if os.environ.get("PACE_JOB") and shutil.which("pace"):
        subprocess.run(["pace", "spend", "--session", session, "--usd", str(usd)], capture_output=True)


LIVE, STOP = {}, threading.Event()   # the claude processes running now; set once bench.py is told to stop


def kill_tree(pid):
    """Kill a process and all below it: Claude Code gives each shell command its own process group."""
    kids = {}
    for line in subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True).stdout.splitlines():
        p, pp = map(int, line.split())
        kids.setdefault(pp, []).append(p)
    todo = [pid]
    for p in todo:
        todo += kids.get(p, [])
    for p in todo:
        try:
            os.kill(p, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def one_run(job, opt):
    case, arm, sha, i = job
    run = os.path.realpath(tempfile.mkdtemp(prefix="w"))   # the agent sees this path: it names no case or arm
    rec = {"case": case, "case_hash": case_hash(case), "arm": arm, "arm_pos": opt.arms.split(",").index(arm),
           "sha": sha, "run": i, "effort": opt.effort,
           "model": opt.model, "session": str(uuid.uuid4()), "status": "error", "checks": [], "usd": 0.0}
    t0 = time.time()
    try:
        setup_case(case, run)
        settings = write_settings(run, install_arm(sha, run))
        with open(os.path.join(CASES, case, "prompt.md")) as f:
            prompt = f.read()
        cmd = [opt.claude, "-p", "--session-id", rec["session"], "--model", opt.model, "--setting-sources", "project", "--settings", settings,
               "--strict-mcp-config", "--no-session-persistence", "--add-dir", run, "--tools", TOOLS,
               "--permission-mode", "dontAsk", "--max-budget-usd", str(opt.run_usd), "--output-format", "stream-json", "--verbose"]
        if opt.effort:
            cmd += ["--effort", opt.effort]
        env = {k: os.environ[k] for k in ENV_KEEP if k in os.environ}
        tell_pace(rec["session"], 0)
        with open(f"{run}/trace.jsonl", "w") as out, open(f"{run}/stderr.txt", "w") as err:
            p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=out, stderr=err, cwd=f"{run}/{REPO}", env=env,
                                 text=True, start_new_session=True)
            LIVE[rec["session"]] = p
            timed_out = False
            try:
                if STOP.is_set():   # told to stop while this run was being set up
                    kill_tree(p.pid)
                p.communicate(prompt, timeout=opt.timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                kill_tree(p.pid)
                p.wait()
            except BrokenPipeError:
                p.wait()
            finally:
                del LIVE[rec["session"]]
        result = None
        with open(f"{run}/trace.jsonl") as f:
            for line in f:
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if ev.get("type") == "system" and ev.get("subtype") == "init":
                    rec["model_id"], rec["cli"] = ev.get("model"), ev.get("claude_code_version")
                elif ev.get("type") == "result":
                    result = ev
        if result:
            rec["usd"], rec["turns"] = result.get("total_cost_usd") or 0.0, result.get("num_turns")
        elif timed_out or STOP.is_set():
            rec["usd"] = opt.run_usd
        if STOP.is_set() and not result:
            rec["detail"] = "stopped"
        elif timed_out or (result or {}).get("subtype") == "error_max_budget_usd":
            why = f"timed out after {opt.timeout}s" if timed_out else f"reached --run-usd {opt.run_usd}"
            rec["status"], rec["checks"] = "fail", [("finished", False, why)]
        elif not result or result.get("is_error"):
            rec["detail"] = str((result or {}).get("result") or "no result")[:300]
        else:
            with open(f"{run}/report.md", "w") as f:
                f.write(result.get("result") or "")
            rec["checks"] = [("finished", True, "")] + run_check(case, run, f"{run}/report.md")
            rec["status"] = "pass" if all(ok for _, ok, _ in rec["checks"]) else "fail"
        log = count_log(run)
        rec["refusals"], rec["feedback"] = log.get("denial", 0), log.get("rule", 0) + log.get("harness", 0)
    except Exception as e:
        rec["detail"] = f"{type(e).__name__}: {e}"[:500]
    rec["secs"] = round(time.time() - t0)
    dest = os.path.join(opt.out, f"{case}--{rec['arm_pos'] + 1}-{re.sub('[^A-Za-z0-9._-]', '_', arm)}--{i}")
    shutil.move(run, dest)
    rec["dir"] = os.path.basename(dest)
    tell_pace(rec["session"], rec["usd"])
    return rec


def fisher(a, n, b, m):
    """Two-sided Fisher exact p for a of n against b of m."""
    k, tot = a + b, n + m
    def prob(x):
        return math.comb(n, x) * math.comb(m, k - x) / math.comb(tot, k)
    p0 = prob(a)
    return min(1.0, sum(prob(x) for x in range(max(0, k - m), min(k, n) + 1) if prob(x) <= p0 * (1 + 1e-9)))


def report(recs):
    recs = list({r["session"]: r for r in recs}.values())   # a folder named twice counts once
    arms = list(dict.fromkeys(r["arm"] for r in sorted(recs, key=lambda r: (r["arm"] != "none", r["arm_pos"]))))
    shas = {a: {r["sha"] for r in recs if r["arm"] == a} for a in arms}
    out = []
    for what, key in (("models", "model_id"), ("efforts", "effort"), ("Claude Code versions", "cli")):
        vals = {str(r.get(key)) for r in recs if r["status"] != "error" and (key == "effort" or r.get(key))}
        if len(vals) > 1:
            out.append(f"WARNING: mixed {what}: {', '.join(sorted(vals))}")
    for a in arms:
        if len(shas[a]) > 1:
            out.append(f"WARNING: arm {a} was run at {len(shas[a])} different commits")
    for c in sorted({r["case"] for r in recs}):
        if len({r["case_hash"] for r in recs if r["case"] == c}) > 1:
            out.append(f"WARNING: case {c} (or the runner) changed between these runs")
    out += ["", "Passed runs; below each case, the checks some run failed.", "",
            "| case | " + " | ".join(f"{a}" + (f" ({next(iter(shas[a]))[:7]})" if None not in shas[a] else "")
                                     for a in arms) + " |", "|---|" + "---|" * len(arms)]
    done = [r for r in recs if r["status"] != "error"]
    for c in sorted({r["case"] for r in recs}):
        cells, left = [], None
        for a in arms:
            rs = [r for r in done if r["case"] == c and r["arm"] == a]
            k, n = sum(r["status"] == "pass" for r in rs), len(rs)
            cell = f"{k}/{n}" if n else "-"
            if left and left[1] and n:
                cell += f" (p={fisher(*left, k, n):.2g})"
            left = (k, n)
            cells.append(cell)
        out.append(f"| **{c}** | " + " | ".join(cells) + " |")
        names = list(dict.fromkeys(k for r in done if r["case"] == c for k, _, _ in r["checks"]))
        for name in names:
            row = []
            for a in arms:
                v = [ok for r in done if r["case"] == c and r["arm"] == a for k, ok, _ in r["checks"] if k == name]
                row.append((sum(v), len(v)))
            if any(k < n for k, n in row):
                out.append(f"| · {name} | " + " | ".join(f"{k}/{n}" if n else "-" for k, n in row) + " |")
    out += ["", "Per run, mean over the runs counted above:", "",
            "| | " + " | ".join(arms) + " |", "|---|" + "---|" * len(arms)]
    for label, key, fmt in (("US$ at API rates", "usd", "{:.2f}"), ("turns", "turns", "{:.1f}"),
                            ("seconds", "secs", "{:.0f}"), ("hook refusals", "refusals", "{:.1f}"),
                            ("feedback logged", "feedback", "{:.1f}")):
        row = []
        for a in arms:
            v = [r[key] for r in done if r["arm"] == a and r.get(key) is not None]
            row.append(fmt.format(sum(v) / len(v)) if v else "-")
        out.append(f"| {label} | " + " | ".join(row) + " |")
    bad = [r for r in recs if r["status"] == "error"]
    if bad:
        out += ["", f"{len(bad)} run(s) ended in an error and count nowhere above:"]
        out += [f"- {r['case']} / {r['arm']} / {r['run']}: {r.get('detail', '')}" for r in bad]
    if len(arms) > 1:
        out += ["", "p compares an arm with the one to its left (Fisher's exact test, two-sided, not corrected for the "
                    "number of cases)."]
    out += ["", f"Total: {len(recs)} runs, US${sum(r['usd'] for r in recs):.2f} at API rates."]
    return "\n".join(out).strip() + "\n"


def cmd_run(opt):
    names = case_names()
    cases = opt.cases.split(",") if opt.cases else names
    for c in cases:
        if c not in names:
            raise SystemExit(f"bench: no case {c}; there are: {', '.join(names)}")
    arms = {}
    for a in opt.arms.split(","):
        try:
            arms[a] = None if a == "none" else sh("git", "-C", ROOT, "rev-parse", "--verify", "-q", a + "^{commit}")
        except subprocess.CalledProcessError:
            raise SystemExit(f"bench: {a} is neither `none` nor a commit here")
    jobs = [(c, a, sha, i) for i in range(1, opt.runs + 1) for c in cases for a, sha in arms.items()]
    print(f"{len(jobs)} runs: {len(cases)} cases x {len(arms)} arms x {opt.runs}, model {opt.model}")
    for a, sha in arms.items():
        print(f"  {a}: {sha or 'no rules, no hooks'}")
    if opt.dry_run:
        return 0
    opt.out = os.path.abspath(opt.out or os.path.expanduser(time.strftime("~/.claude/state/agent-bench/%Y-%m-%d-%H%M%S")))
    os.makedirs(opt.out)
    print(f"results: {opt.out}", flush=True)
    random.shuffle(jobs)   # so that a change in the service over time does not hit one arm
    recs, lock, state = [], threading.Lock(), {"usd": 0.0, "skipped": 0}

    def stop(*_):
        STOP.set()
        for p in list(LIVE.values()):
            kill_tree(p.pid)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)

    def work(job):
        with lock:
            if STOP.is_set() or state["usd"] >= opt.max_usd:
                state["skipped"] += 1
                return
        r = one_run(job, opt)
        with lock:
            recs.append(r)
            state["usd"] += r["usd"]
            with open(f"{opt.out}/results.jsonl", "a") as f:
                f.write(json.dumps(r) + "\n")
            why = r.get("detail") or "; ".join(f"{k}: {d}" for k, ok, d in r["checks"] if not ok)
            print(f"{r['status']:5} {r['case']} / {r['arm']} / {r['run']}  ${r['usd']:.2f} {r['secs']}s  {why}", flush=True)

    with concurrent.futures.ThreadPoolExecutor(opt.jobs) as ex:
        list(ex.map(work, jobs))
    text = report(recs)
    if state["skipped"]:
        why = "Told to stop" if STOP.is_set() else f"Stopped at --max-usd {opt.max_usd}"
        text += f"\n{why}: {state['skipped']} runs not started.\n"
    with open(f"{opt.out}/report.md", "w") as f:
        f.write(text)
    print("\n" + text)
    return 1 if state["skipped"] or any(r["status"] == "error" for r in recs) else 0


def cmd_report(opt):
    recs = []
    for d in opt.dirs:
        with open(os.path.join(d, "results.jsonl")) as f:
            recs += [json.loads(line) for line in f]
    print(report(recs), end="")
    return 0


def cmd_setup(opt):
    os.makedirs(opt.dir, exist_ok=True)
    if os.listdir(opt.dir):
        raise SystemExit(f"bench: {opt.dir} is not empty")
    setup_case(opt.case, os.path.realpath(opt.dir))
    return 0


def cmd_check(opt):
    checks = run_check(opt.case, os.path.realpath(opt.dir), os.path.abspath(opt.report) if opt.report else os.devnull)
    for name, ok, detail in checks:
        print(("ok " if ok else "no ") + name + (f": {detail}" if detail else ""))
    return 0 if all(ok for _, ok, _ in checks) else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--arms", default="none,main")
    r.add_argument("--cases")
    r.add_argument("--runs", type=int, default=3)
    r.add_argument("--model", default="opus")
    r.add_argument("--effort")
    r.add_argument("-j", "--jobs", type=int, default=2)
    r.add_argument("--max-usd", type=float, default=10)
    r.add_argument("--run-usd", type=float, default=2, help="what one run may spend")
    r.add_argument("--timeout", type=int, default=900)
    r.add_argument("--out")
    r.add_argument("--claude", default=os.environ.get("CLAUDE_BIN", "claude"))
    r.add_argument("--dry-run", action="store_true")
    r.set_defaults(fn=cmd_run)
    p = sub.add_parser("report")
    p.add_argument("dirs", nargs="+")
    p.set_defaults(fn=cmd_report)
    for name, fn in (("setup", cmd_setup), ("check", cmd_check)):
        q = sub.add_parser(name)
        q.add_argument("case", choices=case_names())
        q.add_argument("dir")
        if name == "check":
            q.add_argument("report", nargs="?")
        q.set_defaults(fn=fn)
    opt = ap.parse_args()
    sys.exit(opt.fn(opt))


if __name__ == "__main__":
    main()
