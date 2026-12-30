#!/usr/bin/env bash
# git-policy.sh: PreToolUse hook for Claude Code and Codex. Denies:
#   rule 1 default-branch:  git commit/push targeting the default branch of an allowlisted repo; merging a
#                           pull request there (gh pr merge, with -R, a PR URL or GH_REPO too; gh api REST or
#                           GraphQL merges; not the desktop app's set_auto_merge tool, which is not Bash)
#   rule 2 push-consent:    any git push in an allowlisted repo whose entry lacks the `push` flag
#   rule 3 blanket-staging: git add -A/--all/./:/ and git commit -a/--all, in any repo
#   rule 4 immutable-dir:   Edit/Write/apply_patch/shell writes to paths under immutable globs
#   rule 5 destructive:     git commands that destroy what git cannot restore, in any repo: force/delete/
#                           mirror/prune pushes; reset --hard, checkout/restore of paths, switch -f over
#                           uncommitted changes; clean -f; branch -D; stash drop/clear; worktree remove -f;
#                           filter-branch/filter-repo; reflog expire/delete; gc --prune=now.
#                           Deleting a branch (branch -D, push --delete) is allowed once nothing would be lost:
#                           its tip is in the default branch, or a pull request into the default branch merged
#                           at exactly that tip (so squash and rebase merges count; asks gh). A push that
#                           only deletes may carry --force-with-lease=<ref>:<sha>, which narrows it further.
#                           Discarding named files (checkout -- FILE..., restore FILE...) is allowed once each
#                           file as it stands, in the working tree and the index, is in a commit on a local
#                           branch at the same path, in a command of a few simple forms (safe_discard).
#                           A variable set to literal text earlier in the command (M=/path; git -C "$M" ...) is
#                           read as if written out, in a second pass that checks rules 5 and 7 as well as
#                           destructive release uploads
#   rule 6 outward:         git remote add/set-url; gh repo delete/rename/edit --visibility/create --public;
#                           gh release delete/delete-asset or upload --clobber
#   rule 7 private:         publishing a word from the user's private list to an allowlisted (public) repo:
#                           gh pr/issue create/edit/comment/close/reopen, gh pr review, gh repo edit, gh label
#                           create/edit, gh release create/edit/upload (arguments, body and notes files, stdin);
#                           gh api writes to one (GraphQL mutations while any is allowlisted); git push (ref
#                           names, and the messages, added lines and added paths of commits not yet on that
#                           remote). Whole words, any case. Text the hook cannot read (from $(...), a pipe,
#                           a file the same command writes; a push after a commit or checkout in the same
#                           command) is refused for an allowlisted repo
# Warn only: pushes of tags where workflows mention tag filters, gh release create/edit/upload,
# and gh workflow run. The shared instructions cover approval before the command runs.
#
# Config (one entry per line; `~` allowed; blank and `#` lines ignored):
#   ~/.claude/hooks/git-policy.repos      <repo path>[<TAB>push]  allowlist for rules 1-2 (public repos,
#                                                                 where a push publishes); `push` records
#                                                                 the user's consent to push non-default
#                                                                 branches there (rule 2)
#   ~/.claude/hooks/git-policy.immutable  <repo path><TAB><glob>  rule 4; `**` crosses `/`,
#                                         a glob starting with `!` excludes for that repo
#   ~/.claude/hooks/git-policy.private    <word or phrase>        rule 7; none listed, no rule 7
# Env overrides:
#   GIT_POLICY_REPOS, GIT_POLICY_IMMUTABLE, GIT_POLICY_PRIVATE  alternative config paths
#   GIT_POLICY_CLOUD=1                      force the cloud exception on (testing)
#   GIT_POLICY_GH                           gh command to ask about merged pull requests (default gh)
#   GIT_POLICY_GH_SECS                      seconds gh may take before it counts as not merged (default 10)
# Cloud exception (rule 2 only): if CLAUDE_CODE_REMOTE or CLAUDE_CODE_CLOUD_SESSION_ID is
#   non-empty (or GIT_POLICY_CLOUD=1), pushes not targeting the default branch are allowed.
#
# Input: hook JSON on stdin. Output: one deny JSON line when a rule fires, else nothing.
# Each denial is also logged by agent-feedback.sh, beside this script, if it is there.
# Always exits 0; internal errors (bad JSON, missing git/jq) allow silently.
# Codex GitHub connector: check model calls for merges and private words and route writes to
# allowlisted git refs through local git. Direct clicks in apps do not go through tool hooks.
# Also handles MultiEdit/NotebookEdit and Codex shell tools named shell/local_shell/exec_command.
#
# Registration: reference/claude-settings.example.json (Claude Code) and codex/hooks.example.json
# (Codex; matcher Edit|Write covers apply_patch). Codex runs it only while trusted: see README.

export LC_ALL=C
set -f

REPOS_FILE=${GIT_POLICY_REPOS:-$HOME/.claude/hooks/git-policy.repos}
GH=${GIT_POLICY_GH:-gh}
GH_SECS=${GIT_POLICY_GH_SECS:-10}
GITCMDS=0   # git and gh commands seen so far in this tool call
VPASS=      # set in the second pass, which reads variables (5, 7 and release clobber)
VARS=$'\n'  # NAME=value lines, the latest first; an empty value is not known
OTHERDIR=   # set when a command runs in a directory the parser does not follow (env -C, sudo -D)
IMM_FILE=${GIT_POLICY_IMMUTABLE:-$HOME/.claude/hooks/git-policy.immutable}
PRIV_FILE=${GIT_POLICY_PRIVATE:-$HOME/.claude/hooks/git-policy.private}
OPC=$'\035'   # prefix of operator tokens (redirections, subshell markers)
UNK=$'\034'   # stands for text the parser cannot know (command substitution, variables)
NL=$'\n'

command -v jq >/dev/null 2>&1 || exit 0

# ---------------------------------------------------------------- input
data=$(jq -r '
  def str: if type == "string" then . elif type == "array" then (map(tostring) | @sh)
           elif . == null then "" else tostring end;
  (.tool_input) as $raw
  | ($raw | if type == "object" then . else {} end) as $ti
  | if (.tool_name | str | startswith("mcp__codex_apps__github_")) then
      ($ti.repository_full_name // $ti.repo_full_name // "") as $repo
      | ([$ti | del(.repository_full_name,.repo_full_name) | .. | strings] | join("\n")) as $text
      | @sh "SID=\(.session_id | str) TOOL=\(.tool_name) HCWD=\(.cwd | str) GH_TARGET=\($repo | str) GH_TEXT=\($text) GH_FORCE=\($ti.force == true)"
    else @sh "SID=\(.session_id | str) TOOL=\(.tool_name | str) HCWD=\(.cwd | str) WDIR=\($ti.workdir | str) CMD=\(($ti.command // $ti.cmd) | str) FPATH=\(($ti.file_path // $ti.notebook_path) | str) PATCH=\([$ti.command, $ti.patch, $ti.input, $raw] | map(select(type == "string" and . != "")) | (.[0] // ""))" end
' 2>/dev/null) || exit 0
[ -n "$data" ] || exit 0
SID= TOOL= HCWD= WDIR= CMD= FPATH= PATCH= connector=
eval "$data"

case $TOOL in
  mcp__codex_apps__github_*)
    # Keep the body out of the refusal log and the shell parser.
    CMD=$TOOL
    action=${TOOL#mcp__codex_apps__github_}
    action=${action#_}
    case $action in
      merge_pull_request|enable_auto_merge) connector=merge ;;
      create_branch|create_file|delete_file|update_file|update_ref|create_commit|create_blob|create_tree) connector=push ;;
      create_issue|update_issue|add_comment_to_issue|update_issue_comment|create_pull_request|update_pull_request|add_review_to_pr|dismiss_pull_request_review|reply_to_review_comment|update_review_comment|label_pr|add_issue_labels) connector=text ;;
      *) exit 0 ;;
    esac ;;
  Bash|shell|local_shell|exec_command|Edit|Write|MultiEdit|NotebookEdit|apply_patch) ;;
  *) exit 0 ;;
esac

# ---------------------------------------------------------------- deny bookkeeping
DENY_N= DENY_MSG= RELEASE_WARNING=
emit() {
  local name
  case $DENY_N in
    1) name=default-branch ;; 2) name=push-consent ;; 3) name=blanket-staging ;; 4) name=immutable-dir ;;
    5) name=destructive ;; 6) name=outward ;; *) name=private ;;
  esac
  # Agents asked the user, got a yes, and ran the command again into the same refusal, or left the
  # work undone without handing it over; so every "ask the user" says how a yes is carried out.
  # Inserted right after the phrase, before any allowed form the message goes on to name.
  DENY_MSG=${DENY_MSG/ask the user/ask the user (the hook still refuses that command as it stands once they agree, so then give them just the refused command to run themselves, written with its full path (git -C /full/path) and any stash or branch named explicitly)}
  jq -nc --arg r "git-policy rule $DENY_N ($name): $DENY_MSG" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  log_denial "git-policy rule $DENY_N ($name)" "$DENY_MSG"
  exit 0
}
# log_denial SUBJECT NOTE: record the refusal for feedback/interview.sh, after the decision is
# printed, for at most 3 seconds; never changes the decision
log_denial() {
  local f
  f=$(dirname "${BASH_SOURCE[0]}")/agent-feedback.sh
  [ -f "$f" ] || return 0
  ( AGENT_FEEDBACK_SESSION=$SID AGENT_FEEDBACK_CWD=$HCWD AGENT_FEEDBACK_COMMAND=${CMD:-${FPATH:-$PATCH}} \
    perl -e 'alarm shift; exec @ARGV' 3 "$BASH" "$f" denial "$1" "$2" </dev/null; : ) >/dev/null 2>&1
}
deny() {
  [ -n "$VPASS" ] && [ "$1" != 5 ] && [ "$1" != 7 ] && [ "$3" != clobber ] && return
  if [ -z "$DENY_N" ] || [ "$1" -lt "$DENY_N" ]; then DENY_N=$1 DENY_MSG=$2; fi
  [ "$DENY_N" = 1 ] && emit
}

# ---------------------------------------------------------------- paths
# resolve PATH BASE -> RES: absolute, ~ expanded, . and .. collapsed, no symlink resolution.
# RES contains $UNK when the path depends on something unknown (variables, $(...)).
resolve() {
  local p=$1 b=$2 c k=0 j out=
  case $p in
    '~') p=$HOME ;;            '~/'*) p=$HOME/${p:2} ;;
    '$HOME') p=$HOME ;;        '$HOME/'*) p=$HOME/${p:6} ;;
    '${HOME}') p=$HOME ;;      '${HOME}/'*) p=$HOME/${p:8} ;;
    '$PWD') p=$b ;;            '$PWD/'*) p=$b/${p:5} ;;
  esac
  case $p in *'$'*|*"$UNK"*) RES=$UNK; return ;; esac
  case $p in
    /*) ;;
    *) case $b in *"$UNK"*) RES=$UNK; return ;; esac; p=$b/$p ;;
  esac
  local IFS=/
  local -a parts o
  parts=($p)
  for c in "${parts[@]}"; do
    case $c in
      ''|.) ;;
      ..) [ $k -gt 0 ] && k=$((k-1)) ;;
      *) o[k]=$c; k=$((k+1)) ;;
    esac
  done
  for ((j = 0; j < k; j++)); do out=$out/${o[j]}; done
  RES=${out:-/}
}

trim() {  # trim VALUE -> TRIM
  TRIM=${1#"${1%%[![:space:]]*}"}
  TRIM=${TRIM%"${TRIM##*[![:space:]]}"}
}

# ---------------------------------------------------------------- rule 4 config
glob_re() {  # glob_re GLOB -> GRE (anchored ERE)
  local g=$1 out= c i=0 n=${#1}
  while [ $i -lt $n ]; do
    c=${g:i:1}
    case $c in
      '*')
        if [ "${g:i+1:1}" = '*' ]; then
          if [ "${g:i+2:1}" = / ]; then out=$out'(.*/)?'; i=$((i+3)); else out=$out'.*'; i=$((i+2)); fi
          continue
        fi
        out=$out'[^/]*' ;;
      '?') out=$out'[^/]' ;;
      '^') out=$out'\^' ;;
      ']') out=$out'[]]' ;;
      '.'|'$'|'+'|'('|')'|'{'|'}'|'|'|'['|'\') out=$out[$c] ;;
      *) out=$out$c ;;
    esac
    i=$((i+1))
  done
  GRE="^$out\$"
}

anc_of() {  # literal leading directory components of a glob -> ANC
  local IFS=/ k=0 n
  local -a parts
  parts=($1); n=${#parts[@]}; ANC=
  while [ $k -lt $((n-1)) ]; do
    case ${parts[k]} in *'*'*|*'?'*|*'['*|'') break ;; esac
    ANC=${ANC:+$ANC/}${parts[k]}
    k=$((k+1))
  done
}

