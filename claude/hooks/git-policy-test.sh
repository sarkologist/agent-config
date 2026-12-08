#!/usr/bin/env bash
# git-policy-test.sh [WORKDIR]: self-contained tests for git-policy.sh.
# Builds throwaway repos under WORKDIR (default ${TMPDIR:-/tmp}/git-policy-test.$$) and
# feeds hand-built hook JSON to the script. Exits 1 if any case fails.
# The hook runs under GIT_POLICY_TEST_SHELL (default /bin/bash, i.e. bash 3.2 on macOS).

HOOK=$(cd "$(dirname "$0")" && pwd)/git-policy.sh
SH=${GIT_POLICY_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=${1:-${TD%/}/git-policy-test.$$}
T=${T%/}
[ -e "$T" ] && { echo "refusing to reuse existing $T" >&2; exit 2; }

unset CLAUDE_CODE_REMOTE CLAUDE_CODE_CLOUD_SESSION_ID GIT_POLICY_CLOUD
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

set -e
mkdir -p "$T"
q() { "$@" >/dev/null 2>&1; }
q git init --bare -b main "$T/origin.git"
q git clone "$T/origin.git" "$T/repo"
q git -C "$T/repo" symbolic-ref HEAD refs/heads/main
echo a > "$T/repo/a.txt"
q git -C "$T/repo" add a.txt
q git -C "$T/repo" commit -m init
q git -C "$T/repo" push -u origin main
q git -C "$T/repo" remote set-head origin main
q git -C "$T/repo" worktree add -b feat "$T/repo-wt"
q git -C "$T/repo" worktree add -f "$T/repo space" main
q git -C "$T/repo" remote add upstream https://github.com/Pub-Owner/pub-repo.git
q git init -b master "$T/other"
q git -C "$T/other" commit --allow-empty -m init
q git -C "$T/other" remote add origin git@github.com:alice/other.git
q git init -b main "$T/clone2"
q git -C "$T/clone2" remote add origin git@github.com:pub-owner/Pub-Repo
q git init -b main "$T/free"
echo a > "$T/free/f.txt"
q git -C "$T/free" add f.txt
q git -C "$T/free" commit -m init
q git -C "$T/free" commit --allow-empty -m second
q git -C "$T/free" branch topic
q git -C "$T/free" tag v1
q git init -b main "$T/vault"
mkdir -p "$T/vault/raw/my survey paper" "$T/vault/wiki"
echo x > "$T/vault/raw/a.md"
set +e

[ "$(git -C "$T/repo" symbolic-ref refs/remotes/origin/HEAD)" = refs/remotes/origin/main ] || { echo "setup: origin/HEAD not set" >&2; exit 2; }

export GIT_POLICY_REPOS=$T/git-policy.repos GIT_POLICY_IMMUTABLE=$T/git-policy.immutable
export AGENT_FEEDBACK_LOG=$T/feedback.jsonl   # denials are logged here, never to the real log
# fake gh: `gh pr list --head B ...` prints "SHA BASE" for each "B SHA BASE" line of $T/merged-prs
export GIT_POLICY_GH=$T/fake-gh
: > "$T/merged-prs"
cat > "$T/fake-gh" <<EOF
#!/bin/sh
[ "\$1 \$2" = "pr list" ] || exit 1
case " \$* " in *" --state merged "*" --json headRefOid,baseRefName "*) ;; *) exit 1 ;; esac
while [ \$# -gt 0 ]; do [ "\$1" = --head ] && h=\$2; shift; done
[ -n "\$h" ] || exit 1
[ -f "$T/gh-hang" ] && sleep 5
awk -v h="\$h" '\$1 == h { print \$2 " " \$3 }' "$T/merged-prs"
EOF
chmod +x "$T/fake-gh"
printf '# test allowlist\n%s\n\n%s\n' "$T/repo" "$T/other" > "$GIT_POLICY_REPOS"
printf '# test immutable\n%s\t%s\n%s\t%s\n' "$T/vault" 'raw/**' "$T/vault" '!raw/my survey paper/**' > "$GIT_POLICY_IMMUTABLE"

PASS=0 FAIL=0
# run_case <deny|allow> <rule or ""> <tool_name> <cwd> <tool_input json>
run_case() {
  local expect=$1 rule=$2 tool=$3 cwd=$4 ti=$5 json out rc ok=0 desc
  desc="$expect${rule:+ $rule} $tool @${cwd#$T/}: $(printf '%s' "$ti" | jq -r '.command // .file_path // .patch // tostring' 2>/dev/null | tr '\n' ' ' | sed "s|$T/||g")"
  json=$(jq -nc --arg t "$tool" --arg c "$cwd" --argjson ti "$ti" '{session_id:"test",hook_event_name:"PreToolUse",tool_name:$t,cwd:$c,tool_input:$ti}')
  out=$(printf '%s' "$json" | "$SH" "$HOOK"); rc=$?
  if [ $rc -eq 0 ]; then
    if [ "$expect" = allow ]; then
      [ -z "$out" ] && ok=1
    else
      case $out in *'permissionDecision":"deny"'*"rule $rule "*) ok=1 ;; esac
    fi
  fi
  if [ $ok = 1 ]; then PASS=$((PASS+1)); echo "PASS $desc"
  else FAIL=$((FAIL+1)); echo "FAIL $desc"; echo "     rc=$rc out=$out"; fi
}
raw_case() {  # raw_case <desc> <stdin>: must allow silently
  local out rc
  out=$(printf '%s' "$2" | "$SH" "$HOOK"); rc=$?
  if [ $rc -eq 0 ] && [ -z "$out" ]; then PASS=$((PASS+1)); echo "PASS allow $1"
  else FAIL=$((FAIL+1)); echo "FAIL allow $1"; echo "     rc=$rc out=$out"; fi
}
sh_() { jq -nc --arg c "$1" '{command:$c}'; }
fp() { jq -nc --arg p "$1" '{file_path:$p}'; }
pt() { jq -nc --arg p "$1" '{command:$p}'; }

R=$T/repo WT=$T/repo-wt SP="$T/repo space" O=$T/other F=$T/free V=$T/vault

echo "== rule 1 default-branch"
run_case deny 1 Bash "$R" "$(sh_ 'git commit -m x')"
run_case allow "" Bash "$WT" "$(sh_ 'git commit -m x')"
run_case deny 1 Bash / "$(sh_ "git -C $R commit -m x")"
run_case deny 1 Bash / "$(sh_ "cd $R && git commit -m x")"
run_case deny 1 Bash / "$(sh_ "cd \"$SP\" && git commit -m x")"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin feat:main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin HEAD:refs/heads/main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push -u origin +main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push --all origin')"
run_case deny 1 Bash "$O" "$(sh_ 'git commit -m x')"
run_case deny 1 Bash "$O" "$(sh_ 'git push origin master')"
run_case deny 1 Bash "$R" "$(jq -nc '{command:["bash","-lc","git commit -m x"]}')"
run_case deny 1 Bash "$R" "$(sh_ 'git commit -m "$(cat <<'"'"'EOF'"'"'
Fix "quoted" thing; see (notes)
EOF
)"')"
git -C "$O" switch -q -c topic
run_case allow "" Bash "$O" "$(sh_ 'git commit -m x')"
run_case allow "" Bash "$F" "$(sh_ 'git commit -m x')"
run_case allow "" Bash "$R" "$(sh_ 'git status')"
run_case allow "" Bash "$R" "$(sh_ 'echo git commit -m x # just text')"
run_case allow "" Bash "$R" "$(sh_ 'git log --grep "git commit"')"

