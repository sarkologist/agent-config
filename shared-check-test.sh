#!/usr/bin/env bash
# shared-check-test.sh: tests for shared-check.sh's CI warnings, with a stand-in for gh. Works under
# ${TMPDIR:-/tmp}; exits 1 if any case fails.
HERE=$(cd "$(dirname "$0")" && pwd)
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/shared-check-test.XXXXXX") || exit 2
PASS=0 FAIL=0
check() { if "${@:2}"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }

# fake gh: answers as if --jq had already run; records each call
mkdir "$T/bin"
cat > "$T/bin/gh" <<EOF
#!/bin/sh
echo "\$2" >> "$T/gh-calls"
case \$2 in
  repos/o/f) exit 1 ;;
  repos/o/*/rules/branches/main)
    case \$2 in
      repos/o/ok/*|repos/o/pronly/*|repos/o/near/*) echo ci ;;
      repos/o/stale/*) echo old ;;
      repos/o/ext/*) echo ext-ci ;;
      repos/o/priv/*) echo '{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}'; exit 1 ;;
      *) : ;;
    esac ;;
  repos/o/prot/branches/main) echo ci ;;
  repos/o/*/branches/main) : ;;
  repos/o/pronly/pulls*) echo prsha ;;
  repos/o/*/pulls*) : ;;
  repos/o/runsfail/commits/*) exit 1 ;;
  repos/o/idle/commits/*|repos/o/pronly/commits/main/*) : ;;
  repos/o/near/commits/*/check-runs*) echo ci-extra ;;
  repos/o/*/commits/*/check-runs*) echo ci; echo new ;;
  repos/o/ext/commits/main/status) echo ext-ci ;;
  repos/o/*/commits/*/status) : ;;
  repos/o/*) echo main ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"

repo() {  # repo <name> <origin url> [noci]: a checkout whose AGENTS.md carries git-basics
  mkdir -p "$T/$1" && git -C "$T/$1" init -q && git -C "$T/$1" remote add origin "$2"
  { echo '<!-- shared:git-basics -->'; cat "$HERE/shared/git-basics.md"; echo '<!-- /shared:git-basics -->'; } > "$T/$1/AGENTS.md"
  [ "${3:-}" = noci ] || { mkdir -p "$T/$1/.github/workflows" && echo 'on: push' > "$T/$1/.github/workflows/ci.yml"; }
  printf '%s\t-\tgit-basics\n' "$T/$1" >> "$T/targets"
}
repo ok https://github.com/o/ok.git
repo none git@github.com:o/none.git
repo stale https://github.com/o/stale
repo priv https://github.com/o/priv.git
repo f https://github.com/o/f.git
repo noci https://github.com/o/noci.git noci
repo elsewhere https://gitlab.com/mirror/github.com/o/elsewhere.git
repo prot https://github.com/o/prot.git
repo pronly https://github.com/o/pronly.git
repo ext https://github.com/o/ext.git
repo idle https://github.com/o/idle.git
repo runsfail https://github.com/o/runsfail.git
repo sshy ssh://git@ssh.github.com:443/o/sshy.git
repo slash https://github.com/o/slash/
repo "with space" https://github.com/o/spaced.git
repo near https://github.com/o/near.git
repo localref https://github.com/o/localref.git   # read at a local branch with a slash: origin
git -C "$T/localref" add AGENTS.md .github && git -C "$T/localref" -c user.name=t -c user.email=t@t commit -qm init
git -C "$T/localref" branch feature/x
sed -i.bak "s|^$T/localref	-	|$T/localref	feature/x	|" "$T/targets" && rm -f "$T/targets.bak"
mkdir "$T/ok/sub"; cp "$T/ok/AGENTS.md" "$T/ok/sub/"; printf '%s\t-\tgit-basics\n' "$T/ok/sub" >> "$T/targets"
repo viaref https://github.com/x/other.git
git -C "$T/viaref" remote add up https://github.com/o/none.git
git -C "$T/viaref" add AGENTS.md .github && git -C "$T/viaref" -c user.name=t -c user.email=t@t commit -qm init
git -C "$T/viaref" update-ref refs/remotes/up/main HEAD
rm -r "$T/viaref/.github"   # its workflows are in the commit only
sed -i.bak "s|^$T/viaref	-	|$T/viaref	refs/remotes/up/main	|" "$T/targets" && rm -f "$T/targets.bak"
repo wtonly https://github.com/o/wtonly.git   # workflows in the working tree only, read at a ref
git -C "$T/wtonly" add AGENTS.md && git -C "$T/wtonly" -c user.name=t -c user.email=t@t commit -qm init
sed -i.bak "s|^$T/wtonly	-	|$T/wtonly	HEAD	|" "$T/targets" && rm -f "$T/targets.bak"

out=$(PATH="$T/bin:$PATH" "$HERE/shared-check.sh" "$T/targets" 2>&1); rc=$?
has() { printf '%s\n' "$out" | grep -qF -- "$1"; }
check "warnings leave the exit code alone" [ $rc = 0 ]
check "required checks that ran: no warning" sh -c "! printf '%s\n' \"\$1\" | grep -q 'o/ok:'" _ "$out"
check "CI with no required checks: NOCHECKS" has "NOCHECKS o/none: has CI, but its main requires no checks"
check "a required check that did not run: STALE" has "STALE    o/stale: main requires the check 'old'"
check "a private repository on the free plan: SKIPPED as exempt" has "SKIPPED  o/priv: private, and GitHub requires checks there only on a paid plan (exempt)"
check "gh failing: SKIPPED" has "SKIPPED  o/f:"
check "no workflows: gh not asked" sh -c "! grep -q 'noci' '$T/gh-calls'"
check "one repository listed twice is checked once" [ "$(grep -cx 'repos/o/ok' "$T/gh-calls")" = 1 ]
check "the remote named in the ref is the one checked, workflows read at the ref" sh -c "! grep -q 'x/other' '$T/gh-calls' && [ \$(grep -cx 'repos/o/none' '$T/gh-calls') = 2 ]"
lacks() { ! printf '%s\n' "$out" | grep -qF -- "$1"; }
check "workflows only in the working tree do not count at a ref" sh -c "! grep -q 'o/wtonly' '$T/gh-calls'"
check "checks required by branch protection count" lacks "o/prot:"
check "a check that runs only on pull requests is not STALE" lacks "o/pronly:"
check "a commit status counts as a check that ran" lacks "o/ext:"
check "no check running at all: IDLE, not NOCHECKS" has "IDLE     o/idle:"
check "failing to read which checks ran: SKIPPED" has "SKIPPED  o/runsfail: could not read which checks ran"
check "ssh:// is read right" has "NOCHECKS o/sshy:"
check "a trailing slash is read right" has "NOCHECKS o/slash:"
check "a folder with a space is read right" has "NOCHECKS o/spaced:"
check "a host other than github.com is not asked, even with github.com in its path" sh -c "! grep -q 'elsewhere' '$T/gh-calls'"
check "a check whose name only contains the required one does not count" has "STALE    o/near: main requires the check 'ci'"
check "a ref whose first part is not a remote reads origin" grep -qx 'repos/o/localref' "$T/gh-calls"
out=$(PATH="$T/bin:$PATH" "$HERE/shared-check.sh" /dev/null 2>&1); rc=$?
check "an empty targets file still fails" sh -c "[ $rc = 1 ] && printf '%s\n' \"\$1\" | grep -q '^NOTHING'" _ "$out"

echo "== $PASS passed, $FAIL failed"
rm -rf "$T"
[ $FAIL = 0 ]