NIM=0 IMM_LOADED=
load_imm() {
  [ -n "$IMM_LOADED" ] && return
  IMM_LOADED=1
  [ -r "$IMM_FILE" ] || return
  local line r g neg
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trim "$line"
    case $TRIM in ''|'#'*) continue ;; esac
    case $line in *$'\t'*) ;; *) continue ;; esac
    trim "${line%%$'\t'*}"; r=$TRIM
    trim "${line#*$'\t'}"; g=$TRIM
    [ -n "$r" ] && [ -n "$g" ] || continue
    neg=0
    case $g in '!'*) neg=1; g=${g#!} ;; esac
    g=${g#./}; g=${g#/}; g=${g%/}
    resolve "$r" /
    IM_R[NIM]=$RES IM_G[NIM]=$g IM_N[NIM]=$neg
    glob_re "$g"; IM_RE[NIM]=$GRE
    anc_of "$g"; IM_A[NIM]=$ANC
    NIM=$((NIM+1))
  done < "$IMM_FILE"
}

# is_protected ABSPATH -> 0 if protected (PROT describes the matching entry)
is_protected() {
  local p=$1 i j r rel re hit=0 a
  case $p in *"$UNK"*) return 1 ;; esac
  shopt -s nocasematch   # macOS volumes are case-insensitive
  for ((i = 0; i < NIM; i++)); do
    [ "${IM_N[i]}" = 1 ] && continue
    r=${IM_R[i]}
    [[ $p == "$r"/* ]] || continue
    rel=${p:${#r}+1}
    re=${IM_RE[i]}
    hit=0
    if [[ $rel =~ $re ]]; then
      hit=1
      for ((j = 0; j < NIM; j++)); do
        [ "${IM_N[j]}" = 1 ] || continue
        [[ ${IM_R[j]} == "$r" ]] || continue
        re=${IM_RE[j]}
        if [[ $rel =~ $re ]]; then hit=0; break; fi
      done
    fi
    a=${IM_A[i]}
    if [ $hit = 0 ] && [ -n "$a" ] && [[ $a == "$rel" || $a == "$rel"/* ]]; then hit=1; fi
    if [ $hit = 1 ]; then
      PROT="$r: ${IM_G[i]}"
      shopt -u nocasematch
      return 0
    fi
  done
  shopt -u nocasematch
  return 1
}

# check_paths WHAT BASE PATH... -> deny rule 4 on the first protected path
check_paths() {
  local what=$1 base=$2 p
  shift 2
  [ $# -gt 0 ] && [ -z "$VPASS" ] || return
  load_imm
  [ $NIM -gt 0 ] || return
  for p in "$@"; do
    resolve "$p" "$base"
    if is_protected "$RES"; then
      deny 4 "$what would modify $RES, which is immutable ($PROT)"
      return
    fi
  done
}

# ---------------------------------------------------------------- base dir
BASE=${WDIR:-${HCWD:-$PWD}}
case $BASE in /*) ;; *) resolve "$BASE" "${HCWD:-$PWD}"; BASE=$RES ;; esac
resolve "$BASE" /; BASE=$RES

# ---------------------------------------------------------------- file tools
patch_paths() {  # patch_paths TEXT -> rule 4 on every path named by the patch
  local line
  local -a ps
  while IFS= read -r line; do
    ps[${#ps[@]}]=${line%$'\r'}
  done < <(printf '%s\n' "$1" | sed -nE 's/^\*\*\* (Update File|Add File|Delete File|Move to): //p')
  check_paths "apply_patch" "$BASE" "${ps[@]}"
}

case $TOOL in
  Edit|Write|MultiEdit|NotebookEdit)
    [ -n "$FPATH" ] && check_paths "$TOOL" "$BASE" "$FPATH"
    [ -n "$DENY_N" ] && emit
    exit 0 ;;
  apply_patch)
    [ -n "$PATCH" ] && patch_paths "$PATCH"
    [ -n "$DENY_N" ] && emit
    exit 0 ;;
esac

# ---------------------------------------------------------------- shell commands
[ -n "$CMD" ] || exit 0
prefilter='git|>|(^|[^A-Za-z0-9_])(gh|tee|mv|cp|rm|rmdir|sed|perl|touch|truncate|ln|mkdir|rsync|install|dd)($|[^A-Za-z0-9_])|Begin Patch'
[ -n "$connector" ] || [[ $CMD =~ $prefilter ]] || exit 0
command -v git >/dev/null 2>&1 || GIT_MISSING=1

# Tokenizer (awk, linear time). Splits into segments on ; && || | & newline ( ) { } $( ` ,
# honours '...' "..." \ quoting, skips comments and heredoc bodies, and prints bash
# assignments: T[i]=token, SS[s]/SE[s]=token range of segment s, SP[s]=1 if only ; or newline
# separates s from the segment before, SO[s]=the operator before s, if it is && || | or &, QL=1 if a $ or ~
# is quoted so that the shell leaves it alone (or a number before > or <), QU=1 if a $ is outside quotes, QD=1 if one
# is in double quotes, HB[i]=body of the heredoc whose delimiter is token i. Operator tokens start with \035 (">", ">>", "&>", ">|", ">&",
# "<", "<<", "<<<", "<&", "<>"; an input operator or ">&" keeps the fd number written before
# it, as "3<<"); "\035(" and "\035)" are one-token segments
# marking subshell entry/exit; \034 marks unknown text.
AWK_TOK='
function q(x) { gsub(SQ, SQ "\\" SQ SQ, x); return SQ x SQ }
function addtok(t) { segn[D]++; segt[D, segn[D]] = t; segh[D, segn[D]] = 0 }
function ftok() {
  if (has[D]) {
    addtok(tok[D])
    if (hdw[D]) { nhd++; HD[nhd] = tok[D]; HDS[nhd] = hds[D]; hdw[D] = 0; segh[D, segn[D]] = nhd }
  }
  tok[D] = ""; has[D] = 0
}
function fseg(   k) {
  if (segn[D] == 0) return
  printf "SS[%d]=%d;SE[%d]=%d\n", ns, nt, ns, nt + segn[D]
  for (k = 1; k <= segn[D]; k++) {
    if (segh[D, k]) HDT[segh[D, k]] = nt
    printf "T[%d]=%s\n", nt, q(segt[D, k]); nt++
  }
  if (!joined) printf "SP[%d]=1\n", ns
  if (jop != "") printf "SO[%d]=%s\n", ns, q(jop)
  ns++; segn[D] = 0; joined = 0; jop = ""
}
function mark(m) { printf "SS[%d]=%d;SE[%d]=%d\nT[%d]=%s\n", ns, nt, ns, nt + 1, nt, q(OP m); nt++; ns++; joined = 1; jop = "" }
function subst(term) {
  mark("(")
  D++; tok[D] = ""; has[D] = 0; segn[D] = 0; hdw[D] = 0
  scan(term)
  D--
  mark(")")
  tok[D] = tok[D] UNK; has[D] = 1
}
function skiphd(   i, j, line, body) {
  for (i = hdi + 1; i <= nhd; i++) {
    body = ""
    while (P <= n) {
      j = P; while (j <= n && C[j] != "\n") j++
      line = substr(s, P, j - P); P = j + 1
      if (HDS[i]) sub(/^\t+/, "", line)
      if (line == HD[i]) break
      body = body line "\n"
    }
    if (i in HDT) printf "HB[%d]=%s\n", HDT[i], q(body)
  }
  hdi = nhd
}
function dollar(   nx, j, d) {
  nx = C[P + 1]
  if (nx == "(") {
    if (C[P + 2] == "(") {
      j = P + 3; d = 2
      while (j <= n && d > 0) { if (C[j] == "(") d++; else if (C[j] == ")") d--; j++ }
      tok[D] = tok[D] UNK; has[D] = 1; P = j; return
    }
    P += 2; subst(")"); return
  }
  if (nx == "{") {
    j = P + 2; d = 1
    while (j <= n && d > 0) { if (C[j] == "{") d++; else if (C[j] == "}") d--; j++ }
    tok[D] = tok[D] substr(s, P, j - P); has[D] = 1; P = j; return
  }
  if (nx == SQ) {
    ql = 1; j = P + 2
    while (j <= n && C[j] != SQ) { if (C[j] == "\\") j++; j++ }
    tok[D] = tok[D] substr(s, P + 2, j - P - 2); has[D] = 1; P = j + 1; return
  }
  if (nx == "\"") { P++; return }
  tok[D] = tok[D] "$"; has[D] = 1; P++
}
function dq(   c, nx, j) {
  has[D] = 1
  while (P <= n) {
    c = C[P]
    if (c == "\"") { P++; return }
    if (c == "\\") {
      nx = C[P + 1]
      if (nx == "$") ql = 1
      if (nx == "\"" || nx == "\\" || nx == "$" || nx == "`") { tok[D] = tok[D] nx; P += 2; continue }
      if (nx == "\n") { P += 2; continue }
      tok[D] = tok[D] "\\"; P++; continue
    }
    if (c == "$") {
      qd = 1
      if (C[P + 1] == "(" || C[P + 1] == "{") { dollar(); continue }
      tok[D] = tok[D] "$"; P++; continue
    }
    if (c == "`") { P++; subst("`"); continue }
    j = P + 1
    while (j <= n && C[j] != "\"" && C[j] != "\\" && C[j] != "$" && C[j] != "`") j++
    if (substr(s, P, j - P) ~ /~/) ql = 1
    tok[D] = tok[D] substr(s, P, j - P); P = j
  }
}
function redir(c,   op, fd) {
  fd = ""
  if (has[D] && tok[D] ~ /^[0-9]+$/) {
    fd = length(tok[D])   # "2">x is the word 2 and a redirection, not 2>x
    if (substr(s, P - fd, fd) != tok[D] || (P - fd > 1 && C[P - fd - 1] !~ /[ \t\n;&|()]/)) ql = 1
    fd = length(tok[D]) > 4 ? 9999 : tok[D] + 0; tok[D] = ""; has[D] = 0
  } else ftok()
  if (C[P + 1] == "(") { P += 2; subst(")"); return }
  P++
  if (c == ">") {
    op = ">"
    if (C[P] == ">") { op = ">>"; P++ } else if (C[P] == "|") { op = ">|"; P++ } else if (C[P] == "&") { op = fd ">&"; P++ }
    addtok(OP op); return
  }
  if (C[P] == "<") {
    P++
    if (C[P] == "<") { P++; addtok(OP fd "<<<"); return }
    hds[D] = 0; if (C[P] == "-") { P++; hds[D] = 1 }
    addtok(OP fd "<<"); hdw[D] = 1; return
  }
  if (C[P] == "&") { P++; addtok(OP fd "<&"); return }
  if (C[P] == ">") { P++; addtok(OP "<>"); return }
  addtok(OP fd "<")
}
function scan(term,   c, nx, j, depth) {
  depth = 0
  while (P <= n) {
    c = C[P]
    if (c == " " || c == "\t") { ftok(); P++; continue }
    if (c == "\n") { ftok(); fseg(); P++; if (nhd > hdi) skiphd(); continue }
    if (c == SQ) {
      j = P + 1; while (j <= n && C[j] != SQ) j++
      if (substr(s, P + 1, j - P - 1) ~ /[$~]/) ql = 1
      tok[D] = tok[D] substr(s, P + 1, j - P - 1); has[D] = 1; P = j + 1; continue
    }
    if (c == "\"") { P++; dq(); continue }
    if (c == "\\") {
      if (C[P + 1] == "\n") { P += 2; continue }
      if (C[P + 1] == "$" || C[P + 1] == "~") ql = 1
      tok[D] = tok[D] C[P + 1]; has[D] = 1; P += 2; continue
    }
    if (c == "#" && !has[D]) { while (P <= n && C[P] != "\n") P++; continue }
    if (c == ";") { ftok(); fseg(); P++; continue }
    if (c == "&") {
      if (C[P + 1] == "&") { ftok(); fseg(); joined = 1; jop = "&&"; P += 2; continue }
      if (C[P + 1] == ">") {
        ftok(); P += 2
        if (C[P] == ">") { P++; addtok(OP "&>>") } else addtok(OP "&>")
        continue
      }
      ftok(); fseg(); joined = 1; jop = "&"; P++; continue
    }
    if (c == "|") {
      ftok(); fseg(); joined = 1; P++; jop = C[P] == "|" ? "||" : "|"
      if (C[P] == "|" || C[P] == "&") P++
      continue
    }
    if (c == "(") { ftok(); fseg(); mark("("); depth++; P++; continue }
    if (c == ")") {
      ftok(); fseg(); P++
      if (depth > 0) { depth--; mark(")"); continue }
      if (term == ")") return
      continue
    }
    if (c == "`") {
      if (term == "`") { ftok(); fseg(); P++; return }
      P++; subst("`"); continue
    }
    if (c == "$") { qu = 1; dollar(); continue }
    if ((c == "{" || c == "}") && !has[D]) {
      nx = C[P + 1]
      if (P == n || nx == " " || nx == "\t" || nx == "\n" || (c == "}" && (nx == ";" || nx == "&" || nx == "|" || nx == ")" || nx == "<" || nx == ">"))) {
        ftok(); fseg(); joined = 1; P++; continue
      }
    }
    if (c == ">" || c == "<") { redir(c); continue }
    j = P + 1; while (j <= n && !(C[j] in SPC)) j++
    tok[D] = tok[D] substr(s, P, j - P); has[D] = 1; P = j
  }
  ftok(); fseg()
}
BEGIN {
  SQ = "\047"; OP = "\035"; UNK = "\034"
  split(" |\t|\n|\"|\\|$|`|(|)|{|}|<|>|&|;|#|" SQ, tmp, "|")
  for (k in tmp) SPC[tmp[k]] = 1
  SPC["|"] = 1; SPC["\n"] = 1   # BSD awk split(..., "|") also splits on newline, dropping "\n"
  s = ENVIRON["GP_CMD"]; nt = ENVIRON["GP_TB"] + 0; ns = ENVIRON["GP_SB"] + 0
  n = split(s, C, "")
  P = 1; D = 0; nhd = 0; hdi = 0; joined = 0
  scan("")
  printf "NT=%d;NS=%d;QL=%d;QU=%d;QD=%d\n", nt, ns, ql, qu, qd
}'

NT=0 NS=0 QL=0 QU=0 QD=0
tokenize() {  # appends segments of $1 to T/SS/SE
  local out
  out=$(GP_CMD=$1 GP_TB=$NT GP_SB=$NS awk "$AWK_TOK" 2>/dev/null) || return 1
  case $out in *"NT="*) eval "$out" ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------- git helpers
RI_DIR=$UNK
RC_DIR=() RC_CDIR=() RC_TOP=() RC_BRANCH=() RC_DEFS=()   # what repo_info found, by directory
repo_info() {  # repo_info DIR -> RI_CDIR RI_TOP RI_BRANCH RI_DEFS; 1 if not a repo
  local d=$1 i
  [ -n "$GIT_MISSING" ] && return 1
  case $d in *"$UNK"*) return 1 ;; esac
  if [ "$d" != "$RI_DIR" ]; then
    RI_DIR=$d
    for i in "${!RC_DIR[@]}"; do
      [ "${RC_DIR[i]}" = "$d" ] || continue
      RI_CDIR=${RC_CDIR[i]} RI_TOP=${RC_TOP[i]} RI_BRANCH=${RC_BRANCH[i]} RI_DEFS=${RC_DEFS[i]}
      [ -n "$RI_CDIR" ]; return
    done
    read_repo "$d"
    i=${#RC_DIR[@]}
    RC_DIR[i]=$d RC_CDIR[i]=$RI_CDIR RC_TOP[i]=$RI_TOP RC_BRANCH[i]=$RI_BRANCH RC_DEFS[i]=$RI_DEFS
  fi
  [ -n "$RI_CDIR" ]
}
read_repo() {
  local d=$1 out
  RI_CDIR= RI_TOP= RI_BRANCH= RI_DEFS=
  [ -d "$d" ] || return 1
  out=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir --show-toplevel 2>/dev/null) || return 1
  case $out in *"$NL"*) ;; *) return 1 ;; esac
  RI_CDIR=${out%%"$NL"*} RI_TOP=${out#*"$NL"}
  RI_BRANCH=$(git -C "$d" branch --show-current 2>/dev/null)
  out=$(git -C "$d" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null)
  out=${out#refs/remotes/origin/}
  RI_DEFS=${out:-main master}
  return 0
}

is_default() {
  local b
  for b in $RI_DEFS; do [ "$1" = "$b" ] && return 0; done
  return 1
}

ALLOW_LOADED= NAL=0
al_load() {  # reads the allowlist once -> AL (common dirs), AL_P (push flags), AL_TOP (paths), NAL
  local line out flag
  [ -n "$ALLOW_LOADED" ] && return
  ALLOW_LOADED=1
  [ -r "$REPOS_FILE" ] || return
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trim "$line"
    case $TRIM in ''|'#'*) continue ;; esac
    flag=
    case $line in *$'\t'*) trim "${line#*$'\t'}"; flag=$TRIM; trim "${line%%$'\t'*}" ;; esac
    resolve "$TRIM" /
    out=$(git -C "$RES" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || continue
    AL[NAL]=$out AL_P[NAL]=0 AL_TOP[NAL]=$RES
    [ "$flag" = push ] && AL_P[NAL]=1
    NAL=$((NAL+1))
  done < "$REPOS_FILE"
}

is_allowlisted() {  # is_allowlisted COMMONDIR -> AL_PUSHOK=1 if its entry carries the push flag
  local i
  al_load
  AL_PUSHOK=0
  for ((i = 0; i < NAL; i++)); do
    [ "${AL[i]}" = "$1" ] && { AL_PUSHOK=${AL_P[i]}; return 0; }
  done
  return 1
}

# slug URL|[HOST/]OWNER/REPO -> SLUG=owner/repo, lowercased (GitHub ignores case); 1 if none.
# The host is dropped: a name that matches on another host is refused too, which errs safe.
slug() {
  local u=$1 o r sl=/
  SLUG=
  case $u in ''|*"$UNK"*|*'$'*) return 1 ;; esac
  u=${u%/}; u=${u%.git}; u=${u%/}
  u=${u//:/$sl}
  case $u in */*) ;; *) return 1 ;; esac
  r=${u##*/} o=${u%/*}; o=${o##*/}
  [ -n "$o" ] && [ -n "$r" ] || return 1
  SLUG=$(printf '%s/%s' "$o" "$r" | tr '[:upper:]' '[:lower:]')
}

RSC_DIR=() RSC=()   # what remote_slugs found, by directory
remote_slugs() {  # remote_slugs DIR -> RS (owner/repo of each remote's URLs, insteadOf applied, one per line)
  local n u i
  for i in "${!RSC_DIR[@]}"; do [ "${RSC_DIR[i]}" = "$1" ] && { RS=${RSC[i]}; return; }; done
  RS=
  for n in $(git -C "$1" remote 2>/dev/null); do
    while IFS= read -r u; do
      slug "$u" && RS=$RS$SLUG$NL
    done <<EOF
$(git -C "$1" remote get-url --all "$n" 2>/dev/null; git -C "$1" remote get-url --push --all "$n" 2>/dev/null)
EOF
  done
  i=${#RSC_DIR[@]}; RSC_DIR[i]=$1 RSC[i]=$RS
}

SL_LOADED= NSL=0
slug_hit() {  # slug_hit OWNER/REPO -> 0 and HIT_TOP if a remote of an allowlisted checkout is that repo
  local i s
  if [ -z "$SL_LOADED" ]; then
    SL_LOADED=1
    al_load
    for ((i = 0; i < NAL; i++)); do
      remote_slugs "${AL_TOP[i]}"
      for s in $RS; do SL[NSL]=$s SL_TOP[NSL]=${AL_TOP[i]}; NSL=$((NSL+1)); done
    done
  fi
  for ((i = 0; i < NSL; i++)); do
    [ "${SL[i]}" = "$1" ] && { HIT_TOP=${SL_TOP[i]}; return 0; }
  done
  return 1
}

unk() {  # unk TEXT -> UT: TEXT with each $name, ${...} and $1 replaced by UNK
  local b='\$\{[^{}]*\}' v='\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?!$-])'
  UT=$1
  while [[ $UT =~ $b ]] || [[ $UT =~ $v ]]; do
    UT=${UT%%"${BASH_REMATCH[0]}"*}$UNK${UT#*"${BASH_REMATCH[0]}"}
  done
}

# gh_repos -> GR: the GH_REPO values gh may see, one per line; GC: 1 if it may see none, and so use
# the repository of the current directory
gh_repos() {
  local re='(unset|-u|--unset)[^;&|'$NL']*GH_REPO|GH_REPO=(""|'"''"')?([[:space:];&|)]|$)'
  GC=0
  if [ -n "$SEG_GHREPO" ]; then GR=$SEG_GHREPO
  else
    GR=$GHREPO_EXP$NL$GHREPO_SURE
    [ -n "$GHREPO_SURE" ] || GC=1
  fi
  [[ $CMD =~ $re ]] && GC=1   # the script clears GH_REPO somewhere
}

# repo_hit TARGET -> 0 and HIT_TOP, HIT_WHAT if gh, told to act on TARGET, acts on an allowlisted
# repository; 2 if TARGET is text the parser cannot know. TARGET is a -R value or URL, or empty for
# gh's default: GH_REPO, else the repository of the current directory (allowlisted itself, or another
# clone whose remote is an allowlisted one). Every remote of an allowlisted checkout counts, forks
# included: refusing too much errs safe.
repo_hit() {
  local t=$1 s rc=1
  if [ -n "$t" ]; then
    case $t in *"$UNK"*|*'$'*) return 2 ;; esac
    slug "$t" && slug_hit "$SLUG" && { HIT_WHAT=$SLUG; return 0; }
    return 1
  fi
  gh_repos
  for t in $GR; do
    repo_hit "$t"
    case $? in 0) return 0 ;; 2) rc=2 ;; esac
  done
  [ $GC = 1 ] && repo_info "$CURDIR" || return $rc
  is_allowlisted "$RI_CDIR" && { HIT_TOP=$RI_TOP HIT_WHAT=$RI_TOP; return 0; }
  remote_slugs "$CURDIR"
  for s in $RS; do slug_hit "$s" && { HIT_WHAT=$s; return 0; }; done
  return $rc
}