echo "== rule 2 push-consent"
run_case deny 2 Bash "$WT" "$(sh_ 'git push origin feat')"
run_case deny 2 Bash "$WT" "$(sh_ 'git push')"
touch "$R/.allow-push"
run_case deny 2 Bash "$WT" "$(sh_ 'git push origin feat')"
rm -f "$R/.allow-push"
printf '# test allowlist\n%s\tpush\n\n%s\n' "$T/repo" "$T/other" > "$GIT_POLICY_REPOS"
run_case allow "" Bash "$WT" "$(sh_ 'git push origin feat')"
run_case allow "" Bash "$R" "$(sh_ 'git push -u origin feat')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin feat:main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push --all origin')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin feat:heads/main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin heads/main')"
run_case deny 1 Bash "$WT" "$(sh_ 'git push origin :')"
run_case allow "" Bash "$WT" "$(sh_ 'git push origin feat:heads/feat')"
run_case deny 2 Bash "$O" "$(sh_ 'git push origin topic')"
printf '%s\tpushy\n' "$T/repo" > "$GIT_POLICY_REPOS"
run_case deny 2 Bash "$WT" "$(sh_ 'git push origin feat')"
printf '# test allowlist\n%s\n\n%s\n' "$T/repo" "$T/other" > "$GIT_POLICY_REPOS"
GIT_POLICY_CLOUD=1 run_case allow "" Bash "$WT" "$(sh_ 'git push origin feat')"
CLAUDE_CODE_REMOTE=true run_case allow "" Bash "$WT" "$(sh_ 'git push origin feat')"
GIT_POLICY_CLOUD=1 run_case deny 1 Bash "$WT" "$(sh_ 'git push origin feat:main')"
run_case allow "" Bash "$F" "$(sh_ 'git push origin main')"
run_case allow "" Bash "$F" "$(sh_ 'git push -u origin topic')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr create --fill && gh pr merge --squash')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 --squash')"
run_case allow "" Bash "$WT" "$(sh_ 'gh pr merge 12 -R someone/else')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 --auto --squash')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 -R pub-owner/pub-repo')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 --repo=github.com/PUB-OWNER/pub-repo --auto')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge -Ralice/other 12')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 --repo https://github.com/alice/other.git')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge https://github.com/pub-owner/pub-repo/pull/12 --squash')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'env GH_REPO=alice/other gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'export GH_REPO=alice/other; gh pr merge 12')"
GH_REPO=alice/other run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12')"
run_case deny 1 Bash "$T/clone2" "$(sh_ 'gh pr merge 12')"
run_case allow "" Bash "$T/clone2" "$(sh_ 'gh pr merge 12 -R someone/else')"
run_case allow "" Bash "$WT" "$(sh_ 'GH_REPO=someone/else gh pr merge 12')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge https://github.com/someone/else/pull/12')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 -R pub-owner/pub-repo-fork')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr view 12 -R pub-owner/pub-repo')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT repos/pub-owner/pub-repo/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api --method=put /repos/Alice/Other/pulls/12/merge -f merge_method=squash')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api https://api.github.com/repos/alice/other/pulls/12/merge -XPUT')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api repos/alice/other/merges -f base=master -f head=topic')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case deny 1 Bash "$T/clone2" "$(sh_ 'gh api --method PUT repos/:owner/:repo/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'gh api repos/alice/other/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PUT repos/someone/else/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PATCH repos/alice/other/pulls/12')"
run_case deny 1 Bash "$F" "$(sh_ "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"PR_x\"}) { clientMutationId } }'")"
run_case deny 1 Bash "$F" "$(sh_ 'gh api graphql -F query="mutation{enablePullRequestAutoMerge(input:{pullRequestId:\"PR_x\"}){clientMutationId}}"')"
printf 'mutation { mergeBranch(input: {repositoryId: "R_x", base: "main", head: "f"}) { clientMutationId } }\n' > "$T/merge.graphql"
run_case deny 1 Bash "$T" "$(sh_ 'gh api graphql -F query=@merge.graphql')"
run_case allow "" Bash "$F" "$(sh_ "gh api graphql -f query='{ viewer { login } }'")"
GIT_POLICY_REPOS=/nonexistent run_case allow "" Bash "$F" "$(sh_ "gh api graphql -f query='mutation { mergePullRequest(input: {}) { clientMutationId } }'")"
# review of #21: more spellings
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 -R=alice/other')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 -sR alice/other')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 -dRalice/other')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 -bR -R someone/else')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 --body https://github.com/alice/other/pull/3 -R someone/else')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 -t https://github.com/pub-owner/pub-repo/pull/9')"
run_case allow "" Bash "$WT" "$(sh_ 'gh pr merge 12 --disable-auto')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other; export GH_REPO; gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'declare -x GH_REPO=alice/other; gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'R=alice/other; gh pr merge 12 -R "$R"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12 -R "$(cat repo.txt)"')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=$X gh pr merge 12')"
# merge paths behind keywords, nested shells and heredocs (#24)
run_case deny 1 Bash "$F" "$(sh_ 'if true; then gh pr merge 12 -R alice/other; fi')"
run_case deny 1 Bash "$F" "$(sh_ 'bash <<EOF
gh pr merge 12 -R alice/other
EOF')"
run_case deny 1 Bash "$F" "$(sh_ 'if GH_REPO=alice/other gh pr merge 12; then :; fi')"
run_case deny 1 Bash "$F" "$(sh_ "GH_REPO=alice/other bash -c 'gh pr merge 12'")"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other bash <<EOF
gh pr merge 12
EOF')"
run_case allow "" Bash "$F" "$(sh_ "GH_REPO=alice/other bash -c 'true'; gh pr merge 12")"
run_case allow "" Bash "$WT" "$(sh_ "GH_REPO=someone/else bash -c 'gh pr merge 12'")"
# and with directories and heredocs tracked through blocks and fds (#30)
run_case deny 1 Bash "$WT" "$(sh_ "if false; then cd $F; fi; gh pr merge 12")"
run_case deny 1 Bash "$F" "$(sh_ "if false; then cd $WT; fi; gh api -X PUT repos/{owner}/{repo}/pulls/12/merge")"
run_case allow "" Bash "$WT" "$(sh_ "if false; then cd $F; fi; gh pr merge 12 -R someone/else")"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other bash /dev/fd/3 3<<EOF
gh pr merge 12
EOF')"
run_case deny 1 Bash "$WT" "$(sh_ '{ bash; bash /dev/fd/3; } <<A 3<<B
GH_REPO=someone/else gh pr view 1
A
gh pr merge 12
B')"
# a GH_REPO set in the script may not reach gh, so it never hides the repository gh would use without it
run_case deny 1 Bash "$WT" "$(sh_ 'if false; then export GH_REPO=someone/else; fi; gh pr merge 12')"
run_case deny 1 Bash "$WT" "$(sh_ "bash -c 'export GH_REPO=someone/else'; gh pr merge 12")"
run_case deny 1 Bash "$WT" "$(sh_ 'GH_REPO=someone/else; gh pr merge 12')"
run_case deny 1 Bash "$WT" "$(sh_ '(export GH_REPO=someone/else); gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'export GH_REPO=alice/other; gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'export GH_REPO=someone/else; gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
GH_REPO=alice/other run_case deny 1 Bash "$F" "$(sh_ 'false && export GH_REPO=someone/else; gh pr merge 12')"
GH_REPO=someone/else run_case allow "" Bash "$WT" "$(sh_ 'gh pr merge 12')"
# third review of #21: variables in an endpoint or URL, judged by the literal parts
run_case deny 1 Bash "$WT" "$(sh_ 'gh api -X PUT "repos/$(gh repo view --json nameWithOwner -q .nameWithOwner)/pulls/12/merge" -f merge_method=squash')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh api --method PUT "/repos/${REPO}/pulls/${PR}/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'R=alice/other; gh api -X PUT "repos/$R/pulls/12/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "repos/${R%/*}/${R#*/}/pulls/12/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "repos/${R:-${S}}/merges?x=1"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "$PR_URL/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "repos/alice/other/$P/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "$GITHUB_API_URL/repos/alice/other/pulls/$N/merge"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "$BASE/$EP"')"
run_case deny 1 Bash "$F" "$(sh_ 'for n in 3 4; do gh pr merge "https://github.com/alice/other/pull/$n" --squash; done')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge "https://github.com/alice/other/pull/$(gh pr view x --json number -q .number)"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge "https://github.com/$R/pull/12"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge "$GITHUB_SERVER_URL/alice/other/pull/12"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge "$REPO_URL/pull/12"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge "https://$REPO_URL/pull/12"')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh api -X PUT "repos/{owner}/$REPO/pulls/12/merge"')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh api -X PUT "repos/$O/{repo}/pulls/12/merge"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PUT "$GITHUB_API_URL/repos/someone/else/pulls/$N/merge"')"
run_case allow "" Bash "$WT" "$(sh_ 'gh pr merge "https://github.com/someone/else/pull/$n"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api "repos/$REPO/issues" -f title=x')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PATCH "repos/$OWNER/$REPO" -f description=x')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PATCH "repos/$REPO/pulls/$N" -f state=closed')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PATCH "notifications/threads/$ID"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X DELETE "gists/$ID"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X PUT "user/starred/$R"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api "orgs/$ORG/repos" -f name=x')"
# every GH_REPO the script sets is checked, and the current directory too where the script clears it
run_case deny 1 Bash "$F" "$(sh_ 'export GH_REPO=alice/other
if [ -n "$TEST" ]; then export GH_REPO=someone/else; fi
gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'export GH_REPO=alice/other; (export GH_REPO=someone/else; gh pr view 3); gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other; GH_REPO=someone/else; gh pr merge 12')"
run_case deny 1 Bash "$F" "$(sh_ 'if a; then typeset -x GH_REPO=alice/other; else readonly GH_REPO=someone/else; fi; gh api -X PUT repos/{owner}/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=$X gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=$X gh api -X PUT repos/{owner}/other/pulls/12/merge')"
run_case deny 1 Bash "$WT" "$(sh_ 'GH_REPO=someone/else env -u GH_REPO gh pr merge 12')"
GH_REPO=someone/else run_case deny 1 Bash "$WT" "$(sh_ 'unset GH_REPO; gh pr merge 12')"
GH_REPO=someone/else run_case deny 1 Bash "$WT" "$(sh_ 'GH_REPO= gh pr merge 12')"
GH_REPO=someone/else run_case deny 1 Bash "$WT" "$(sh_ 'export GH_REPO=""; gh pr merge 12')"
GH_REPO=someone/else run_case deny 1 Bash "$WT" "$(sh_ 'unset GH_REPO; gh api -X PUT repos/{owner}/pub-repo/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ "export GH_REPO=alice/other; GH_REPO=someone/else bash -c 'gh pr merge 12'")"
# forms no test covered
q git -C "$T/free" remote add pushy https://github.com/someone/else.git
q git -C "$T/free" remote set-url --push pushy git@github.com:alice/other.git
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 12')"
q git -C "$T/free" remote remove pushy
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X HEAD repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api repos/alice/other/merges --field=base=main')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api repos/alice/other/merges --raw-field=base=main')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api repos/alice/other/merges --input=-')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 --body-file https://github.com/alice/other/pull/1')"
echo '{"query":"mutation{mergePullRequest(input:{}){clientMutationId}}"}' > "$T/q.json"
run_case deny 1 Bash "$T" "$(sh_ 'gh api graphql --input q.json')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api --method=PUT repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT //repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -iH "Accept: x" -X PUT repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api https://ghe.example/api/graphql -f query="mutation{mergePullRequest(input:{}){clientMutationId}}"')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 -R someone/else -R=')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 -R someone/else --repo=')"
q git init -b main "$T/noremote"
cp "$GIT_POLICY_REPOS" "$T/repos.bak"; echo "$T/noremote" >> "$GIT_POLICY_REPOS"
run_case deny 1 Bash "$T/noremote" "$(sh_ 'gh pr merge 12')"
cp "$T/repos.bak" "$GIT_POLICY_REPOS"
GIT_POLICY_REPOS=/nonexistent run_case allow "" Bash "$F" "$(sh_ 'gh pr merge 12 -R "$R"')"
run_case deny 1 Bash "$F" "$(sh_ "gh api /graphql -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'")"
run_case deny 1 Bash "$F" "$(sh_ "gh api https://api.github.com/graphql -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'")"
run_case deny 1 Bash "$F" "$(sh_ "gh api GRAPHQL -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'")"
run_case deny 1 Bash "$F" "$(sh_ "Q='mutation{mergePullRequest(input:{}){clientMutationId}}'; gh api graphql -f query=\"\$Q\"")"
run_case deny 1 Bash "$F" "$(sh_ 'gh api graphql -F query=@/dev/stdin <<< "mutation{enqueuePullRequest(input:{}){clientMutationId}}"')"
run_case deny 1 Bash "$T" "$(sh_ "printf 'mutation{mergePullRequest(input:{}){clientMutationId}}' > q2.gql && gh api graphql -F query=@q2.gql")"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT repositories/12345/pulls/12/merge')"
run_case allow "" Bash "$F" "$(sh_ 'gh api repositories/12345/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT HTTPS://API.GITHUB.COM:443/repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT https://ghe.example.com/api/v3/repos/alice/other/pulls/12/merge')"
run_case deny 1 Bash "$T/clone2" "$(sh_ 'gh api -X PUT repos/{owner}/pub-repo/pulls/12/merge')"
run_case deny 1 Bash "$T/clone2" "$(sh_ 'gh api -X PUT repos/pub-owner/{repo}/pulls/12/merge')"
run_case allow "" Bash "$T/clone2" "$(sh_ 'gh api -X PUT repos/{owner}/else/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'GH_REPO=alice/other gh api -X PUT repos/{owner}/{repo}/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "repos/$O/other/pulls/12/merge"')"
# second review of #21
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 -R ""')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 --repo=')"
run_case deny 1 Bash "$WT" "$(sh_ 'gh pr merge 12 -R someone/else -R ""')"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge HTTPS://github.com/pub-owner/pub-repo/pull/12')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -iX PUT repos/pub-owner/pub-repo/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -iXPUT repos/pub-owner/pub-repo/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -if base=main repos/pub-owner/pub-repo/merges')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -iH "Accept: x" repos/pub-owner/pub-repo/pulls/12/merge')"
run_case deny 1 Bash "$F" "$(sh_ "gh api -X PUT 'repos/pub-owner/pub-repo/pulls/12/merge#'")"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT repos/pub-owner/pub-repo/pulls/12/merge/?x=1')"
run_case deny 1 Bash "$F" "$(sh_ "gh api 'graphql?x=1' -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'")"
run_case deny 1 Bash "$F" "$(sh_ "gh api graphql/ -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'")"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "$EP"')"
run_case deny 1 Bash "$F" "$(sh_ 'gh api -X PUT "$BASE/pulls/12/merge"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api "$EP"')"
run_case allow "" Bash "$F" "$(sh_ 'gh api -X POST "repos/someone/else/issues/$N/comments" -f body=x')"
q git init -b main "$T/rewritten"
q git -C "$T/rewritten" config url.https://github.com/io-owner/.insteadOf ghx:
q git -C "$T/rewritten" remote add origin ghx:repo-io
printf '%s\n%s\n%s\n' "$T/repo" "$T/other" "$T/rewritten" > "$GIT_POLICY_REPOS"
run_case deny 1 Bash "$F" "$(sh_ 'gh pr merge 1 -R io-owner/repo-io')"
printf '# test allowlist\n%s\n\n%s\n' "$T/repo" "$T/other" > "$GIT_POLICY_REPOS"

