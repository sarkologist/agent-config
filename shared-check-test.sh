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
      repos/o/ok/*) echo ci ;;
      repos/o/stale/*) echo old ;;
      repos/o/priv/*) echo '{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}'; exit 1 ;;
      *) : ;;
    esac ;;
  repos/o/*/commits/main/check-runs*) echo ci; echo new ;;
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
repo elsewhere https://gitlab.com/o/elsewhere.git
mkdir "$T/ok/sub"; cp "$T/ok/AGENTS.md" "$T/ok/sub/"; printf '%s\t-\tgit-basics\n' "$T/ok/sub" >> "$T/targets"
repo viaref https://github.com/x/other.git
git -C "$T/viaref" remote add up https://github.com/o/none.git
git -C "$T/viaref" add AGENTS.md .github && git -C "$T/viaref" -c user.name=t -c user.email=t@t commit -qm init
git -C "$T/viaref" update-ref refs/remotes/up/main HEAD
sed -i.bak "s|^$T/viaref	-	|$T/viaref	up/main	|" "$T/targets" && rm -f "$T/targets.bak"

out=$(PATH="$T/bin:$PATH" "$HERE/shared-check.sh" "$T/targets" 2>&1); rc=$?
has() { printf '%s\n' "$out" | grep -qF -- "$1"; }
check "warnings leave the exit code alone" [ $rc = 0 ]
check "required checks that ran: no warning" sh -c "! printf '%s\n' \"\$1\" | grep -q 'o/ok:'" _ "$out"
check "CI with no required checks: NOCHECKS" has "NOCHECKS o/none: has CI, but its main requires no checks"
check "a required check that did not run: STALE" has "STALE    o/stale: main requires the check 'old'"
check "a private repository on the free plan: NOCHECKS, saying why" has "NOCHECKS o/priv: has CI, but its main requires no checks (a private repository needs a paid plan"
check "gh failing: SKIPPED" has "SKIPPED  o/f:"
check "no workflows, or not on GitHub: gh not asked" sh -c "! grep -qE 'noci|elsewhere' '$T/gh-calls'"
check "one repository listed twice is checked once" [ "$(grep -cx 'repos/o/ok' "$T/gh-calls")" = 1 ]
check "the remote named in the ref is the one checked" sh -c "! grep -q 'x/other' '$T/gh-calls' && [ \$(grep -cx 'repos/o/none' '$T/gh-calls') = 2 ]"
out=$(PATH="$T/bin:$PATH" "$HERE/shared-check.sh" /dev/null 2>&1); rc=$?
check "an empty targets file still fails" sh -c "[ $rc = 1 ] && printf '%s\n' \"\$1\" | grep -q '^NOTHING'" _ "$out"

echo "== $PASS passed, $FAIL failed"
rm -rf "$T"
[ $FAIL = 0 ]