# api_repo_hit OWNER REPO -> as repo_hit, for gh api's repos/OWNER/REPO, where either may be a
# placeholder ({owner}, :owner, {repo}, :repo) that gh fills from GH_REPO or the current directory
api_repo_hit() {
  local o=$1 r=$2 po=0 pr=0 s c t rc=1 all=
  case $o in '{owner}'|:owner) po=1 ;; esac
  case $r in '{repo}'|:repo) pr=1 ;; esac
  case $po$pr in
    00) repo_hit "$o/$r"; return ;;
    11) repo_hit ""; return ;;
  esac
  case $o$r in *"$UNK"*|*'$'*) return 2 ;; esac
  gh_repos
  for t in $GR; do
    case $t in *"$UNK"*|*'$'*) rc=2; continue ;; esac
    slug "$t" && all=$all$SLUG$NL
  done
  [ $GC = 1 ] && repo_info "$CURDIR" && { remote_slugs "$CURDIR"; all=$all$RS; }
  for c in $all; do
    if [ $po = 1 ]; then s=${c%%/*}/$r; else s=$o/${c#*/}; fi
    slug "$s" && slug_hit "$SLUG" && { HIT_WHAT=$SLUG; return 0; }
  done
  return $rc
}

# ---------------------------------------------------------------- rule 7 private
PRIV_LOADED= PRIV_PAT= R7_GITW=   # R7_GITW: a git command run earlier in this command that changes commits or branches
priv_load() {  # reads the private list once -> PRIV_PAT, one word or phrase per line; empty if none
  local line
  [ -n "$PRIV_LOADED" ] && return
  PRIV_LOADED=1
  [ -r "$PRIV_FILE" ] || return
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trim "$line"
    case $TRIM in ''|'#'*) continue ;; esac
    PRIV_PAT=$PRIV_PAT$TRIM$NL
  done < "$PRIV_FILE"
}
priv_hit() {  # priv_hit < TEXT -> 0 and PRIV_TERM, the first listed word or phrase it holds as whole words
  PRIV_TERM=$(grep -iowF -f <(printf '%s' "$PRIV_PAT") 2>/dev/null | head -n 1)
  [ -n "$PRIV_TERM" ]
}
priv_msg() {  # priv_msg WHAT WHERE -> rule 7
  deny 7 "$1 would publish '$PRIV_TERM' to $2, and that is on the user's private list ($PRIV_FILE); leave it out or describe it in general terms, or ask the user"
}
# A connector call names its remote directly. Never infer it from the session checkout.
if [ -n "$connector" ]; then
  if [ "$action" = update_ref ] && [ "$GH_FORCE" = true ]; then
    deny 5 "$TOOL with force can overwrite remote history; push without force"
    emit
  fi
  if slug "$GH_TARGET"; then
    # Loading remotes in slug_hit also sets SLUG.
    where="allowlisted repo $SLUG"
    slug_hit "$SLUG" || exit 0
  else
    al_load
    [ "$NAL" -gt 0 ] || exit 0
    where="an unknown repo while some are allowlisted"
  fi
  case $connector in
    merge) deny 1 "$TOOL would merge into $where; leave the merge to the user" ;;
    push) deny 2 "$TOOL would write directly to $where; use local git so branch, push consent and private words can be checked" ;;
    text)
      priv_load
      if [ -n "$PRIV_PAT" ] && printf '%s\n' "$GH_TEXT" | priv_hit; then
        deny 7 "$TOOL would publish a private term to $where; remove it before posting"
      fi ;;
  esac
  [ -n "$DENY_N" ] && emit
  exit 0
fi

# priv_target RC WHAT: rule 7 for a hit in text gh sends to the repository repo_hit (or api_repo_hit)
# answered RC for: an allowlisted one, or one it cannot name while any is allowlisted
priv_target() {
  case $1 in
    0) priv_msg "$2" "allowlisted (public) repo $HIT_WHAT" ;;
    2) al_load; [ $NAL -gt 0 ] && priv_msg "$2" "a repository the hook cannot name, while some are allowlisted (public)" ;;
  esac
}

# r7_unknown TEXT -> 0 if TEXT holds what the hook cannot know: a command substitution, or a variable
# the command assigns a value the hook cannot read ($B after B=$(cat f)); 2 instead, in the first pass,
# if the second pass, which reads variables, will run. Any other $NAME is taken as written.
r7_unknown() {
  local t=$1 n re='\$\{?([A-Za-z_][A-Za-z0-9_]*)'
  case $t in *"$UNK"*) return 0 ;; esac
  [[ $t =~ $re ]] || return 1
  if [ -z "$VPASS" ]; then
    [[ $CMD == *[A-Za-z0-9_]=*'$'* ]] && return 2
    return 1
  fi
  while [[ $t =~ $re ]]; do
    n=${BASH_REMATCH[1]}
    t=${t#*"${BASH_REMATCH[0]}"}
    case $VARS in *"$NL$n="*) var "$n" || return 0 ;; esac
  done
  return 1
}
# r7_rewritten WORD -> 0 if the file WORD names may be written by the same command: the command
# names it (its file name, or the variable WORD is) more than once. The hook reads files as they
# were before the command ran.
r7_rewritten() {
  local t=$1 k n rest
  case $t in
    '$'[A-Za-z_]*|'${'[A-Za-z_]*'}')   # count $NAME and ${NAME}
      k=${t#'$'}; k=${k#'{'}; k=${k%'}'}
      rest=${CMD//"\${$k}"/}; n=$(( (${#CMD} - ${#rest}) / (${#k} + 3) ))
      t=${rest//"\$$k"/}; n=$(( n + (${#rest} - ${#t}) / (${#k} + 1) )) ;;
    *) k=${t##*/}; [ -n "$k" ] || return 1; rest=${CMD//"$k"/}; n=$(( (${#CMD} - ${#rest}) / ${#k} )) ;;
  esac
  [ $n -ge 2 ]
}
# r7_stdin FD -> 0 and appends to txt what FD holds, if a heredoc or here-string gives it; marks unk
# if that text runs commands ($(...) or `...` in an unquoted heredoc) or names an unknown variable
r7_stdin() {
  local b=${IN[$1]}
  [ -n "$b" ] || return 1
  txt=$txt$b$NL
  if [ "${IQ[$1]}" != 1 ]; then
    case $b in *'$('*|*'`'*) unk=1 ;; esac
    r7_unknown "$b"; [ $? = 0 ] && unk=1
  fi
  return 0
}
# r7_file WORD -> appends to txt the file WORD names, or marks unk if the hook cannot read it as the
# command will find it; 2 if it waits for the second pass
r7_file() {
  local t=$1 rc
  if [ "$t" = - ]; then r7_stdin 0 || unk=1; return 0; fi
  if [ -z "$VPASS" ] && r7_rewritten "$t"; then unk=1; return 0; fi
  r7_unknown "$t"; rc=$?
  case $rc in 0) unk=1; return 0 ;; 2) return 2 ;; esac
  literal "$t" || { unk=1; return 0; }
  resolve "$EXP" "$CURDIR"
  if fdpath "$RES"; then r7_stdin "$FDN" || unk=1; return 0; fi
  if [ -f "$RES" ] && [ -r "$RES" ]; then txt=$txt$(head -c 1048576 "$RES" 2>/dev/null)$NL; else unk=1; fi
  return 0
}