echo "== rule 3 blanket-staging"
run_case deny 3 Bash "$WT" "$(sh_ 'git add -A')"
run_case deny 3 Bash "$WT" "$(sh_ 'git add .')"
run_case deny 3 Bash "$WT" "$(sh_ 'git add --all')"
run_case deny 3 Bash "$WT" "$(sh_ 'git add -Av')"
run_case deny 3 Bash "$WT" "$(sh_ 'git add -- .')"
run_case deny 3 Bash "$WT" "$(sh_ 'git commit -a -m x')"
run_case deny 3 Bash "$WT" "$(sh_ 'git commit -am x')"
run_case deny 3 Bash "$WT" "$(sh_ 'git commit -qam x')"
run_case deny 3 Bash / "$(sh_ "git -C $WT commit -av")"
run_case deny 3 Bash "$F" "$(sh_ 'git commit --all -m x')"
run_case deny 3 Bash /nonexistent "$(sh_ 'git add -A')"
run_case allow "" Bash "$WT" "$(sh_ 'git add path/file')"
run_case allow "" Bash "$WT" "$(sh_ 'git add -p file')"
run_case allow "" Bash "$WT" "$(sh_ 'git commit -m x')"
run_case allow "" Bash "$WT" "$(sh_ 'git commit --amend -m x')"
run_case allow "" Bash "$WT" "$(sh_ 'git commit -m "-a"')"
run_case allow "" Bash "$WT" "$(sh_ 'git commit -mfoo --author="A <a@a>" --allow-empty')"

