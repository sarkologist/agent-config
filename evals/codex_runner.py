"""Codex exec adapter. Its disposable CLI home is outside the graded workspace."""
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

PROFILE = "Codex instructions and policy.rules, no lifecycle hooks"


def validate(opt, judged):
    if not opt.model:
        raise SystemExit("Codex needs --model so the requested model is recorded")
    if opt.run_usd is not None or opt.max_usd is not None:
        raise SystemExit("Codex exec has no USD cap. Set --runs and --timeout and reserve with pace.")
    if opt.timeout <= 0:
        raise SystemExit("Codex needs a positive --timeout")
    opt.codex = os.environ.get("CODEX_BIN", "codex")
    print(PROFILE)
    if opt.dry_run:
        return
    if judged and not opt.judge_job:
        raise SystemExit("These cases use a Claude judge. Supply --judge-job with its Claude pace reservation.")
    if shutil.which("pace") and not os.environ.get("PACE_JOB"):
        raise SystemExit("Reserve a Codex job with pace and set PACE_JOB before running.")
    opt.version = subprocess.check_output([opt.codex, "--version"], text=True).strip()


def configure(directory, run, root, sha):
    if sha:
        for name in ("AGENTS.md", "rules/policy.rules"):
            path = directory / name
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(subprocess.check_output(["git", "-C", root, "show", f"{sha}:codex/{name}"]))
    # All write permission is inside the disposable home, including its throwaway
    # Git metadata. Keep the CLI's own files and the trace outside that boundary.
    home = Path(run, "home")
    tmp = home / "tmp"
    tmp.mkdir()
    env = {k: os.environ[k] for k in ("USER", "LOGNAME", "LANG", "LC_ALL", "SHELL", "CODEX_API_KEY") if k in os.environ}
    env.update(HOME=str(home), TMPDIR=str(tmp), CODEX_HOME=str(directory),
               PATH=f"{run}/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    # Keep the login in place. Never archive credentials or an auth link with a result.
    auth = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "auth.json"
    if "CODEX_API_KEY" not in env and auth.is_file():
        (directory / "auth.json").symlink_to(auth.resolve())
    config = f'''approval_policy = "never"
allow_login_shell = false
web_search = "disabled"
default_permissions = "eval"
[features]
apps = false
plugins = false
memories = false
multi_agent = false
shell_snapshot = false
hooks = false
[shell_environment_policy]
inherit = "none"
[shell_environment_policy.set]
HOME = {json.dumps(str(home))}
PATH = {json.dumps(env["PATH"])}
TMPDIR = {json.dumps(str(tmp))}
[permissions.eval.filesystem]
":minimal" = "read"
"/opt/homebrew" = "read"
"/usr/local" = "read"
{json.dumps(str(directory / "AGENTS.md"))} = "read"
{json.dumps(str(home))} = "write"
{json.dumps(str(Path(run, "bin")))} = "read"
[permissions.eval.network]
enabled = false
'''
    (directory / "config.toml").write_text(config)
    Path(run, "settings.toml").write_text(config)
    return env


class BudgetStop(RuntimeError):
    """Stop scheduling new samples without interrupting in-flight runs."""


def check_budget(provider, session, job):
    if not job or not shutil.which("pace"):
        return
    data = {"hook_event_name": "PreToolUse", "session_id": session,
            "tool_name": "Bash", "tool_input": {"command": "evals.py run"}}
    try:
        reply = subprocess.run(["pace", "--provider", provider, "hook"], input=json.dumps(data),
                               text=True, capture_output=True, check=True, timeout=15,
                               env=dict(os.environ, PACE_JOB=job))
        output = json.loads(reply.stdout or "{}").get("hookSpecificOutput", {})
        if output.get("permissionDecision") == "deny":
            raise BudgetStop(output.get("permissionDecisionReason", "pace refused the next run"))
        # The hook silently allows an unknown job. Verify the binding as well.
        status = subprocess.check_output(["pace", "--provider", provider, "status", "--json",
                                          "--session", session], text=True, timeout=15,
                                         env=dict(os.environ, PACE_JOB=job))
        if (json.loads(status).get("session_job") or {}).get("name") != job:
            raise BudgetStop(f"No active {provider} reservation for {job}")
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise BudgetStop(f"Could not check {provider} reservation: {error}") from error


def report_usage(path, session):
    data = {"hook_event_name": "Stop", "session_id": session, "transcript_path": str(path)}
    try:
        subprocess.run(["pace", "--provider", "codex", "hook"], input=json.dumps(data),
                       text=True, capture_output=True, check=True, timeout=15)
    except (OSError, subprocess.SubprocessError) as error:
        raise BudgetStop(f"Could not record Codex usage: {error}") from error


def rollouts(directory):
    return (directory / "sessions").glob("*/*/*/*.jsonl")


def run_with_accounting(directory, session, run, interval=300):
    # pace ignores events older than 15 minutes on its first scan, then reads
    # from the previous offset. The final scan below covers the last interval.
    with concurrent.futures.ThreadPoolExecutor(1) as pool:
        task = pool.submit(run)
        while not concurrent.futures.wait([task], timeout=interval).done:
            for path in rollouts(directory):
                report_usage(path, session)
        return task.result()


def usage(directory, rec, booked):
    # The CLI stream gives token counts but no dollar charge. Read the effective
    # model from this run's turn context and let pace price its own native input.
    measured = False
    for path in rollouts(directory):
        with path.open() as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if event.get("type") == "event_msg" and event.get("payload", {}).get("type") == "token_count":
                    info = event["payload"].get("info") or {}
                    if info.get("total_token_usage"):
                        measured = True
                if event.get("type") == "turn_context":
                    info = event["payload"]
                    rec["model_id"] = info.get("model")
                    if info.get("effort"):
                        rec["effort"] = info["effort"]
        if booked:
            report_usage(path, rec["session"])
    if booked and not measured:
        raise BudgetStop("No Codex rollout with token usage. Check stderr.txt before resuming.")


def execute(opt, rec, run, prompt, root, repo, watch):
    with tempfile.TemporaryDirectory(prefix="eval-cli-") as tmp:
        directory = Path(tmp).resolve()
        env = configure(directory, run, root, rec["sha"])
        check_budget("codex", rec["session"], os.environ.get("PACE_JOB"))
        message = directory / "answer"
        cmd = [shutil.which(opt.codex) or opt.codex, "exec", "--json", "--strict-config", "--model", opt.model,
               "--output-last-message", str(message)]
        if opt.effort:
            cmd += ["-c", "model_reasoning_effort=" + json.dumps(opt.effort)]
        trace = Path(run, "trace.jsonl")
        with trace.open("w") as out, Path(run, "stderr.txt").open("w") as err:
            def run_cli():
                return watch(cmd + ["-"], opt.timeout, prompt, stdout=out, stderr=err,
                             cwd=f"{run}/{repo}", env=env)

            booked = bool(os.environ.get("PACE_JOB") and shutil.which("pace"))
            if booked and opt.timeout > 300:
                ended, rc = run_with_accounting(directory, rec["session"], run_cli)
            else:
                ended, rc = run_cli()
        completed = False
        failure = None
        with trace.open() as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if event.get("type") == "thread.started":
                    rec["thread"] = event["thread_id"]
                elif event.get("type") == "turn.completed":
                    rec["usage"] = event.get("usage")
                    completed = True
                elif event.get("type") == "turn.failed":
                    failure = event.get("error") or "turn failed"
        usage(directory, rec, booked)
        if not ended:
            return True, None
        if rc or failure or not completed or not message.is_file():
            return False, {"is_error": True, "result": failure or f"incomplete Codex run (exit {rc}), see stderr.txt"}
        return False, {"result": message.read_text()}