# r7_gh ARGS... -> rule 7 on gh commands that post text: pr/issue create/edit/comment/close/reopen,
# pr review, repo edit, label create/edit, release create/edit/upload. Checked: the arguments (not the paths of body files),
# the heredoc or here-string on stdin where --body-file - reads it, and the file --body-file/--notes-file/-F
# names. Text the hook cannot know (a body from $(...) or a pipe, a file written in the same
# command) is refused for an allowlisted repository; a variable set to literal text is read in the
# second pass, where words arrive expanded, so the first pass leaves it to that pass.
r7_gh() {
  local t nx= tg= emp= cl k ch txt= f= rc unk=0 defer=0
  local u="^([Hh][Tt][Tt][Pp][Ss]?://[^/]+|[^/]*$UNK[^/]*)/([^/]+/[^/]+|[^/]*$UNK[^/]*)/(pull|issues)/[0-9$UNK]"
  priv_load
  [ -n "$PRIV_PAT" ] || return
  for t; do
    if [ "$nx" != F ]; then
      txt=$txt$t$NL
      r7_unknown "$t"; case $? in 0) unk=1 ;; 2) defer=1 ;; esac
    fi
    case $nx in
      R) tg=$tg$t$NL; [ -n "$t" ] || emp=1; nx=; continue ;;
      F) f=$f$t$NL; nx=; continue ;;
      x) nx=; continue ;;
    esac
    case $t in
      --repo=*) tg=$tg${t#--repo=}$NL; [ -n "${t#--repo=}" ] || emp=1 ;;
      --repo) nx=R ;;
      --body-file=*) f=$f${t#--body-file=}$NL ;;
      --notes-file=*) f=$f${t#--notes-file=}$NL ;;
      --body-file|--notes-file) nx=F ;;
      --body|--notes|--title|--comment|--description|--name) nx=x ;;
      --*) ;;
      -?*)
        cl=${t#-}; k=0
        while [ $k -lt ${#cl} ]; do
          ch=${cl:k:1}
          case $ch in
            R) t=${cl:k+1}; case $t in =) emp=1 ;; '') nx=R ;; *) tg=$tg${t#=}$NL ;; esac; break ;;
            F) t=${cl:k+1}; if [ -n "$t" ]; then f=$f${t#=}$NL; else nx=F; fi; break ;;
            b|t|n)
              # In -nTEXT or -tTITLE the flag would hide a whole word at the start.
              if [ $((k+1)) -eq ${#cl} ]; then nx=x
              elif [ "${NO[0]}" = release ]; then txt=$txt${cl:k+1}$NL
              fi
              break ;;
          esac
          k=$((k+1))
        done ;;
      *)
        unk "$t"
        [[ $UT =~ $u ]] && tg=$tg${BASH_REMATCH[2]}$NL ;;
    esac
  done
  # gh repo edit OWNER/REPO names its repository without -R
  if [ "${NO[0]}" = repo ]; then
    nonopt "-R --repo -d --description -h --homepage --default-branch --add-topic --remove-topic --visibility --template" "$@"
    [ -n "${NO[2]}" ] && tg=$tg${NO[2]}$NL
    NO=(repo edit)
  fi
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    r7_file "$t" || defer=1
  done <<EOF
$f
EOF
  # a variable the second pass may read: leave it all to that pass, unless already unreadable
  [ $defer = 1 ] && [ $unk = 0 ] && return
  # which repository: -R, a pull request or issue URL, else gh's default; an empty -R means the default
  rc=1
  case $tg in *[!$NL]*) ;; *) emp=1 ;; esac
  [ -n "$emp" ] && { repo_hit ""; rc=$?; }
  if [ $rc = 1 ]; then
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      repo_hit "$t"; rc=$?; [ $rc = 1 ] || break
    done <<EOF
$tg
EOF
  fi
  [ $rc = 1 ] && return
  [ $rc = 2 ] && [ -z "$VPASS" ] && [[ $CMD == *[A-Za-z0-9_]=*'$'* ]] && return   # -R "$R": the second pass reads it
  r7_post "$rc" "gh ${NO[0]} ${NO[1]}"
}

# r7_post RC WHAT -> rule 7 on txt and unk (the caller's), sent to the repository repo_hit answered RC for
r7_post() {
  priv_hit <<<"$txt" && { priv_target "$1" "$2"; return; }
  [ $unk = 1 ] && [ "$1" = 0 ] &&
    deny 7 "$2 posts text the hook cannot read (a body from \$(...), a pipe or a variable, or a file written in the same command) to allowlisted (public) repo $HIT_WHAT, while the user keeps a private list ($PRIV_FILE); write the text to a file in an earlier command and pass that path literally"
}

# r7_api RC -> rule 7 on what gh api sends (gh_api's txt: field values and the files they name, a
# heredoc for --input -; unk when one cannot be read) to the repository api_repo_hit answered RC for
r7_api() {
  [ "$1" = 1 ] && return
  priv_load
  [ -n "$PRIV_PAT" ] || return
  r7_unknown "$txt"; case $? in 0) unk=1 ;; 2) [ $unk = 1 ] || return ;; esac
  [ $unk = 0 ] && [ "$1" = 2 ] && [ -z "$VPASS" ] && [[ $CMD == *[A-Za-z0-9_]=*'$'* ]] && return
  r7_post "$1" "gh api"
}

# r7_push DIR -> rule 7 on what a push from allowlisted repo DIR sends (srcs, tg, n, all, dflag and
# rname from r12_push): the ref names, and the messages, added lines and added file paths of the
# commits not yet on the remote it pushes to. A refspec in a variable is left to the second pass;
# one from $(...) is taken as HEAD.
r7_push() {
  local d=$1 k s txt= nd=0 rem=--remotes ns=${#srcs[@]}
  local -a revs
  priv_load
  [ -n "$PRIV_PAT" ] || return
  [ $dflag = 1 ] && return
  if [ "$implicit_tags" = 1 ]; then
    deny 7 "git push --tags/--follow-tags can publish tags the private list check cannot see. Name tags explicitly and use --no-follow-tags if needed."
    return
  fi
  if [ -n "$R7_GITW" ]; then
    deny 7 "git push from allowlisted (public) repo $RI_TOP after git $R7_GITW in the same command: the hook reads what a push sends before the command runs, while the user keeps a private list ($PRIV_FILE); run the push as its own command"
    return
  fi
  for ((k = 0; k < ns; k++)); do
    s=${srcs[k]}
    [ -n "$s" ] || continue
    nd=1
    r7_unknown "$s"; case $? in 0) revs[${#revs[@]}]=HEAD; continue ;; 2) return ;; esac
    case $s in *'*'*) revs=(--branches); break ;; esac
    revs[${#revs[@]}]=$s
    txt=$txt$s$NL${tg[k]}$NL
  done
  [ $ns -gt 0 ] && [ $nd = 0 ] && [ $all = 0 ] && return   # every refspec deletes
  [ $all = 1 ] && revs=(--branches)
  [ ${#revs[@]} -gt 0 ] || { revs=(HEAD); txt=$txt$RI_BRANCH$NL; }
  s=${rname:-origin}
  git -C "$d" remote 2>/dev/null | grep -qxF -- "$s" && rem=--remotes=$s
  # git log peels tags to commits. Read the annotation directly as well.
  priv_hit < <({ printf '%s' "$txt"
    for s in "${revs[@]}"; do
      [[ $s == -* ]] && continue
      git -C "$d" cat-file tag "$s" 2>/dev/null
    done
    git -C "$d" log --format=%B "${revs[@]}" --not "$rem" 2>/dev/null
    git -C "$d" log --format= --name-only --diff-filter=AR "${revs[@]}" --not "$rem" 2>/dev/null
    git -C "$d" log -p -U0 --format= --no-ext-diff --no-color --src-prefix=a/ --dst-prefix=b/ \
      "${revs[@]}" --not "$rem" 2>/dev/null | grep -v -e '^+++ b/' -e '^+++ /dev/null' | grep '^+'; } |
    head -c 33554432) || return
  priv_msg "git push" "allowlisted (public) repo $RI_TOP, in a ref name, tag annotation or commit not yet on that remote (amend it before pushing)"
}

is_cloud() {
  [ -n "$CLAUDE_CODE_REMOTE" ] || [ -n "$CLAUDE_CODE_CLOUD_SESSION_ID" ] || [ "$GIT_POLICY_CLOUD" = 1 ]
}

# ---------------------------------------------------------------- git rules
r3_add() {
  local t dd=0
  for t in "$@"; do
    if [ $dd = 1 ]; then
      case $t in .|./|:/) deny 3 "git add $t stages everything; add specific paths"; return ;; esac
      continue
    fi
    case $t in
      --) dd=1 ;;
      -A|--all|--no-ignore-removal) deny 3 "git add $t stages everything; add specific paths"; return ;;
      --*) ;;
      -*A*) deny 3 "git add $t stages everything; add specific paths"; return ;;
      .|./|:/) deny 3 "git add $t stages everything; add specific paths"; return ;;
    esac
  done
}

r3_commit() {
  local t skip=0 cl ch k
  for t in "$@"; do
    if [ $skip = 1 ]; then skip=0; continue; fi
    case $t in
      --) return ;;
      --all) deny 3 "git commit --all commits every tracked change; stage specific paths and commit without it"; return ;;
      --message|--file|--reuse-message|--reedit-message|--fixup|--squash|--author|--date|--trailer|--template|--cleanup|--pathspec-from-file) skip=1 ;;
      --*) ;;
      -?*)
        cl=${t#-}; k=0
        while [ $k -lt ${#cl} ]; do
          ch=${cl:k:1}
          case $ch in
            a) deny 3 "git commit $t commits every tracked change; stage specific paths and commit without -a"; return ;;
            m|F|C|c|t) [ $((k+1)) -eq ${#cl} ] && skip=1; break ;;
            u|S) break ;;
            [A-Za-z]) ;;
            *) break ;;
          esac
          k=$((k+1))
        done ;;
    esac
  done
}

r1_commit() {  # r1_commit DIR
  repo_info "$1" || return
  [ -n "$RI_BRANCH" ] || return
  is_default "$RI_BRANCH" || return
  is_allowlisted "$RI_CDIR" || return
  deny 1 "git commit on '$RI_BRANCH', the default branch of allowlisted repo $RI_TOP; commit on a feature branch instead"
}

dirty() {  # dirty DIR -> 0 if tracked files have staged or unstaged changes
  local s
  s=$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null) || return 1
  [ -n "$s" ]
}