echo "== rule 4 immutable-dir"
run_case deny 4 Edit "$V" "$(fp "$V/raw/paper.pdf")"
run_case deny 4 Write "$V" "$(fp "$V/raw/sub/new.md")"
run_case allow "" Edit "$V" "$(fp "$V/raw/my survey paper/main.tex")"
run_case allow "" Write "$V" "$(fp "$V/wiki/page.md")"
run_case deny 4 Edit "$V" "$(fp 'raw/x.md')"
run_case deny 4 Edit "$V/wiki" "$(fp '../raw/x.md')"
run_case deny 4 Bash "$V" "$(sh_ 'echo hi > raw/x.md')"
run_case deny 4 Bash "$V" "$(sh_ 'echo hi >> "raw/my file.md"')"
run_case deny 4 Bash "$V" "$(sh_ 'echo hi 2>raw/err.log')"
run_case deny 4 Bash "$V" "$(sh_ 'cd raw && echo hi > x.md')"
run_case deny 4 Bash "$V" "$(sh_ 'tee raw/x.md')"
run_case deny 4 Bash "$V" "$(sh_ 'mv raw/a.md wiki/')"
run_case deny 4 Bash "$V" "$(sh_ 'cp wiki/a.md raw/b.md')"
run_case allow "" Bash "$V" "$(sh_ 'cp raw/a.md wiki/')"
run_case deny 4 Bash "$V" "$(sh_ 'rm -rf raw')"
run_case deny 4 Bash "$V" "$(sh_ 'rm raw/a.md')"
run_case deny 4 Bash "$V" "$(sh_ "sed -i '' 's/a/b/' raw/a.md")"
run_case deny 4 Bash "$V" "$(sh_ "perl -pi -e 's/a/b/' raw/a.md")"
run_case allow "" Bash "$V" "$(sh_ "sed 's/a/b/' raw/a.md")"
run_case deny 4 Bash "$V" "$(sh_ 'touch raw/new')"
run_case allow "" Bash "$V" "$(sh_ 'cat raw/a.md')"
run_case allow "" Bash "$V" "$(sh_ 'echo hi > wiki/x.md')"
run_case allow "" Bash "$V" "$(sh_ "touch 'raw/my survey paper/notes.md'")"
run_case deny 4 Bash "$V" "$(sh_ 'dd if=/dev/zero of=raw/z bs=1 count=1')"
run_case deny 4 apply_patch "$V" "$(pt '*** Begin Patch
*** Update File: raw/a.md
@@
-x
+y
*** End Patch')"
run_case allow "" apply_patch "$V" "$(pt '*** Begin Patch
*** Add File: wiki/new.md
+hello
*** End Patch')"
run_case deny 4 apply_patch "$V" "$(pt '*** Begin Patch
*** Update File: wiki/a.md
*** Move to: raw/a.md
*** End Patch')"
run_case deny 4 Bash "$V" "$(sh_ 'git rm raw/a.md')"
run_case deny 4 Bash "$V" "$(sh_ 'bash -c "echo x > raw/y.md"')"
run_case allow "" Bash "$V" "$(sh_ 'cat > wiki/n.md <<EOF
rm raw/a.md
EOF')"

echo "== rule 5 destructive"
run_case deny 5 Bash "$F" "$(sh_ 'git push --force origin main')"
run_case deny 5 Bash "$F" "$(sh_ 'git push -fu origin main')"
run_case deny 5 Bash "$F" "$(sh_ 'git push --force-with-lease')"
run_case deny 5 Bash "$F" "$(sh_ 'git push origin +topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git push origin --delete topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git push origin :topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git push --mirror backup')"
# deleting a remote branch: allowed once what the remote has there is in its default branch
D=$T/del
q git init --bare -b main "$T/del.git"
q git clone "$T/del.git" "$D"
q git -C "$D" commit --allow-empty -m init
q git -C "$D" push -u origin main
q git -C "$D" remote set-head origin main
q git -C "$D" tag v1 && q git -C "$D" push origin v1
q git -C "$D" branch merged-b && q git -C "$D" push origin merged-b
q git -C "$D" switch -c open-b && q git -C "$D" commit --allow-empty -m wip && q git -C "$D" push origin open-b
q git -C "$D" switch main
run_case allow "" Bash "$D" "$(sh_ 'git push origin --delete merged-b')"
run_case allow "" Bash "$D" "$(sh_ 'git push origin :merged-b')"
run_case allow "" Bash "$D" "$(sh_ 'git push -d origin merged-b')"
run_case allow "" Bash / "$(sh_ "git -C $D push origin --delete merged-b")"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete merged-b open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin merged-b:main :open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete nonexistent')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete main')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete v1')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin :refs/tags/v1')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --delete')"
run_case deny 5 Bash "$D" "$(sh_ 'git push "$R" --delete merged-b')"
# a lease with an explicit expected value narrows a push that only deletes; nothing else
MB=$(git -C "$D" rev-parse merged-b)
run_case allow "" Bash "$D" "$(sh_ "git push --force-with-lease=refs/heads/merged-b:$MB origin --delete merged-b")"
run_case allow "" Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB origin :merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=refs/heads/open-b:$MB origin --delete open-b")"
run_case deny 5 Bash "$D" "$(sh_ 'git push --force-with-lease origin --delete merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --force-with-lease=merged-b origin --delete merged-b')"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB origin merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=main:$MB origin main")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB origin :merged-b open-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB --force origin --delete merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB -f origin --delete merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB origin")"
run_case allow "" Bash "$D" "$(sh_ "git push origin --force-with-lease=merged-b:$MB --delete merged-b")"
run_case allow "" Bash "$D" "$(sh_ "git push --force-with-l=merged-b:$MB origin --delete merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB --delete --no-delete origin open-b:merged-b")"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB -d --no-del origin open-b:merged-b")"
run_case allow "" Bash "$D" "$(sh_ "git push --force-with-lease=merged-b:$MB --no-delete --delete origin merged-b")"
# push options git accepts abbreviated, and refspecs after --
run_case allow "" Bash "$D" "$(sh_ 'git push origin --de merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --del open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --de open-b')"
run_case deny 5 Bash "$D" "$(sh_ "git push --force-with-l=open-b:$MB origin merged-b:open-b")"
run_case deny 5 Bash "$D" "$(sh_ 'git push --force-w origin merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --pru origin')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --mirr origin')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete merged-b -- open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin -- +merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin -- :open-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push -- origin :open-b')"
run_case allow "" Bash "$D" "$(sh_ 'git push origin -- :merged-b')"
run_case allow "" Bash "$D" "$(sh_ 'git push --push-option x origin merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --pus x origin :open-b')"
run_case allow "" Bash "$D" "$(sh_ 'git push --e x origin --delete merged-b')"
run_case deny 5 Bash "$D" "$(sh_ 'git push --e x origin --delete open-b')"
# the remote's branch moved on since the last fetch: what's there now decides
q git clone "$T/del.git" "$T/del-other"
q git -C "$T/del-other" switch merged-b && q git -C "$T/del-other" commit --allow-empty -m later && q git -C "$T/del-other" push origin merged-b
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete merged-b')"
# ...or a pull request into the default branch merged at what the remote has there (squash/rebase)
q git -C "$D" switch -c squashed-b && q git -C "$D" commit --allow-empty -m sq && q git -C "$D" push origin squashed-b
q git -C "$D" switch main
SQ=$(git -C "$D" rev-parse squashed-b)
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete squashed-b')"
printf 'squashed-b %s other\n' "$SQ" > "$T/merged-prs"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete squashed-b')"
printf 'squashed-b %s main\n' "$SQ" > "$T/merged-prs"
run_case allow "" Bash "$D" "$(sh_ 'git push origin --delete squashed-b')"
run_case allow "" Bash "$D" "$(sh_ "git push --force-with-lease=refs/heads/squashed-b:$SQ origin --delete squashed-b")"
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete squashed-b open-b')"
q git -C "$D" switch squashed-b && q git -C "$D" commit --allow-empty -m after && q git -C "$D" push origin squashed-b
q git -C "$D" switch main
run_case deny 5 Bash "$D" "$(sh_ 'git push origin --delete squashed-b')"
: > "$T/merged-prs"
run_case allow "" Bash "$F" "$(sh_ 'git push -o ci.skip origin topic')"
run_case allow "" Bash "$F" "$(sh_ 'git push origin :')"
run_case allow "" Bash "$F" "$(sh_ 'git push --recurse-submodules=check --push-option=x origin topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git clean -fd')"
run_case deny 5 Bash "$F" "$(sh_ 'git clean --force -x')"
run_case allow "" Bash "$F" "$(sh_ 'git clean -nd')"
run_case allow "" Bash "$F" "$(sh_ 'git clean -dn')"
run_case allow "" Bash "$F" "$(sh_ 'git clean -fdn')"
run_case allow "" Bash "$F" "$(sh_ 'git branch -D topic')"
run_case allow "" Bash "$F" "$(sh_ 'git branch --delete --force topic')"
run_case allow "" Bash "$F" "$(sh_ 'git branch -d topic')"
# branch -D: allowed once a pull request into the default branch merged at the branch's tip
q git -C "$F" switch -c sq && q git -C "$F" commit --allow-empty -m sq && q git -C "$F" switch main
FSQ=$(git -C "$F" rev-parse sq)
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
printf 'sq %s main\n' "$FSQ" > "$T/merged-prs"
run_case allow "" Bash "$F" "$(sh_ 'git branch -D sq')"
run_case allow "" Bash "$F" "$(sh_ 'git branch --delete --force sq')"
run_case allow "" Bash "$F" "$(sh_ 'git branch -d -f sq')"
run_case allow "" Bash / "$(sh_ "git -C $F branch -D sq")"
run_case allow "" Bash "$F" "$(sh_ 'git branch -D sq topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D topic landed-not')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq nonexistent')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D -r sq')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D $B')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D refs/heads/sq')"
GIT_POLICY_GH=$T/no-such-gh run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
printf 'sq %s release\n' "$FSQ" > "$T/merged-prs"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
printf 'sq %s main\n' "$(git -C "$F" rev-parse main)" > "$T/merged-prs"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
printf 'other %s main\n' "$FSQ" > "$T/merged-prs"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
# -D of a branch already in the default branch (stale upstream makes -d refuse)
q git -C "$F" branch landed main~1
run_case allow "" Bash "$F" "$(sh_ 'git branch -D landed')"
run_case deny 5 Bash "$F" "$(sh_ 'git status; git branch -D landed')"
run_case deny 5 Bash "$F" "$(sh_ "git --git-dir=$F/.git branch -D landed")"
run_case deny 5 Bash "$F" "$(sh_ "env -C $T/alt git branch -D landed")"
run_case deny 5 Bash "$F" "$(sh_ 'printf x > .git/refs/heads/landed && git branch -D landed')"
# ...never the default branch itself, which is trivially in itself
q git -C "$F" switch -c side
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D main')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D master')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D main landed')"
q git -C "$F" switch main
# ...or in origin's default branch when there is no local one
q git clone "$T/del.git" "$T/del3"
q git -C "$T/del3" switch -c work
q git -C "$T/del3" update-ref -d refs/heads/main
q git -C "$T/del3" branch ol origin/main
q git -C "$T/del3" switch -c unm && q git -C "$T/del3" commit --allow-empty -m unm && q git -C "$T/del3" switch work
run_case allow "" Bash "$T/del3" "$(sh_ 'git branch -D ol')"
run_case deny 5 Bash "$T/del3" "$(sh_ 'git branch -D unm')"
# force-delete spelled other ways: clusters, abbreviations, names after --
: > "$T/merged-prs"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -df sq')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -fd sq')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -d --forc sq')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch --dele -f sq')"
run_case allow "" Bash "$F" "$(sh_ 'git branch -d --format=x sq')"
printf 'sq %s main\n' "$FSQ" > "$T/merged-prs"
run_case allow "" Bash "$F" "$(sh_ 'git branch -df sq')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq -- -x')"
run_case deny 5 Bash "$F" "$(sh_ 'git branch -D --rem sq')"
# the tip checked must be the one git acts on
q git init -b main "$T/alt"
q git -C "$T/alt" commit --allow-empty -m init
q git -C "$T/alt" switch -c sq && q git -C "$T/alt" commit --allow-empty -m unmerged
run_case deny 5 Bash "$F" "$(sh_ "git --git-dir=$T/alt/.git branch -D sq")"
run_case deny 5 Bash "$F" "$(sh_ "git --git-dir $T/alt/.git --work-tree $T/alt branch -D sq")"
run_case deny 5 Bash "$F" "$(sh_ "GIT_DIR=$T/alt/.git git branch -D sq")"
run_case deny 5 Bash "$F" "$(sh_ "export GIT_DIR=$T/alt/.git; git branch -D sq")"
run_case deny 5 Bash "$F" "$(sh_ 'git switch sq && git commit --allow-empty -m late && git switch main && git branch -D sq')"
run_case deny 5 Bash "$F" "$(sh_ 'gh pr checkout 1; git branch -D sq')"
run_case allow "" Bash "$F" "$(sh_ 'echo cleanup && git branch -D sq')"
# gh that hangs counts as not merged
touch "$T/gh-hang"
GIT_POLICY_GH_SECS=1 run_case deny 5 Bash "$F" "$(sh_ 'git branch -D sq')"
rm -f "$T/gh-hang"
: > "$T/merged-prs"
run_case deny 5 Bash "$F" "$(sh_ 'git stash drop')"
run_case deny 5 Bash "$F" "$(sh_ 'git stash clear')"
run_case allow "" Bash "$F" "$(sh_ 'git stash pop')"
run_case deny 5 Bash "$F" "$(sh_ 'git filter-branch --tree-filter x HEAD')"
run_case deny 5 Bash "$F" "$(sh_ 'git reflog expire --expire=now --all')"
run_case deny 5 Bash "$F" "$(sh_ 'git gc --prune=now')"
run_case deny 5 Bash "$F" "$(sh_ 'git worktree remove --force ../x')"
run_case allow "" Bash "$F" "$(sh_ 'git worktree remove ../x')"
# one --force on a clean worktree loses nothing (git demands it whenever submodules exist)
run_case allow "" Bash "$T/repo" "$(sh_ 'git worktree remove --force ../repo-wt')"
run_case allow "" Bash "$F" "$(sh_ "git worktree remove -f '$T/repo-wt'")"
run_case deny 5 Bash "$T/repo" "$(sh_ 'git worktree remove -f -f ../repo-wt')"
echo u > "$T/repo-wt/untracked.txt"
run_case deny 5 Bash "$T/repo" "$(sh_ 'git worktree remove --force ../repo-wt')"
rm "$T/repo-wt/untracked.txt"
# clean tree: discarding is harmless
run_case allow "" Bash "$F" "$(sh_ 'git reset --hard HEAD~1')"
run_case allow "" Bash "$F" "$(sh_ 'git checkout -- f.txt')"
run_case allow "" Bash "$F" "$(sh_ 'git restore f.txt')"
echo changed > "$F/f.txt"
run_case deny 5 Bash "$F" "$(sh_ 'git reset --hard')"
run_case allow "" Bash "$F" "$(sh_ 'git reset --soft HEAD~1')"
run_case deny 5 Bash "$F" "$(sh_ 'git checkout -- f.txt')"
run_case deny 5 Bash "$F" "$(sh_ 'git checkout f.txt')"
run_case deny 5 Bash "$F" "$(sh_ 'git checkout .')"
run_case deny 5 Bash "$F" "$(sh_ 'git checkout -f topic')"
run_case deny 5 Bash "$F" "$(sh_ 'git checkout topic f.txt')"
run_case allow "" Bash "$F" "$(sh_ 'git checkout topic')"
run_case allow "" Bash "$F" "$(sh_ 'git checkout -b newbranch')"
run_case deny 5 Bash "$F" "$(sh_ 'git restore f.txt')"
run_case deny 5 Bash "$F" "$(sh_ 'git restore -SW f.txt')"
run_case allow "" Bash "$F" "$(sh_ 'git restore --staged f.txt')"
run_case deny 5 Bash "$F" "$(sh_ 'git switch --discard-changes topic')"
run_case allow "" Bash "$F" "$(sh_ 'git switch topic')"
run_case deny 5 Bash / "$(sh_ "cd $F && git reset --hard")"
git -C "$F" checkout -q -- f.txt