tag_ci() {  # tag_ci TOP -> 0 if a GitHub workflow there runs on tag pushes
  local f
  set +f
  for f in "$1"/.github/workflows/*.yml "$1"/.github/workflows/*.yaml; do
    if [ -f "$f" ] && grep -qE '^[[:space:]]*tags(-ignore)?:' "$f"; then set -f; return 0; fi
  done
  set -f
  return 1
}

is_rev() { git -C "$1" rev-parse -q --verify "$2^{commit}" >/dev/null 2>&1; }

# merged_remote DIR REMOTE BRANCH -> 0 if REMOTE's BRANCH, as it is on the remote now (ls-remote,
# not the possibly stale tracking ref), is in the history of REMOTE's default branch as last
# fetched: deleting it loses nothing. Not the default branch itself; squash or rebase merges
# leave the branch's commits out of that history, so those still count as unmerged.
# A pull request merged at that tip also counts (pr_merged).
merged_remote() {
  local d=$1 r=$2 b=$3 def sha
  case $r$b in *"$UNK"*|*'*'*) return 1 ;; esac
  case $r in ''|-*) return 1 ;; esac
  case $b in ''|-*|refs/*) return 1 ;; esac
  def=$(git -C "$d" symbolic-ref -q "refs/remotes/$r/HEAD" 2>/dev/null) || return 1
  [ "$def" = "refs/remotes/$r/$b" ] && return 1
  sha=$(git -C "$d" ls-remote --heads "$r" "refs/heads/$b" 2>/dev/null) || return 1
  case $sha in *"$NL"*) return 1 ;; esac
  sha=${sha%%[[:space:]]*}
  [ -n "$sha" ] || return 1
  git -C "$d" merge-base --is-ancestor "$sha" "$def" 2>/dev/null && return 0
  pr_merged "$d" "$b" "$sha" "${def#refs/remotes/$r/}"
}

# tip_is_current -> 0 if the tip in_default and pr_merged read is the one git will act on: the first
# git or gh command of the tool call (an earlier one may move the branch), no other repository or
# directory named (--git-dir, --work-tree, GIT_DIR and the like, env -C, sudo -D), and no direct
# write to refs.
tip_is_current() {
  [ "$GITCMDS" = 1 ] && [ -z "$OTHERDIR" ] || return 1
  case $CMD$PATCH in
    *--git-dir*|*--work-tree*|*GIT_DIR*|*GIT_WORK_TREE*|*GIT_COMMON_DIR*|*GIT_INDEX_FILE*|*GIT_OBJECT_DIRECTORY*|*GIT_NAMESPACE*) return 1 ;;
    *.git/refs*|*.git/packed-refs*|*update-ref*) return 1 ;;
  esac
  return 0
}

# in_default DIR SHA -> 0 if SHA is in the history of a default branch (RI_DEFS), local or origin's,
# so deleting a branch at SHA loses nothing (git branch -d also refuses when the branch's upstream is
# stale). First git or gh command of the tool call only, like pr_merged.
in_default() {
  local d=$1 sha=$2 b
  tip_is_current || return 1
  for b in $RI_DEFS; do
    for b in "refs/heads/$b" "refs/remotes/origin/$b"; do
      is_rev "$d" "$b" && git -C "$d" merge-base --is-ancestor "$sha" "$b" 2>/dev/null && return 0
    done
  done
  return 1
}

# pr_merged DIR BRANCH SHA DEFAULTS -> 0 if gh, asked from DIR, knows a merged pull request from
# BRANCH into one of DEFAULTS whose head was SHA: whatever the merge method, everything up to SHA
# is in the default branch. Anything gh cannot answer counts as not merged.
# Only when the tip it checks is the one git will act on: the first git or gh command of the tool
# call (an earlier one may move the branch first) and no other repository named (--git-dir,
# --work-tree, GIT_DIR and the like, anywhere in the command). gh gets GH_SECS seconds.
pr_merged() {
  local d=$1 b=$2 sha=$3 defs=$4 out base
  tip_is_current || return 1
  case $b$sha in *"$UNK"*) return 1 ;; esac
  case $b in ''|-*|refs/*) return 1 ;; esac
  case $sha in *[!0-9a-f]*|'') return 1 ;; esac
  command -v "$GH" >/dev/null 2>&1 && command -v perl >/dev/null 2>&1 || return 1
  out=$(cd "$d" 2>/dev/null && perl -e 'alarm shift; exec @ARGV or exit 127' "$GH_SECS" "$GH" pr list --head "$b" --state merged \
    --limit 100 --json headRefOid,baseRefName --jq '.[] | "\(.headRefOid) \(.baseRefName)"' 2>/dev/null) || return 1
  for base in $defs; do
    case "$NL$out$NL" in *"$NL$sha $base$NL"*) return 0 ;; esac
  done
  return 1
}

r12_push() {  # r12_push DIR ARGS... (rules 1, 2, 5, 7 and release warning)
  local d=$1 t skip=0 dd=0 remote=0 all=0 force=0 lease=0 del=0 dflag=0 tags=0 implicit_tags=0 src dst hit= n=0 main= cl k rname=
  shift
  repo_info "$d" || return
  local -a tg srcs
  local follow tag_arg=0
  follow=$(git -C "$d" "${follow_config[@]}" config --bool --get push.followTags 2>/dev/null)
  # git takes any unambiguous prefix of a long option (--del, --force-with-l=, --pru), so match the
  # shortest unambiguous prefix; --no-delete turns --delete back off. Words after -- are still the
  # remote and refspecs.
  for t in "$@"; do
    if [ $skip = 1 ]; then skip=0; continue; fi
    if [ $dd = 0 ]; then
      case $t in
        --) dd=1; continue ;;
        --rep=*|--repo=*) remote=1; continue ;;
        --rep|--repo) remote=1; skip=1; continue ;;
        --pu=*|--pus*=*|--rece*=*|--recu*=*|--e=*|--ex*=*) continue ;;
        -o|--pu|--pus*|--rece*|--recu*|--e|--ex*) skip=1; continue ;;
        --al|--all|--b|--b[r]*) all=1; continue ;;
        --m|--m[i]*) all=1; force=1; continue ;;
        --force-w*=?*:*) lease=1; continue ;;  # explicit expected value: allowed below on a push that only deletes
        --force|--force-w*|--pru*) force=1; continue ;;
        --de|--del*) dflag=1; continue ;;
        --no-de|--no-del*) dflag=0; continue ;;
        --ta|--tag*) implicit_tags=1; continue ;;
        --fol*) follow=true; continue ;;
        --no-fol*) follow=false; continue ;;
        --*) continue ;;
        -?*)
          cl=${t#-}; k=0
          while [ $k -lt ${#cl} ]; do
            case ${cl:k:1} in
              f) force=1 ;;
              d) dflag=1 ;;
              o) [ $((k+1)) -eq ${#cl} ] && skip=1; break ;;
            esac
            k=$((k+1))
          done
          continue ;;
      esac
    fi
    if [ $remote = 0 ]; then remote=1 rname=$t; continue; fi
    if [ $tag_arg = 1 ]; then
      t=refs/tags/$t; tag_arg=0
    elif [ "$t" = tag ]; then
      tag_arg=1; continue
    fi
    case $t in +*) force=1 ;; esac
    case $t in :|+:) all=1; continue ;; esac  # every matching branch, the default branch among them
    src=${t#+} dst=${t#+}
    case $dst in
      *:*)
        src=${dst%%:*}
        [ -n "${dst#*:}" ] && dst=${dst#*:} || dst=${dst%%:*} ;;
    esac
    case $src$dst in *refs/tags/*) tags=1 ;; esac
    srcs[n]=$src
    dst=${dst#refs/heads/}; dst=${dst#heads/}  # git resolves heads/main to refs/heads/main
    case $dst in HEAD|@) dst=$RI_BRANCH ;; esac
    tg[n]=$dst; n=$((n+1))
  done
  [ "$follow" = true ] && implicit_tags=1
  [ $implicit_tags = 1 ] && tags=1
  # deleting: --delete as it stands after the last --delete/--no-delete, or any :dst refspec
  del=$dflag
  for ((k = 0; k < n; k++)); do [ -n "${srcs[k]}" ] || [ -z "${tg[k]}" ] || del=1; done
  # a lease with an explicit expected value only narrows a push whose every refspec deletes
  if [ $lease = 1 ]; then
    [ $del = 1 ] && [ $n -gt 0 ] || force=1
    for ((k = 0; k < n; k++)); do [ $dflag = 1 ] || [ -z "${srcs[k]}" ] || force=1; done
  fi
  [ $force = 1 ] && deny 5 "git push with --force/--force-with-lease/+refspec/--mirror/--prune overwrites or removes remote history (--force-with-lease=<ref>:<sha> is allowed only on a push that only deletes); ask the user"
  if [ $del = 1 ]; then
    [ $n = 0 ] && deny 5 "git push --delete/:ref deletes a remote ref; ask the user"
    for ((k = 0; k < n; k++)); do
      [ $dflag = 1 ] || [ -z "${srcs[k]}" ] || continue
      merged_remote "$d" "$rname" "${tg[k]}" && continue
      deny 5 "git push --delete/:ref deletes remote ref '${tg[k]}', which is not merged into ${rname:-the remote}'s default branch (if it was just merged, git fetch first; after a squash or rebase merge it is allowed once gh shows a pull request into the default branch merged at that tip, run as its own command); ask the user"
      break
    done
  fi
  if tag_ci "$RI_TOP"; then
    for t in "${srcs[@]}"; do
      case $t in ''|*:*|refs/*) continue ;; esac
      git -C "$d" show-ref -q --verify "refs/tags/$t" 2>/dev/null &&
        ! git -C "$d" show-ref -q --verify "refs/heads/$t" 2>/dev/null && tags=1
    done
    [ $tags = 1 ] && RELEASE_WARNING=1
  fi
  if [ $n = 0 ] && [ -n "$RI_BRANCH" ]; then tg[0]=$RI_BRANCH; n=1; fi
  for t in "${tg[@]}"; do
    case $t in *'*'*) hit=$t; break ;; esac
    is_default "$t" && { hit=$t; break; }
  done
  is_allowlisted "$RI_CDIR" || return
  r7_push "$d"
  [ $all = 1 ] && deny 1 "git push --all/--mirror in allowlisted repo $RI_TOP would include its default branch ($RI_DEFS)"
  case $hit in
    *'*'*) deny 1 "git push with wildcard refspec '$hit' in allowlisted repo $RI_TOP: wildcards are not checked against its default branch ($RI_DEFS); name the branches to push instead" ;;
    ?*) deny 1 "git push targets '$hit', the default branch of allowlisted repo $RI_TOP; push a feature branch instead" ;;
  esac
  [ "$AL_PUSHOK" = 1 ] && return
  if is_cloud && [ $all = 0 ] && [ -z "$hit" ]; then return; fi
  deny 2 "git push from allowlisted (public) repo $RI_TOP needs the user's consent: a push flag on its line in $REPOS_FILE, which only the user adds (cloud sessions may push non-default branches without it)"
}

# ---- variables: known are those set to literal text
NAMEQ='^[A-Za-z_][A-Za-z0-9_]*='
var() {  # var NAME -> VAL; 1 if its value is not known
  case $VARS in
    *"$NL$1="*) VAL=${VARS#*"$NL$1="}; VAL=${VAL%%"$NL"*} ;;
    *) VAL=; [ "$1" = HOME ] && VAL=$HOME ;;
  esac
  [ -n "$VAL" ]
}
expand() {  # expand TEXT -> EXP: $NAME and ${NAME} replaced where the value is known
  local s=$1 n k
  EXP=
  while case $s in *'$'*) ;; *) false ;; esac; do
    n=${s%%'$'*}; EXP=$EXP$n; k=$((${#n} + 1)); s=${s:k}   # by length: ${s#*'$'} is slow on long text
    case $s in
      '{'*'}'*) n=${s:1}; n=${n%%'}'*}; k=$((${#n} + 2)) ;;
      *) n=${s%%[!A-Za-z0-9_]*}; k=${#n} ;;
    esac
    case $n in ''|[0-9]*|*[!A-Za-z0-9_]*) EXP=$EXP'$'; continue ;; esac
    if var "$n"; then EXP=$EXP$VAL s=${s:k}; else EXP=$EXP'$'; fi
  done
  EXP=$EXP$s
}
literal() {  # literal TEXT -> EXP: the value that an assignment of TEXT gives; 1, and empty, if not known
  expand "$1"
  case $EXP in '~'|'~/'*) var HOME && EXP=$VAL${EXP:1} ;; esac
  case $EXP in *'$'*|*"$UNK"*|*"$NL"*) EXP= ;; esac
  [ ${#EXP} -le 4096 ] || EXP=
  [ -n "$EXP" ]
}

# ---- discarding files that are committed as they stand
# committed TOP MODE OID PATH -> 0 if a commit on a local branch has this blob with this mode at PATH.
# The latest commit that added or removed the blob there decides. Git gets 10 seconds.
committed() {
  local top=$1 want=$2\ $3 path=$4 out m1 m2 o1 o2 rest
  command -v perl >/dev/null 2>&1 || return 1
  out=$(GIT_NO_LAZY_FETCH=1 perl -e 'alarm shift; exec @ARGV or exit 127' 10 git -C "$top" --literal-pathspecs \
    -c core.quotePath=false -c log.showRoot=true -c log.showSignature=false -c log.follow=false \
    log --branches -1 --full-history -m --no-ext-diff --no-renames --no-color --raw --no-abbrev --format= \
    --find-object="$3" -- "$path" 2>/dev/null) || return 1
  while IFS=' ' read -r m1 m2 o1 o2 rest; do
    [ "${rest#*$'\t'}" = "$path" ] || continue
    [ "$m1 $o1" = ":$want" ] || [ "$m2 $o2" = "$want" ] && return 0
  done <<EOF
$out
EOF
  return 1
}

# files_committed checkout|restore DIR ARGS... -> 0 if git SUB ARGS, run in DIR, only discards named files,
# each committed as it stands: the bytes and mode in the working tree, and those in the index if staged, are
# in a commit on a local branch at the same path. A folder, a pattern, a symlink, a deleted file or an
# option not listed here: 1. LOST: the file that is in the way, if it is one.
files_committed() {
  local sub=$1 d=$2 t dd=0 n=0 f out idx full wt fm oid top t0=$SECONDS
  local -a nf
  shift 2
  for t; do
    if [ $dd = 0 ]; then
      case $sub:$t in
        *:--) dd=1; continue ;;
        *:-q|*:--quiet|restore:-S|restore:-W|restore:-SW|restore:-WS|restore:--staged|restore:--worktree) continue ;;
        *:-*|checkout:*) return 1 ;;   # without --, git checkout may take the word for a branch
      esac
    fi
    case $t in ''|:*|'~'*|*'*'*|*'?'*|*'['*|*\\*|*"$NL"*) return 1 ;; esac
    nf[n]=$t; n=$((n+1))
  done
  [ $n -gt 0 ] || return 1
  top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] || return 1
  fm=$(git -C "$d" config --type=bool core.fileMode 2>/dev/null)
  for t in "${nf[@]}"; do
    LOST=$t
    [ $((SECONDS - t0)) -lt 20 ] || return 1
    case $t in /*) f=$t ;; *) f=$d/$t ;; esac
    # the one index entry that git finds for this path must be this file: "MODE OID 0<TAB>PATH"
    out=$(git -C "$d" --literal-pathspecs -c core.quotePath=false ls-files -s --full-name -- "$t" 2>/dev/null) || return 1
    case $out in *"$NL"*) return 1 ;; '100'*' 0'$'\t'*) ;; *) return 1 ;; esac
    full=${out#*$'\t'} idx=${out%%' 0'$'\t'*}
    [ "$f" -ef "$top/$full" ] && [ -f "$top/$full" ] || return 1
    f=$full   # git replaces a symlink on the way to the file by a folder
    while [ ! -L "$top/$f" ]; do case $f in */*) f=${f%/*} ;; *) f=; break ;; esac; done
    [ -z "$f" ] || return 1
    f=$top/$full
    oid=$(git -C "$d" hash-object --stdin < "$f" 2>/dev/null) || return 1   # the bytes as they are, no filters
    wt=${idx%% *}
    [ "$fm" = false ] || { if [ -x "$f" ]; then wt=100755; else wt=100644; fi; }
    wt="$wt $oid"
    out=$(git -C "$top" --literal-pathspecs -c core.quotePath=false ls-tree HEAD -- "$full" 2>/dev/null) || return 1
    if [ "$out" != "${idx/ / blob }"$'\t'"$full" ]; then   # staged
      committed "$top" "${idx%% *}" "${idx#* }" "$full" || return 1
    fi
    [ "$wt" = "$idx" ] || committed "$top" "${wt%% *}" "$oid" "$full" || return 1
  done
  LOST=
}

goes_to() {  # goes_to PATH DIR -> RES, if it is a folder and what PATH is also when symlinks are followed before ..
  local p=$1
  resolve "$p" "$2"
  [ -d "$RES" ] && [ -x "$RES" ] || return 1
  case $p in *..*) case $p in /*) ;; '~'*) return 1 ;; *) p=$2/$p ;; esac; [ "$p" -ef "$RES" ] ;; esac
}

# safe_discard -> 0 if every file that the tool call discards by name is committed as it stands, and the
# call is simple enough to be sure that git will find what is checked here. It is a list of what is named
# below, each certain to run where it seems to; whatever is not named is refused.
# It judges the whole call, once, whichever of its commands asks. LOST: see files_committed.
SAFE= LOST=
safe_discard() {
  [ -n "$SAFE" ] || { SAFE=0; simple_discard && SAFE=1; }
  [ "$SAFE" = 1 ]
}
simple_discard() {
  local c=$CMD i k s=0 e=$NS0 t ql=$QL0 qu=$QU0 dir=$BASE gd nw red op prev=set changed= VARS=$NL
  local -a w
  # Codex: the call is bash -lc '...'. A $ that the shell before it expands is not in the script that bash gets
  if [ "$NS0" = 1 ] && [ "$NT0" = 3 ] && [ "$QU0$QD0" = 00 ]; then
    case ${T[0]##*/}:${T[1]} in
      bash:-c|bash:-lc|sh:-c|sh:-lc|zsh:-c|zsh:-lc) c=${T[2]} s=$NS; tokenize "$c" || return 1; e=$NS ql=$QL qu=$QU ;;
    esac
  fi
  [ "$ql" = 0 ] || return 1
  [ ${#c} -le 8192 ] || return 1
  # no subshell, substitution, group, function or input redirection; braces only as ${NAME}
  while [[ $c =~ \$\{[A-Za-z_][A-Za-z0-9_]*\} ]]; do c=${c/"${BASH_REMATCH[0]}"/}; done
  case $c in *[\(\)\{\}\<\`]*) return 1 ;; esac
  # no NAME= with a quote in it: that is a command, not an assignment
  [[ $c =~ [\"\'\\][A-Za-z0-9_]*= ]] && return 1
  for ((i = s; i < e; i++)); do
    op=${SO[i]}
    case $op in '||'|'&') return 1 ;; esac
    w=() nw=0 red=
    for ((k = SS[i]; k < SE[i]; k++)); do
      t=${T[k]}
      case $t in
        "$OPC"*)
          k=$((k+1)) red=1
          case ${t#"$OPC"}:${T[k]} in '>:/dev/null'|'>>:/dev/null'|'&>:/dev/null'|'>&:'[12]|[12]'>&:'[12]) continue ;; esac
          return 1 ;;
      esac
      w[nw]=$t; nw=$((nw+1))
    done
    [ $nw -gt 0 ] || return 1
    if [[ ${w[0]} =~ $NAMEQ ]] || [ "${w[0]}" = cd ]; then
      # certain to run, in this shell, and to succeed: after ; or after && and only such commands
      [ -z "$red" ] && [ "${SO[i+1]}" != '|' ] || return 1
      case $op:$prev in :*|'&&:set') prev=set ;; *) return 1 ;; esac
    fi
    if [[ ${w[0]} =~ $NAMEQ ]]; then
      for t in "${w[@]}"; do
        [[ $t =~ $NAMEQ ]] && literal "${t#*=}" || return 1
        case ${t%%=*} in   # what git or the shell itself uses, or the shell does not keep as set
          HOME|PATH|IFS|CDPATH|PWD|OLDPWD|ENV|BASH*|GIT_*|LD_*|DYLD_*|XDG_*|_) return 1 ;;
          GROUPS|SECONDS|*RANDOM|LINENO|EPOCH*|FUNCNAME|DIRSTACK|*UID|*GID|PPID|USERNAME|HIST*|COMP_*|OPT*|REPLY|SHLVL) return 1 ;;
          path|cdpath|fpath|argv|status|pipestatus|options|commands|aliases|functions) return 1 ;;   # zsh
        esac
        VARS=$NL${t%%=*}=$EXP$VARS
        # outside quotes, the shell splits the value and takes it for a pattern
        case $qu:$EXP in 1:*[!A-Za-z0-9_./+,:@%=-]*) return 1 ;; esac
      done
      continue
    fi
    case $qu:$HOME in 1:*[!A-Za-z0-9_./+,:@%=-]*) return 1 ;; esac
    for ((k = 0; k < nw; k++)); do
      expand "${w[k]}"; w[k]=$EXP
      case $EXP in *'$'*|*"$UNK"*) return 1 ;; esac
    done
    case ${w[0]} in
      cd)
        [ $nw = 2 ] || return 1
        case ${w[1]} in ''|-*) return 1 ;; /*|'~'|'~/'*) ;; *) [ -z "$CDPATH" ] || return 1 ;; esac
        goes_to "${w[1]}" "$dir" || return 1
        dir=$RES; continue ;;
      true|echo|test|'['|cat|ls|pwd|cmp|diff|grep|head|tail|wc) ;;
      rm) changed=1 ;;
      git)
        gd=$dir k=1
        while :; do
          case ${w[k]} in
            -C) [ -n "${w[k+1]}" ] && goes_to "${w[k+1]}" "$gd" || return 1; gd=$RES k=$((k+2)) ;;
            --no-pager) k=$((k+1)) ;;
            *) break ;;
          esac
        done
        case ${w[k]} in
          diff|status|log|show|rev-parse|merge-base|ls-files)
            for t in "${w[@]:k+1}"; do case $t in --ou*) return 1 ;; esac; done ;;   # --output=FILE
          checkout|restore)
            [ -z "$changed" ] && files_committed "${w[k]}" "$gd" "${w[@]:k+1}" || return 1 ;;
          merge)
            [ "${w[k+1]}" = --ff-only ] || return 1
            for t in "${w[@]:k+2}"; do case $t in -q|[!-]*) ;; *) return 1 ;; esac; done
            changed=1 ;;
          *) return 1 ;;
        esac ;;
      *) return 1 ;;
    esac
    prev=other
  done
}
ONCE="Discarding files by name (git -C /full/path checkout -- <file>..., or git restore <file>...) is allowed, as a command of its own, once each file as it stands is committed on a local branch"

r5_local() {  # r5_local SUB DIR ARGS... -> rules 5 and 6 on non-push git subcommands
  local sub=$1 d=$2 t f=0 dd=0 st=0 wt=0 rev=0
  shift 2
  case $sub in
    filter-branch|filter-repo) deny 5 "git $sub rewrites history wholesale; ask the user" ;;
    stash) case $1 in drop|clear) deny 5 "git stash $1 discards stashed work; ask the user" ;; esac ;;
    reflog) case $1 in expire|delete) deny 5 "git reflog $1 removes the log used to recover lost commits; ask the user" ;; esac ;;
    gc) for t; do case $t in --prune=now|--prune=all) deny 5 "git gc $t drops unreachable commits immediately; ask the user" ;; esac; done ;;
    remote) case $1 in add|set-url) deny 6 "git remote $1 sets a new push destination, which can widen who sees this repo; ask the user" ;; esac ;;
    worktree)
      [ "$1" = remove ] || return
      shift
      local nf=0 wp= out
      for t; do case $t in -f|--force) nf=$((nf+1)) ;; -*) ;; *) wp=$t ;; esac; done
      [ $nf = 0 ] && return
      [ $nf -ge 2 ] && { deny 5 "git worktree remove -f -f also removes a locked worktree; ask the user"; return; }
      # One --force is needed for any worktree with submodules; allow it when nothing would be lost.
      case $wp in '') ;; /*) ;; *) wp=$d/$wp ;; esac
      [ -n "$wp" ] && out=$(git -C "$wp" status --porcelain --ignore-submodules=none 2>/dev/null) && [ -z "$out" ] && return
      deny 5 "git worktree remove --force would discard uncommitted or untracked files in ${wp:-that worktree}; ask the user" ;;
    clean)
      for t; do case $t in --dry-run) return ;; --*) ;; -*n*) return ;; esac; done
      for t; do case $t in --force) f=1 ;; --*) ;; -*f*) f=1 ;; esac; done
      [ $f = 1 ] && deny 5 "git clean -f deletes untracked files, which git cannot restore; ask the user" ;;
    branch)
      local rr=0 sha nb=0 dd2=0 cl k
      local -a nm
      # git takes any unambiguous abbreviation of a long option, and clusters short ones
      for t; do
        if [ $dd2 = 1 ]; then nm[nb]=$t; nb=$((nb+1)); continue; fi
        case $t in
          --) dd2=1 ;;
          --de*) dd=1 ;;
          --form*) ;;
          --fo*) f=1 ;;
          --rem*) rr=1 ;;
          --*) ;;
          -?*)
            cl=${t#-}; k=0
            while [ $k -lt ${#cl} ]; do
              case ${cl:k:1} in d) dd=1 ;; D) dd=1 f=1 ;; f) f=1 ;; r) rr=1 ;; esac
              k=$((k+1))
            done ;;
          *) nm[nb]=$t; nb=$((nb+1)) ;;
        esac
      done
      [ $dd = 1 ] && [ $f = 1 ] || return
      if [ $rr = 0 ] && [ $nb -gt 0 ]; then
        for t in "${nm[@]}"; do
          case $t in *"$UNK"*|-*|refs/*) sha= ;;
            *) sha=$(git -C "$d" rev-parse -q --verify "refs/heads/$t^{commit}" 2>/dev/null) ;; esac
          [ -n "$sha" ] && { { ! is_default "$t" && in_default "$d" "$sha"; } || pr_merged "$d" "$t" "$sha" "$RI_DEFS"; } || { nb=0; break; }
        done
        [ $nb -gt 0 ] && return
      fi
      deny 5 "git branch -D deletes a branch even if unmerged; use -d, which refuses unless it is merged. -D is allowed, run as its own command, once the tip is in the default branch or gh shows a pull request into the default branch merged at the branch's current tip; otherwise ask the user" ;;
    reset)
      for t; do
        [ "$t" = --hard ] && dirty "$d" &&
          deny 5 "git reset --hard would discard uncommitted changes in $d; commit or stash them first, or ask the user"
      done ;;
    switch)
      for t; do
        case $t in -f|--force|--discard-changes)
          dirty "$d" && deny 5 "git switch $t would discard uncommitted changes in $d; commit or stash them first, or ask the user"
          return ;;
        esac
      done ;;
    checkout)
      dirty "$d" || return
      for t; do
        if [ $dd = 1 ]; then f=1; break; fi
        case $t in
          --) dd=1 ;;
          -b|-B|--orphan|-p|--patch) return ;;
          -f|--force|.|./|:/) f=1; break ;;
          -*) ;;
          *) if [ $rev = 0 ] && is_rev "$d" "$t"; then rev=1; else f=1; break; fi ;;
        esac
      done
      [ $f = 1 ] || return
      safe_discard && return
      deny 5 "git checkout of paths or with -f would discard uncommitted changes in $d${LOST:+ ($LOST is not committed as it stands)}; use git switch for branches, commit or stash first, or ask the user. $ONCE" ;;
    restore)
      dirty "$d" || return
      for t; do
        case $t in
          --staged) st=1 ;; --worktree) wt=1 ;; -p|--patch) return ;;
          --*) ;; -*) case $t in *S*) st=1 ;; esac; case $t in *W*) wt=1 ;; esac ;;
        esac
      done
      [ $st = 1 ] && [ $wt = 0 ] && return
      safe_discard && return
      deny 5 "git restore of the working tree would discard uncommitted changes in $d${LOST:+ ($LOST is not committed as it stands)}; commit or stash first, or ask the user. $ONCE" ;;
  esac
}

do_gh() {  # do_gh ARGS... -> rules 1, 6, 7 and release warning
  GITCMDS=$((GITCMDS + 1))
  local t
  nonopt "-R --repo" "$@"
  case ${NO[0]}:${NO[1]} in
    repo:delete|repo:rename) deny 6 "gh repo ${NO[1]} cannot be cleanly undone (links and clones break); ask the user" ;;
    repo:edit)
      for t; do case $t in --visibility|--visibility=*) deny 6 "gh repo edit --visibility changes who can see the repo; ask the user" ;; esac; done
      r7_gh "$@" ;;
    repo:create)
      for t; do case $t in --public) deny 6 "gh repo create --public publishes the repo; ask the user" ;; esac; done ;;
    release:delete|release:delete-asset)
      deny 6 "gh release ${NO[1]} deletes a release or asset. Only the user can run this command." ;;
    release:create|release:edit|release:upload)
      if [ "${NO[1]}" = upload ]; then
        for t; do
          case $t in
            --) break ;;
            --clobber=false|--clobber=False|--clobber=FALSE|--clobber=0|--clobber=f|--clobber=F) ;;
            --clobber|--clobber=*) deny 6 "gh release upload --clobber deletes the old asset before the upload succeeds. Upload under a new name." clobber ;;
          esac
        done
      fi
      RELEASE_WARNING=1
      r7_gh "$@" ;;
    workflow:run) RELEASE_WARNING=1 ;;
    pr:merge) gh_merge "$@" ;;
    pr:create|pr:edit|pr:comment|pr:review|pr:close|pr:reopen|issue:create|issue:edit|issue:comment|issue:close|issue:reopen|label:create|label:edit) r7_gh "$@" ;;
    api:*) gh_api "${@:2}" ;;
  esac
}

# merge_unknown WHAT -> rule 1 when gh merges into a repository the hook cannot name, while any is allowlisted
merge_unknown() {
  al_load
  [ $NAL -gt 0 ] && deny 1 "$1 merges a pull request or branch, and the hook cannot tell into which repository, so it is refused while any repository is allowlisted; name the repository literally (gh pr merge -R owner/repo) or ask the user"
}

# gh_merge ARGS... -> rule 1 on gh pr merge (--auto included) into an allowlisted repository,
# whichever way gh is pointed at it: -R/--repo (also bundled, -sR x), a pull request URL, GH_REPO
# or the current directory. --disable-auto only cancels a merge.
gh_merge() {
  local t nx= tg= emp= cl k ch rc
  # a pull request URL, of which the host, owner/repo or number may be unknown: group 2 is owner/repo
  local u="^([Hh][Tt][Tt][Pp][Ss]?://[^/]+|[^/]*$UNK[^/]*)/([^/]+/[^/]+|[^/]*$UNK[^/]*)/pull/[0-9$UNK]" v="^([Hh][Tt][Tt][Pp][Ss]?://)?$UNK/pull/[0-9$UNK]"
  for t; do
    case $nx in
      R) tg=$tg$t$NL; [ -n "$t" ] || emp=1; nx=; continue ;;
      x) nx=; continue ;;
    esac
    case $t in
      --disable-auto) return ;;
      --repo=*) tg=$tg${t#--repo=}$NL; [ -n "${t#--repo=}" ] || emp=1 ;;
      --repo) nx=R ;;
      --body|--subject|--author-email|--match-head-commit|--body-file) nx=x ;;
      --*) ;;
      -?*)
        cl=${t#-}; k=0
        while [ $k -lt ${#cl} ]; do
          ch=${cl:k:1}
          case $ch in
            R) t=${cl:k+1}; case $t in =) emp=1 ;; '') nx=R ;; *) tg=$tg${t#=}$NL ;; esac; break ;;
            A|b|F|t) [ $((k+1)) -eq ${#cl} ] && nx=x; break ;;
          esac
          k=$((k+1))
        done ;;
      *)
        unk "$t"
        if [[ $UT =~ $u ]]; then tg=$tg${BASH_REMATCH[2]}$NL
        elif [[ $UT =~ $v ]]; then tg=$tg$UNK$NL
        fi ;;
    esac
  done
  # an empty -R means gh's default, like none
  rc=1
  case $tg in *[!$NL]*) ;; *) emp=1 ;; esac
  [ -n "$emp" ] && { repo_hit ""; rc=$?; }
  if [ $rc = 1 ]; then
    local IFS=$NL
    for t in $tg; do repo_hit "$t"; rc=$?; [ $rc = 1 ] || break; done
  fi
  case $rc in
    0) deny 1 "gh pr merge into $HIT_WHAT, which is allowlisted (public) repo $HIT_TOP, merges into a shared branch; ask the user" ;;
    2) merge_unknown "gh pr merge" ;;
  esac
}

# gh_api ARGS... (after `api`) -> rule 1 on API calls that merge a pull request or a branch:
# REST PUT repos/O/R/pulls/N/merge or POST repos/O/R/merges into an allowlisted repository (any
# host, any case); repositories/ID/... and GraphQL mergePullRequest, enablePullRequestAutoMerge,
# enqueuePullRequest or mergeBranch do not say which repository, so those are refused while any
# repository is allowlisted. The GraphQL check reads the arguments, @files that exist, and the
# whole command (a query in a variable or heredoc); a query only on stdin from elsewhere is missed.
gh_api() {
  local t m= f=0 ep= txt= nx= o r rc unk=0
  local re='^repos/([^/]+)/([^/]+)/(pulls/[^/]+/merge|merges)$' rid='^repositories/[^/]+/(pulls/[^/]+/merge|merges)$'
  # unknown parts may hold several path components: repos/$REPO/pulls/1/merge, $PR_URL/merge
  local ru="^(repos/.*)?$UNK((.*/)?(pulls/[^/]+/merge|merges)|(.*/$UNK)?/merge)\$"
  for t; do
    if [ -n "$nx" ]; then
      case $nx in
        m) m=$t ;;
        f|F|i) f=1; gh_api_text "$nx" "$t" ;;
      esac
      nx=; continue
    fi
    case $t in
      -X|--method) nx=m ;;
      --method=*) m=${t#--method=} ;;
      -f|--raw-field) nx=f ;;
      -F|--field) nx=F ;;
      --input) nx=i ;;
      -[!-]?*) gh_api_short "${t#-}" ;;
      --raw-field=*) f=1; gh_api_text f "${t#*=}" ;;
      --field=*) f=1; gh_api_text F "${t#*=}" ;;
      --input=*) f=1; gh_api_text i "${t#*=}" ;;
      -H|--header|-q|--jq|-t|--template|--hostname|--cache|-p|--preview) nx=x ;;
      -*) ;;
      *) [ -z "$ep" ] && ep=$t ;;
    esac
  done
  unk "$ep"
  ep=$(printf '%s' "$UT" | tr '[:upper:]' '[:lower:]')
  [[ $ep =~ ^[a-z][a-z0-9+.-]*://[^/]*(.*)$ ]] && ep=${BASH_REMATCH[1]}
  while [ "${ep#/}" != "$ep" ]; do ep=${ep#/}; done
  ep=${ep#api/v3/}; ep=${ep#api/}
  ep=${ep%%[?#]*}
  while [ "${ep%/}" != "$ep" ]; do ep=${ep%/}; done
  case $ep in "$UNK"/repos/*|"$UNK"/repositories/*|"$UNK"/graphql) ep=${ep#*/} ;; esac   # $GITHUB_API_URL/repos/…
  if [ "$ep" = graphql ]; then
    case $txt$NL$CMD in
      *mergePullRequest*|*enablePullRequestAutoMerge*|*enqueuePullRequest*|*mergeBranch*)
        merge_unknown "gh api graphql" ;;
    esac
    case $txt$NL$CMD in *mutation*) r7_api 2 ;; esac
    return
  fi
  m=$(printf '%s' "$m" | tr '[:lower:]' '[:upper:]')
  [ -n "$m" ] || { [ $f = 1 ] && m=POST || m=GET; }
  case $m in GET|HEAD) return ;; esac
  priv_load
  if [ -z "$PRIV_PAT" ]; then :
  elif [[ $ep =~ ^repos/([^/]+)/([^/]+)(/|$) ]]; then api_repo_hit "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; r7_api $?
  else case $ep in *"$UNK"*|'') r7_api 2 ;; esac
  fi
  case $ep in
    '') ;;
    *[!/$UNK]*) ;;
    *) merge_unknown "gh api $m with an endpoint the hook cannot read"; return ;;
  esac
  [[ $ep =~ $rid ]] && { merge_unknown "gh api $m repositories/ID/${BASH_REMATCH[1]}"; return; }
  if ! [[ $ep =~ $re ]]; then
    [[ $ep =~ $ru ]] && merge_unknown "gh api $m on a merge endpoint"
    return
  fi
  o=${BASH_REMATCH[1]} r=${BASH_REMATCH[2]} t=${BASH_REMATCH[3]}
  api_repo_hit "$o" "$r"; rc=$?
  case $rc in
    0) deny 1 "gh api $m $t merges into $HIT_WHAT, which is allowlisted (public) repo $HIT_TOP; ask the user" ;;
    2) merge_unknown "gh api $m $t" ;;
  esac
}

gh_api_short() {  # gh_api_short CLUSTER (without -) -> as gh_api's loop: -i is the only boolean short flag
  local cl=$1 k=0 ch v
  while [ $k -lt ${#cl} ]; do
    ch=${cl:k:1} v=${cl:k+1}
    case $ch in
      X) if [ -n "$v" ]; then m=$v; else nx=m; fi; return ;;
      f|F) if [ -n "$v" ]; then f=1; gh_api_text "$ch" "$v"; else nx=$ch; fi; return ;;
      H|q|t|p) [ -n "$v" ] || nx=x; return ;;
    esac
    k=$((k+1))
  done
}

gh_api_text() {  # gh_api_text f|F|i VALUE -> appends VALUE to txt, or the file it names (F key=@file, i file)
  local p=
  case $1 in
    i) p=$2 ;;
    F) case $2 in *=@*) p=${2#*=@} ;; esac ;;
  esac
  txt=$txt$2$NL
  [ -n "$p" ] || return 0
  r7_file "$p"
  return 0
}

# ---------------------------------------------------------------- segment processing
# Every command is checked in LIN, the directory it runs in if each cd before it ran, and in each of
# DIRS, the directories (one per line) it may also run in when a cd in a block may not have
# (if a; then cd x; fi). Block tracking changes only DIRS, so a script it misreads, or DIRS being
# empty, never leaves less than LIN checked. CURDIR: the directory being checked.
LIN=$BASE
DIRS=$BASE
CURDIR=$BASE
DSN=0
# GH_REPO: SEG_GHREPO is this segment's own; GHREPO_SURE the one inherited from outside the script;
# GHREPO_EXP each one set in the script, one per line. Those may be in a branch that did not run or in
# a subshell, so they are checked in addition to GHREPO_SURE (or the current directory), not instead.
SEG_GHREPO= GHREPO_EXP= GHREPO_SURE=$GH_REPO
SKIPB=
NINH=0   # scripts read so far from text that an outer command put on an fd

dedupe() {  # dedupe SET... -> UNI: the distinct lines of the sets; NU: how many
  local d IFS=$NL
  UNI= NU=0
  for d in $*; do
    case $NL$UNI$NL in *"$NL$d$NL"*) continue ;; esac
    UNI=$UNI${UNI:+$NL}$d; NU=$((NU+1))
  done
}

union() {  # union SET... -> UNI, like dedupe, but kept small, since conditional cds multiply:
  # past 16, directories that do not exist are dropped, and at most 64 are kept
  local d k=0 all IFS=$NL
  dedupe "$@"
  [ $NU -gt 16 ] || return
  all=$UNI UNI=
  for d in $all; do
    [ -d "$d" ] && [ $k -lt 64 ] || continue
    UNI=$UNI${UNI:+$NL}$d; k=$((k+1))
  done
}

fdnum() {  # fdnum WORD -> FDN; 1 if WORD is not a plausible fd number
  case $1 in ''|*[!0-9]*|?????*) return 1 ;; esac
  FDN=$((10#$1))
}

fdpath() {  # fdpath PATH -> FDN, the fd that /dev/stdin, /dev/fd/N or /proc/self/fd/N names; else 1
  case $1 in
    /dev/stdin) FDN=0 ;;
    /dev/fd/*|/proc/self/fd/*) fdnum "${1##*/}" ;;
    *) return 1 ;;
  esac
}

nonopt() {  # nonopt "VALUE_OPTS" ARGS... -> NO (non-option args)
  local vo=" $1 " t skip=0 dd=0
  shift
  NO=()
  for t in "$@"; do
    if [ $skip = 1 ]; then skip=0; continue; fi
    if [ $dd = 1 ]; then NO[${#NO[@]}]=$t; continue; fi
    case $t in
      --) dd=1 ;;
      -) ;;
      -*) case $vo in *" $t "*) skip=1 ;; esac ;;
      *) NO[${#NO[@]}]=$t ;;
    esac
  done
}

inplace_paths() {  # inplace_paths sed|perl ARGS... -> rule 4 on the edited files
  local tool=$1 t skip=0 dd=0 inpl=0 hase=0 script=0 cl ch k i=0
  shift
  local -a a ps
  a=("$@")
  while [ $i -lt ${#a[@]} ]; do
    t=${a[i]}; i=$((i+1))
    if [ $skip = 1 ]; then skip=0; continue; fi
    if [ $dd = 0 ]; then
      case $t in
        --) dd=1; continue ;;
        --in-place|--in-place=*) inpl=1; continue ;;
        --expression|--file) hase=1; skip=1; continue ;;
        --expression=*|--file=*) hase=1; continue ;;
        --*) continue ;;
        -i) inpl=1; [ $i -lt ${#a[@]} ] && [ -z "${a[i]}" ] && skip=1; continue ;;
        -?*)
          cl=${t#-}; k=0
          while [ $k -lt ${#cl} ]; do
            ch=${cl:k:1}
            case $tool:$ch in
              *:i) inpl=1; break ;;
              sed:e|sed:f|perl:e|perl:E) hase=1; [ $((k+1)) -eq ${#cl} ] && skip=1; break ;;
              *:[A-Za-z]) ;;
              *) break ;;
            esac
            k=$((k+1))
          done
          continue ;;
      esac
    fi
    if [ $hase = 0 ] && [ $script = 0 ]; then script=1; continue; fi
    ps[${#ps[@]}]=$t
  done
  [ $inpl = 1 ] && check_paths "$tool -i" "$CURDIR" "${ps[@]}"
}

recurse() {  # recurse STRING LEVEL: run the parser on a nested shell string
  local s0=$NS sds=$DIRS sl=$LIN sv=$VARS sg=$SEG_GHREPO ge=$GHREPO_EXP gs=$GHREPO_SURE
  [ "$2" -ge 4 ] && return
  tokenize "$1" || return
  [ "$cmd" = eval ] || VARS=$NL   # another shell has its own variables
  [ -n "$sg" ] && GHREPO_EXP= GHREPO_SURE=$sg   # GH_REPO=x bash -c '…': for the nested script only
  process_segs "$s0" "$NS" $(($2 + 1))
  SEG_GHREPO=$sg
  [ -n "$sg" ] && GHREPO_EXP=$ge GHREPO_SURE=$gs
  DIRS=$sds LIN=$sl
  [ "$cmd" = eval ] || VARS=$sv
}

run_fd() {  # run_fd FD LEVEL: a shell runs what FD holds, if a heredoc or here-string shows it
  local body inh=1
  [ -n "${IN[$1]}" ] || return
  for body in "${own[@]}"; do [ "$body" = "${IN[$1]}" ] && inh=0; done
  if [ $inh = 1 ]; then NINH=$((NINH+1)); [ $NINH -gt 200 ] && return; fi   # heredocs that run each other multiply
  SKIPB=${IN[$1]}   # the script is being read from there, so its own commands do not get it again
  recurse "$SKIPB" "$2"
}

do_git() {  # do_git LEVEL ARGS-after-git...
  local lvl=$1 gd=$CURDIR t sub config
  local -a follow_config
  shift
  GITCMDS=$((GITCMDS + 1))
  while [ $# -gt 0 ]; do
    t=$1
    case $t in
      -C) [ $# -ge 2 ] || return; resolve "$2" "$gd"; gd=$RES; shift 2 ;;
      -C?*) resolve "${t#-C}" "$gd"; gd=$RES; shift ;;
      -c|-c?*)
        if [ "$t" = -c ]; then shift; [ $# -gt 0 ] || return; config=$1; else config=${t#-c}; fi
        # Only pass the boolean being queried to git, never arbitrary -c options.
        case ${config%%=*} in
          [Pp][Uu][Ss][Hh].[Ff][Oo][Ll][Ll][Oo][Ww][Tt][Aa][Gg][Ss]) follow_config=(-c "$config") ;;
        esac
        shift ;;
      --git-dir|--work-tree|--namespace|--exec-path|--super-prefix|--config-env) shift; [ $# -gt 0 ] && shift ;;
      --*=*|-c?*) shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || return
  sub=$1; shift
  case $sub in
    commit|merge|rebase|cherry-pick|am|pull|revert|reset|checkout|switch|update-ref) R7_GITW=$sub ;;
    branch|tag) nonopt "" "$@"; [ ${#NO[@]} -gt 0 ] && R7_GITW=$sub ;;
  esac
  case $sub in
    commit) r3_commit "$@"; r1_commit "$gd" ;;
    push) r12_push "$gd" "$@" ;;
    add) r3_add "$@" ;;
    rm|mv) nonopt "" "$@"; check_paths "git $sub" "$gd" "${NO[@]}" ;;
    *) repo_info "$gd" && r5_local "$sub" "$gd" "$@" ;;
  esac
}

# The functions below are parts of process_segs and use its local variables.

# A block (if, while, until, for, select, case) may or may not run each of its parts, so:
#   BK[n]    its kind: if, case or loop
#   BBEG[n]  directories at its start
#   BST[n]   directories at its start or after its condition, where the next branch begins
#   BOUT[n]  directories at the end of the branches seen so far
#   BELSE[n] set once there is an else: then one of the branches did run
# DIRS is empty between an `exit` that ends a branch and the else, elif or fi after it.
# A keyword that does not fit the innermost block is a word (a case pattern, an array element).
block_open() {  # block_open KEYWORD
  DIRS=${DIRS:-$LIN}
  bln=$((bln+1)); BBEG[bln]=$DIRS BST[bln]=$DIRS BOUT[bln]= BELSE[bln]=
  case $1 in if|case) BK[bln]=$1 ;; *) BK[bln]=loop ;; esac
}
block_then() {  # block_then KIND: at then or do
  local y=$CDYES n=$CDNO
  CDYES= CDNO=
  [ "${BK[bln]}" = "$1" ] || return
  if [ -n "$y" ]; then DIRS=$y BST[bln]=$n
  else union "${BST[bln]}" "$DIRS"; BST[bln]=$UNI   # the condition may cd
  fi
}
block_else() {  # block_else else|elif
  [ "${BK[bln]}" = if ] || return
  union "${BOUT[bln]}" "$DIRS"; BOUT[bln]=$UNI DIRS=${BST[bln]}
  [ "$1" = else ] && BELSE[bln]=1
}
block_close() {  # block_close KIND
  local n=$bln
  # a pattern such as `if)` may have opened a block that nothing closes
  [ "$1" = case ] && while [ $n -gt 0 ] && [ "${BK[n]}" != case ]; do n=$((n-1)); done
  [ $n -gt 0 ] && [ "${BK[n]}" = "$1" ] || return
  bln=$n
  if [ -n "${BELSE[bln]}" ]; then union "${BOUT[bln]}" "$DIRS"; else union "$DIRS" "${BOUT[bln]}" "${BST[bln]}"; fi
  DIRS=$UNI; dedupe "$rd" "${BBEG[bln]}"; rd=$UNI
  bln=$((bln-1))
}

next_is() {  # next_is WORD...: only ; or newline, then one of these words, follows the segment
  local x
  [ $si -lt $se ] && [ -n "${SP[si]}" ] || return 1
  for x; do [ "${T[SS[si]]}" = "$x" ] && return 0; done
  return 1
}

group_stdin() {  # a group or block may run a shell on a heredoc or here-string given to it
  local body
  for body in "${own[@]}"; do
    [ -n "$body" ] || continue
    SKIPB=$body; recurse "$body" "$lvl"
  done
}

change_dir() {
  local new=
  t=
  for nx in "${args[@]}"; do case $nx in -P|-L|-e|-@) ;; *) t=$nx; break ;; esac; done
  case $t in
    ''|'~') [ "$cmd" = cd ] && DIRS=${HOME:-/} LIN=${HOME:-/} ;;
    -) [ -n "$VPASS" ] && DIRS=$UNK LIN=$UNK ;;
    *)
      d=${DIRS:-$LIN}
      while [ -n "$d" ]; do
        resolve "$t" "${d%%"$NL"*}"; new=$new${new:+$NL}$RES
        case $d in *"$NL"*) d=${d#*"$NL"} ;; *) d= ;; esac
      done
      union "$new"; DIRS=$UNI
      resolve "$t" "$LIN"; LIN=$RES ;;
  esac
}

run_shell() {  # check what the shell $cmd with $args runs
  local hasc hass
  case $cmd in
    bash|sh|zsh|dash|ksh|mksh|ash|yash|posh)
      j=0 hasc=0 hass=0
      while [ $j -lt ${#args[@]} ]; do
        t=${args[j]}
        case $t in
          --rcfile|--init-file) j=$((j+2)) ;;
          --*|-|+) j=$((j+1)) ;;
          [-+]?*)
            j=$((j+1))
            case $cmd:$t in
              zsh:*o?*|*ksh:*o?*) t=${t%%o*} ;;            # -oNAME: the name is attached
              bash:*|sh:*) nx=${t//[!oO]/}; j=$((j+${#nx})) ;;   # each o or O takes an argument
              *) nx=${t//[!o]/}; j=$((j+${#nx})) ;;
            esac
            case $t in *c*) hasc=1 ;; esac
            case $t in *s*) hass=1 ;; esac ;;
          *) break ;;
        esac
      done
      if [ $hasc = 1 ]; then
        [ $j -lt ${#args[@]} ] && recurse "${args[j]}" "$lvl"
      elif [ $hass = 1 ] || [ $j -ge ${#args[@]} ]; then run_fd 0 "$lvl"
      elif fdpath "${args[j]}"; then run_fd "$FDN" "$lvl"
      fi ;;
    source|.)
      t=${args[0]}; [ "$t" = -- ] && t=${args[1]}
      fdpath "$t" && run_fd "$FDN" "$lvl" ;;
    eval) recurse "${args[*]}" "$lvl" ;;
  esac
}

run_cmd() {  # check the command $cmd with $args, run in CURDIR
  case $cmd in
    git) do_git "$lvl" "${args[@]}" ;;
    gh) do_gh "${args[@]}" ;;
    tee|mv|rm|rmdir|ln) nonopt "" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    touch) nonopt "-t -d -r -A" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    truncate) nonopt "-s -r" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    mkdir) nonopt "-m" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    install) nonopt "-m -o -g -B -f -T" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    rsync) nonopt "-e --rsh --exclude --include --filter -f --exclude-from --include-from --files-from" "${args[@]}"; check_paths "$cmd" "$CURDIR" "${NO[@]}" ;;
    cp)
      nonopt "" "${args[@]}"
      [ ${#NO[@]} -ge 2 ] && check_paths "$cmd" "$CURDIR" "${NO[${#NO[@]}-1]}" ;;
    sed|perl) inplace_paths "$cmd" "${args[@]}" ;;
    dd) for t in "${args[@]}"; do case $t in of=*) check_paths "dd" "$CURDIR" "${t#of=}" ;; esac; done ;;
  esac
}

expand_words() {  # expand $w, but not the assignments it begins with: assign does, as each may use the one before
  local j t pre=1
  for ((j = 0; j < nw; j++)); do
    if [ -n "$pre" ]; then
      [[ ${w[j]} =~ $NAMEQ ]] && continue
      pre=
      # what another shell gets in single quotes it expands itself, with its own variables
      [ "$QL0" = 0 ] || for t in "${w[@]}"; do
        [ ${#t} -lt 256 ] || continue   # ${t##*/} is slow on long text
        case ${t##*/} in bash|sh|zsh|dash|ksh|mksh|ash|yash|posh) return ;; esac
      done
    fi
    expand "${w[j]}"; w[j]=$EXP
  done
}
assign() {  # assign NAME=VALUE: known if literal and certainly set
  local n=${1%%=*}
  literal "${1#*=}"
  [ $bln -gt 0 ] && EXP=   # in a block that may not run
  # after && || |, it may not run either, so an earlier value may still hold
  case ${SP[si-1]}:$VARS in :*"$NL$n="*) EXP= ;; esac
  VARS=$NL$n=$EXP$VARS
}
setters() {  # set or forget the variables that the command $cmd with $args sets
  local t
  case $cmd in
    export|readonly|declare|typeset|local)
      for t in "${args[@]}"; do [[ $t =~ $NAMEQ ]] && assign "$t"; done ;;
    read|unset|for|select|printf|mapfile|readarray|getopts|let)
      for t in "${args[@]}"; do t=${t%%[!A-Za-z0-9_]*}; [ -z "$t" ] || VARS=$NL$t=$VARS; done ;;
    source|.) VARS=$NL'HOME='$NL ;;
    popd) LIN=$UNK DIRS=$UNK ;;
  esac
  case ${w[i]} in [A-Za-z_]*+=*|[A-Za-z_]*\[*\]=*) VARS=$NL${w[i]%%[!A-Za-z0-9_]*}=$VARS ;; esac
}

process_segs() {  # process_segs FIRST END LEVEL
  local si=$1 se=$2 lvl=$3 k b t op nx i nw cmd j fd ex g0 d x rd bln=0 kw neg wrap closed CDYES= CDNO= IFS=$' \t\n'
  local -a w W args own BK BBEG BST BOUT BELSE EIN
  # EIN: heredoc text by fd, from the command this is nested in and from `exec 3<<EOF`
  for fd in "${!IN[@]}"; do [ "${IN[fd]}" = "$SKIPB" ] || EIN[fd]=${IN[fd]}; done
  SKIPB=
  local -a IN IQ   # the same for the segment at hand; IQ: 1 if its heredoc's delimiter is quoted
  while [ $si -lt $se ]; do
    k=${SS[si]} b=${SE[si]}
    si=$((si+1))
    t=${T[k]}
    if [ $((b - k)) = 1 ]; then
      case $t in
        "$OPC(") DST[DSN]=$DIRS DSTL[DSN]=$LIN DSTV[DSN]=$VARS; DSN=$((DSN+1)); continue ;;
        "$OPC)") if [ $DSN -gt 0 ]; then DSN=$((DSN-1)); DIRS=${DST[DSN]} LIN=${DSTL[DSN]} VARS=${DSTV[DSN]}; fi; continue ;;
      esac
    fi
    w=(); W=(); own=(); IN=(); IQ=(); ex=0
    for fd in "${!EIN[@]}"; do IN[fd]=${EIN[fd]}; done
    while [ $k -lt $b ]; do
      t=${T[k]}; k=$((k+1))
      case $t in
        "$OPC"*)
          op=${t#"$OPC"}
          [ $k -lt $b ] || break
          nx=${T[k]}; k=$((k+1))
          fd=${op%%[!0-9]*}; op=${op#"$fd"}
          case $op in '>&') fd=${fd:-1} ;; *) fd=${fd:-0} ;; esac
          case $op in
            '>'|'>>'|'>|'|'&>'|'&>>'|'<>') W[${#W[@]}]=$nx ;;
            '>&') case $nx in -|*[!0-9]*) [ "$nx" != - ] && W[${#W[@]}]=$nx ;; esac ;;
            '<<') IN[fd]=${HB[k-1]}; own[${#own[@]}]=${HB[k-1]}; IQ[fd]=0
              case $CMD in *"<<'$nx'"*|*"<< '$nx'"*|*"<<-'$nx'"*|*"<<\"$nx\""*|*"<< \"$nx\""*|*"<<-\"$nx\""*|*"<<\\$nx"*) IQ[fd]=1 ;; esac ;;
            '<<<') IN[fd]=$nx; own[${#own[@]}]=$nx ;;
            '<') if fdpath "$nx"; then IN[fd]=${IN[FDN]}; else IN[fd]=; fi ;;
          esac
          case $op in '<&'|'>&') if fdnum "${nx%-}"; then IN[fd]=${IN[FDN]}; else IN[fd]=; fi ;; esac ;;
        *) w[${#w[@]}]=$t ;;
      esac
    done
    # strip reserved words, wrappers and assignments
    i=0; nw=${#w[@]} kw= neg=0 wrap= closed= rd= SEG_GHREPO=
    [ -n "$VPASS" ] && expand_words
    while [ $i -lt $nw ]; do
      t=${w[i]}
      if [[ $t =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
        case $t in GH_REPO=*) SEG_GHREPO=${t#GH_REPO=} ;; esac
        i=$((i+1)); continue
      fi
      case $t in
        if|while|until) block_open "$t"; kw=$t ;;
        then) block_then if; kw= ;;
        do) block_then loop; kw= ;;
        elif|else) block_else "$t"; kw=$t ;;
        fi) block_close if; closed=1 ;;   # another keyword may follow: `fi else`, `fi fi`
        done) block_close loop; closed=1 ;;
        'esac') block_close case; closed=1 ;;
        '!') neg=$((1-neg)) ;;
        coproc) ;;
        *) t= ;;
      esac
      if [ -n "$t" ]; then i=$((i+1)); continue; fi
      t=${w[i]}
      case ${t##*/} in
        env|command|builtin|exec|nohup|time|sudo)
          cmd=${t##*/}; i=$((i+1)) wrap=1; [ "$cmd" = exec ] && ex=1
          while [ $i -lt $nw ]; do
            case $cmd:${w[i]} in env:-C*|env:--chdir*|sudo:-D*|sudo:--chdir*) OTHERDIR=1 ;; esac
            case $cmd:${w[i]} in
              env:-u|env:-C|env:-S|env:--unset|env:--chdir|env:--split-string|exec:-a|sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-D|sudo:-r|sudo:-t|sudo:-U) i=$((i+2)) ;;
              *:-*) i=$((i+1)) ;;
              *) break ;;
            esac
          done ;;
        *) break ;;
      esac
    done
    if [ ${#W[@]} -gt 0 ]; then
      dedupe "$LIN" "$DIRS" "$rd"; d=$UNI   # rd: where the blocks closed here began, and so opened their redirections
      while [ -n "$d" ]; do
        check_paths "redirection" "${d%%"$NL"*}" "${W[@]}"
        case $d in *"$NL"*) d=${d#*"$NL"} ;; *) d= ;; esac
      done
    fi
    [ -n "$closed" ] && group_stdin
    if [ $i -ge $nw ]; then
      # a bare GH_REPO=x counts as exported, since export GH_REPO may follow
      [ -n "$SEG_GHREPO" ] && GHREPO_EXP=$GHREPO_EXP$NL$SEG_GHREPO
      if [ -n "$VPASS" ] && [ -z "$wrap" ]; then
        for t in "${w[@]}"; do [[ $t =~ $NAMEQ ]] && assign "$t"; done
      fi
      if [ $ex = 1 ]; then   # exec with only redirections: they last (a cleared fd may be a subshell's, so keep it)
        [ "${IN[0]}" = "${EIN[0]}" ] || run_fd 0 "$lvl"   # a shell reading its script from stdin goes on there
        for fd in "${!IN[@]}"; do [ -n "${IN[fd]}" ] && EIN[fd]=${IN[fd]}; done
      elif [ -z "$closed" ]; then
        group_stdin   # after `{ …; }` or `( … )`
      fi
      continue
    fi
    cmd=${w[i]##*/}
    args=("${w[@]:i+1}")
    [ -n "$VPASS" ] && setters
    case $cmd in
      for|case|select) block_open "$cmd" ;;
      cd|pushd)
        x=$DIRS
        change_dir
        # a cd that is the whole condition: where it succeeded, and where it did not
        case $kw in if|elif) next_is then && if [ $neg = 0 ]; then CDYES=$DIRS CDNO=$x; else CDYES=$x CDNO=$DIRS; fi ;; esac ;;
      exit)
        [ -z "$wrap" ] && [ ${#args[@]} -le 1 ] && [ ${#W[@]} = 0 ] && next_is fi else elif || continue
        # the branch ends here, unless the exit itself is conditional (`a || exit`)
        case ${SP[si-1]}:${w[0]} in 1:*|*:then|*:else) DIRS= ;; esac ;;
      export|declare|typeset|local|readonly) for nx in "${args[@]}"; do case $nx in GH_REPO=*) GHREPO_EXP=$GHREPO_EXP$NL${nx#GH_REPO=} ;; esac; done ;;
      bash|sh|zsh|dash|ksh|mksh|ash|yash|posh|source|.|eval) run_shell ;;
      *)
        dedupe "$LIN" "$DIRS"; g0=$GITCMDS d=$UNI
        while [ -n "$d" ]; do
          CURDIR=${d%%"$NL"*}
          case $d in *"$NL"*) d=${d#*"$NL"} ;; *) d= ;; esac
          GITCMDS=$g0
          run_cmd
        done ;;
    esac
  done
}

case $CMD in *'Begin Patch'*) patch_paths "$CMD" ;; esac
if tokenize "$CMD"; then
  NS0=$NS NT0=$NT QL0=$QL QU0=$QU QD0=$QD
  process_segs 0 "$NS0" 0
  if [ -z "$DENY_N" ] && [[ $CMD == *[A-Za-z0-9_]=*'$'* ]]; then
    VPASS=1 LIN=$BASE DIRS=$BASE CURDIR=$BASE DSN=0 SKIPB= NINH=0 GITCMDS=0 OTHERDIR= R7_GITW=
    process_segs 0 "$NS0" 0
  fi
fi
[ -n "$DENY_N" ] && emit
# Emit once, after both passes. Never grant permission or mask another rule's denial.
if [ -n "$RELEASE_WARNING" ]; then
  jq -nc --arg msg "git-policy release warning: this command may publish or deploy. Before any further release, check who is affected and what rollback leaves behind. Ask if others are affected, rollback is difficult or either is unclear, unless already approved." \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$msg}}'
fi
exit 0