echo "== rule 6 outward"
run_case deny 6 Bash "$F" "$(sh_ 'git remote add other https://example.com/x.git')"
run_case deny 6 Bash "$F" "$(sh_ 'git remote set-url origin https://example.com/x.git')"
run_case allow "" Bash "$F" "$(sh_ 'git remote -v')"
run_case deny 6 Bash "$F" "$(sh_ 'gh repo edit --visibility public')"
run_case deny 6 Bash "$F" "$(sh_ 'gh repo delete me/x --yes')"
run_case deny 6 Bash "$F" "$(sh_ 'gh repo create x --public')"
run_case allow "" Bash "$F" "$(sh_ 'gh repo create x --private')"
run_case deny 6 Bash "$F" "$(sh_ 'gh release create v1 --notes "x"')"
run_case deny 6 Bash "$F" "$(sh_ 'gh -R me/x release delete v1')"
run_case deny 6 Bash "$F" "$(sh_ 'gh workflow run deploy.yml')"
run_case allow "" Bash "$F" "$(sh_ 'gh pr view 3 && gh pr list')"
run_case allow "" Bash "$F" "$(sh_ 'git push origin v1 && git push --tags')"
mkdir -p "$F/.github/workflows"; printf 'on:\n  push:\n    tags:\n      - "*"\n' > "$F/.github/workflows/release.yml"
run_case deny 6 Bash "$F" "$(sh_ 'git push --tags')"
run_case deny 6 Bash "$F" "$(sh_ 'git push origin refs/tags/v1')"
run_case deny 6 Bash "$F" "$(sh_ 'git push --follow-tags origin main')"
run_case deny 6 Bash "$F" "$(sh_ 'git push origin v1')"
run_case allow "" Bash "$F" "$(sh_ 'git push origin topic')"

echo "== denials are logged"
check() {  # check <desc> <condition...>
  if "${@:2}"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi
}
nlog() { [ -f "$AGENT_FEEDBACK_LOG" ] && wc -l < "$AGENT_FEEDBACK_LOG" | tr -d ' ' || echo 0; }
n0=$(nlog)
run_case allow "" Bash "$F" "$(sh_ 'git status')"
check "an allowed call logs nothing" [ "$(nlog)" = "$n0" ]
run_case deny 3 Bash "$F" "$(sh_ 'git add -A')"
check "a denial logs one line" [ "$(nlog)" = $((n0 + 1)) ]
last=$(tail -n 1 "$AGENT_FEEDBACK_LOG" 2>/dev/null)
check "the line names kind, rule, session, cwd and command" \
  [ "$(printf '%s' "$last" | jq -r '[.kind, .subject, .session, .cwd, .command] | join("|")' 2>/dev/null)" \
    = "denial|git-policy rule 3 (blanket-staging)|test|$F|git add -A" ]
mkfifo "$T/fifo"; t0=$(date +%s)
AGENT_FEEDBACK_LOG=$T/fifo run_case deny 3 Bash "$F" "$(sh_ 'git commit -a -m x')"
check "a log write that hangs is cut off within seconds" [ $(( $(date +%s) - t0 )) -lt 8 ]
mkdir -p "$T/lone" && cp "$HOOK" "$T/lone/git-policy.sh"
HOOK0=$HOOK HOOK=$T/lone/git-policy.sh
run_case deny 3 Bash "$F" "$(sh_ 'git add .')"
HOOK=$HOOK0
check "without agent-feedback.sh the hook still denies and logs nothing" [ "$(nlog)" = $((n0 + 1)) ]

echo "== multi-line commands"
# a newline ends a word: BSD awk's split(..., "|") also splits on newline, which once kept "\n" out of SPC
printf '# test allowlist\n%s\n\n%s\n' "$T/repo" "$T/other" > "$GIT_POLICY_REPOS"
run_case deny 1 Bash "$WT" "$(sh_ 'echo hi
git push origin main')"
run_case deny 1 Bash "$R" "$(sh_ 'echo hi
git commit -m x')"
run_case deny 3 Bash "$WT" "$(sh_ 'echo hi
git add -A')"
run_case deny 1 Bash "$WT" "$(sh_ 'true
gh pr merge 12')"
run_case allow "" Bash "$WT" "$(sh_ 'cat <<EOF
a|gh pr merge 12
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'cat <<EOF
x;git push origin main
EOF
echo done')"

echo "== shell keywords"
# a reserved word in command position is not the command: the word after it is
run_case deny 3 Bash "$WT" "$(sh_ 'if true; then git add -A; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'if git add -A; then :; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'if false; then :; elif git add -A; then :; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'if false; then :; else git add -A; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'for f in a; do git add -A; done')"
run_case deny 3 Bash "$WT" "$(sh_ 'while true; do git add -A; done')"
run_case deny 3 Bash "$WT" "$(sh_ 'until git add -A; do :; done')"
run_case deny 3 Bash "$WT" "$(sh_ 'select x in a; do git add -A; done')"
run_case deny 3 Bash "$WT" "$(sh_ '! git add -A')"
run_case deny 3 Bash "$WT" "$(sh_ 'if ! git add -A; then :; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'while ! env git add -A; do :; done')"
run_case deny 3 Bash "$WT" "$(sh_ 'coproc git add -A')"
run_case deny 3 Bash "$WT" "$(sh_ 'case x in x) git add -A;; esac')"
run_case deny 3 Bash "$WT" "$(sh_ 'if true
then git add -A
fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'for f in a
do
  git add -A
done')"
run_case deny 3 Bash "$WT" "$(sh_ 'while true
do git add -A
done')"
run_case deny 1 Bash "$R" "$(sh_ 'if true; then git commit -m x; fi')"
run_case allow "" Bash "$WT" "$(sh_ 'echo if git add -A')"
run_case allow "" Bash "$WT" "$(sh_ 'for f in git add -A; do echo "$f"; done')"
run_case allow "" Bash "$WT" "$(sh_ 'case git in git) echo add -A;; esac')"
run_case allow "" Bash "$WT" "$(sh_ 'if true; then git add a.txt; fi')"

echo "== scripts on a shell's stdin"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'sh <<'"'"'EOF'"'"'
echo hi
git add -A
EOF
echo after')"
run_case deny 3 Bash "$WT" "$(sh_ 'zsh -s <<-EOF
	git add -A
	EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -s arg <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -e <<EOF; echo after
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'sudo bash <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<A <<B
git status
A
git add -A
B')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<EOF
bash <<IN
git add -A
IN
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -O extglob <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -O extglob -c "git add -A"')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<< "git add -A"')"
run_case deny 3 Bash "$WT" "$(sh_ "sh <<< 'cd x; git add -A'")"
run_case deny 1 Bash / "$(sh_ "bash <<EOF
cd $R && git commit -m x
EOF")"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<EOF 3</dev/null
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<EOF 2<&1
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ "bash <<< 'git add -A' 3</dev/null")"
run_case deny 3 Bash "$WT" "$(sh_ 'bash < /dev/null <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -eO extglob <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'sh -euo pipefail <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ "bash -eo pipefail -c 'git add -A'")"
run_case deny 3 Bash "$WT" "$(sh_ 'bash --rcfile /dev/null <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash /dev/stdin <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'source /dev/fd/0 <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'dash <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ '{ bash; } <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ '(bash) <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'for x in a; do bash; done <<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash <<EOF < /dev/null
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash 3<<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'source ./env.sh <<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash <<EOF
git status
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash script.sh <<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'cat <<EOF | grep x
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'grep -c x <<< "git add -A"')"

echo "== scripts on other file descriptors"
run_case deny 3 Bash "$WT" "$(sh_ 'bash 3<<EOF 0<&3
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash 3<<EOF <&3
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash 3<<EOF 0>&3
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash 3<<EOF 4<&3 <&4
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <<EOF 0<&0
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash 3<<EOF <&3-
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash /dev/fd/3 3<<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'source /dev/fd/3 3<<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ '{ bash <&3; } 3<<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash <&3 3<<EOF 0<&3
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'exec 3<<EOF
git add -A
EOF
bash <&3')"
run_case deny 3 Bash "$WT" "$(sh_ 'exec 3<<< '"'"'git add -A'"'"'; bash /dev/fd/3')"
run_case allow "" Bash "$WT" "$(sh_ 'bash 3<<EOF <&4
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash <<EOF <&-
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'exec 3<<EOF
git add -A
EOF
cat <&3')"
# a nested shell inherits the stdin of the command it is in
run_case deny 3 Bash "$WT" "$(sh_ 'bash -c bash <<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ 'bash -c cat <<EOF
git add -A
EOF')"

echo "== shell option and group forms"
run_case deny 3 Bash "$WT" "$(sh_ '{ bash; }<<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ '{ bash; }<<<'"'"'git add -A'"'"'')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -Oe extglob <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -oc pipefail '"'"'git add -A'"'"'')"
run_case deny 3 Bash "$WT" "$(sh_ 'bash -oO pipefail extglob -c '"'"'git add -A'"'"'')"
run_case deny 3 Bash "$WT" "$(sh_ 'zsh -opipefail -c '"'"'git add -A'"'"'')"
run_case deny 3 Bash "$WT" "$(sh_ 'zsh -opipefail <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'source -- /dev/stdin <<EOF
git add -A
EOF')"
run_case deny 3 Bash "$WT" "$(sh_ 'ash <<EOF
git add -A
EOF')"
run_case allow "" Bash "$WT" "$(sh_ '{ echo hi; }>out.txt')"
run_case allow "" Bash "$WT" "$(sh_ 'bash -Oe extglob script.sh <<EOF
git add -A
EOF')"

echo "== cd inside a block"
# whether a branch ran is unknown, so after the block both directories are checked; inside it, only the branch's own
run_case deny 1 Bash "$R" "$(sh_ "if false; then cd /tmp; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "while false; do cd /tmp; done; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "for d in a; do cd /tmp; done; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "case x in y) cd /tmp;; esac; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then cd /tmp; else git commit -m x; fi")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then if b; then cd /tmp; fi; fi; git commit -m x")"
run_case deny 1 Bash "$F" "$(sh_ "if true; then cd $R; fi; git commit -m x")"
run_case deny 1 Bash "$F" "$(sh_ "if a; then cd $R; else cd /tmp; fi; git commit -m x")"
run_case deny 1 Bash "$F" "$(sh_ "if ! cd $R; then :; else git commit -m x; fi")"
run_case deny 1 Bash "$F" "$(sh_ "if cd $R; then git commit -m x; fi")"
run_case deny 1 Bash "$T" "$(sh_ "if a; then cd free; fi; cd ../repo; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then cd /tmp; fi; bash -c 'git commit -m x'")"
run_case allow "" Bash "$R" "$(sh_ "if true; then cd $F; git commit -m x; fi")"
run_case allow "" Bash "$R" "$(sh_ "if a; then cd /tmp; fi; cd $F; git commit -m x")"
run_case allow "" Bash "$R" "$(sh_ "if a; then cd /tmp; elif b; then cd $F; else cd /; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then cd /tmp; elif b; then cd $F; fi; git commit -m x")"
run_case allow "" Bash "$R" "$(sh_ "(if a; then cd /tmp; fi); cd $F && git commit -m x")"
run_case allow "" Bash "$F" "$(sh_ "if a; then cd $WT; fi; git commit -m x")"
run_case deny 4 Bash "$V" "$(sh_ 'if a; then cd /tmp; fi; echo x > raw/a.md')"

echo "== blocks: loops, guards and closers"
# a loop's else may follow a cd from an earlier iteration
run_case deny 1 Bash "$F" "$(sh_ "for i in 1 2; do if [ \$i = 1 ]; then cd $R; else git commit -m x; fi; done")"
# many conditional cds must not push a real directory out of the set
C4='if a; then cd a; fi; if a; then cd b; fi; if a; then cd c; fi; if a; then cd d; fi;'
run_case deny 1 Bash "$F" "$(sh_ "$C4 if a; then :; else cd $R; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "$C4 if a; then cd e; fi; if a; then cd f; fi; git commit -m x")"
# a guard that exits leaves only the directory it guards
run_case allow "" Bash "$R" "$(sh_ "if ! cd $WT; then echo fail; exit 1; fi; git commit -m x")"
run_case allow "" Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else exit 1; fi; git commit -m x")"
run_case allow "" Bash "$R" "$(sh_ "if cd $WT; then :; else echo fail; exit 1; fi; git commit -m x")"
run_case allow "" Bash "$R" "$(sh_ "if cd $WT
then git commit -m x
fi")"
# ... but only where the exit certainly ends the branch
run_case deny 1 Bash "$R" "$(sh_ "if a; then b || exit 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else b || exit 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else b ||
exit 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else b || { c; exit 1; }; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else (exit 1); fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else env exit 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if [ -d $WT ]; then cd $WT; else return 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then exit 1; fi; git commit -m x")"
run_case deny 1 Bash "$R" "$(sh_ "if ! cd $WT; then git commit -m x; fi")"
run_case deny 1 Bash "$R" "$(sh_ "if cd $WT && a; then :; else git commit -m x; fi")"
run_case deny 1 Bash "$F" "$(sh_ "if cd $R && a; then :; else git commit -m x; fi")"
run_case deny 1 Bash "$F" "$(sh_ "case x in a) cd $R;; b) exit 1;; esac; git commit -m x")"
run_case deny 4 Bash "$V" "$(sh_ 'if a; then :; else exit 1; fi > raw/a.md')"
run_case deny 4 Bash "$V" "$(sh_ 'if ! cd /tmp; then exit 1; fi > raw/a.md')"
# a keyword may follow fi, done or esac directly
run_case deny 3 Bash "$WT" "$(sh_ 'if false; then if true; then :; fi else git add -A; fi')"
run_case deny 3 Bash "$WT" "$(sh_ 'if while false; do :; done then git add -A; fi')"
run_case deny 1 Bash "$R" "$(sh_ 'if false; then cd /tmp; if true; then :; fi fi; git commit -m x')"
run_case deny 3 Bash "$WT" "$(sh_ "zsh -Oc 'git add -A'")"
run_case deny 3 Bash "$WT" "$(sh_ "zsh -O -c 'git add -A'")"
run_case deny 3 Bash "$WT" "$(sh_ "bash <<'A'
exec <<'B'
git add -A
B
A")"
run_case allow "" Bash "$WT" "$(sh_ "bash -c 'exec 2>&1; cat' <<'A'
git add -A
A")"
# a case pattern or array element that looks like a keyword does not close a block
CD='if a; then
case $s in
  open) : ;;
  done) : ;;
esac'
run_case deny 1 Bash "$R" "$(sh_ "$CD
exit 0
fi
git commit -m x")"
run_case deny 3 Bash "$F" "$(sh_ "$CD
exit 0
fi
git add -A")"
run_case deny 1 Bash "$R" "$(sh_ 'if a; then s=(done todo); exit 1; fi; git commit -m x')"
run_case deny 1 Bash "$F" "$(sh_ "if true; then
cd $R
$CD
exit 1
fi
git commit -m x
fi")"
run_case deny 1 Bash "$F" "$(sh_ "if true; then
cd $R
$CD
:
else
git commit -m x
fi
fi")"
run_case deny 1 Bash "$R" "$(sh_ "$CD
:
elif cd $F; then :; fi
cd $R
if b; then git commit -m x; fi")"
run_case deny 1 Bash "$R" "$(sh_ "if a; then
case \$s in
  if) : ;;
  fi) : ;;
esac
cd /tmp
fi
git commit -m x")"
# redirections on the line of a keyword
run_case deny 4 Bash "$V" "$(sh_ 'if a; then exit 0; else echo hi > raw/a.md; fi')"
run_case deny 4 Bash "$V" "$(sh_ 'if a; then exit 0
elif echo hi > raw/a.md; then :; fi')"
run_case deny 4 Bash "$V" "$(sh_ 'if ! cd /tmp; then echo x > raw/a.md; fi')"
run_case deny 4 Bash "$V" "$(sh_ 'if a; then cd /tmp; if b; then :; fi fi > raw/a.md')"
# the limit on nested shells covers only text inherited from an outer command
run_case deny 3 Bash "$WT" "$(sh_ "$(i=0; while [ $i -lt 520 ]; do echo 'eval :'; i=$((i+1)); done)
bash -c 'git add -A'")"
# nested shells after conditional cds are read once, not once per directory
t0=$(date +%s)
run_case deny 3 Bash "$WT" "$(sh_ "$C4 bash -c \"$C4 bash -c '$C4 eval \\\"$C4 git add -A\\\"'\"")"
check "nested shells after conditional cds stay fast" [ $(( $(date +%s) - t0 )) -lt 5 ]

echo "== robustness"
raw_case "empty stdin" ''
raw_case "non-JSON stdin" 'not json {'
raw_case "JSON array" '[1,2]'
run_case allow "" Read "$V" "$(fp "$V/raw/a.md")"
run_case allow "" Bash /nonexistent/dir "$(sh_ 'git commit -m x && git push origin main')"

echo "== $PASS passed, $FAIL failed (workdir $T)"
[ $FAIL -eq 0 ] || exit 1
rm -rf "$T"
exit 0
