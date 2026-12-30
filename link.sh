#!/usr/bin/env bash
# link.sh [--apply]: claude/X belongs at ~/.claude/X and codex/X at ~/.codex/X.
# OpenCode links live under ~/.config/opencode/ (2.6.4, default config path).
#
# LINKS are symlinked from there. Every other tracked file under claude/ and codex/ is a COPY:
# the reader ignores symlinks, so the live file stays a real file and must equal the repo copy.
# Without --apply, report anything not in that state (exit 1 if so). --apply creates missing
# links, and replaces a file identical to the repo copy by a link, atomically (rename), so the
# path never goes missing. Anything that differs is left alone: copy the live file into the
# repo, review, commit.
#
# Machine-specific files (they name this machine's folders, or private words) are not tracked:
# git-policy.repos, git-policy.immutable, git-policy.private, shared/targets, reference/claude-settings.json. Each has a
# tracked *.example; copy it to the plain name and fill in your own paths.
#
# Which readers follow symlinks (tested 2026-12-02, Claude Code desktop, codex-cli 0.167):
#   Claude Code: hook scripts and their config, CLAUDE.md                     -> file links work
#   Claude Code: skills/<name> holding a plugin (tested 2026-12-08, 2.1.335)  -> link the directory
#   Claude Code: skills/<name> holding a SKILL.md: a directory link loads it (tested 2026-12-14,
#                2.1.312, claude -p, project-level .claude/skills; user-level untested) -> link the directory
#   Codex: AGENTS.md                                                          -> file link works
#   Codex: rules/*.rules, skills/<name>/SKILL.md   file link silently IGNORED -> link the directory
#   Codex: hooks.json is shared with other installers. Check owned entries and trust with codex-hooks.py.
#   Claude scheduled tasks: SKILL.md      file AND directory links read as empty -> copy, kept in
#                                         the project the task serves, which checks it
set -u
R=$(cd "$(dirname "$0")" && pwd)
LINKS="claude/CLAUDE.md claude/hooks/git-policy.sh claude/hooks/git-policy-test.sh
claude/hooks/git-policy.repos claude/hooks/git-policy.immutable claude/hooks/git-policy.private
claude/hooks/checkout-lease.sh claude/hooks/checkout-lease-test.sh claude/hooks/agent-feedback.sh
claude/hooks/test-slot.sh claude/hooks/test-slot-test.sh claude/skills/test-slot
claude/hooks/worktree-sweep.sh claude/hooks/worktree-sweep-test.sh
claude/skills/eval-building claude/skills/reader-context
claude/hooks/chrome-window.sh claude/hooks/chrome-window-test.sh
codex/AGENTS.md codex/rules codex/skills/anki-cloze-cards codex/skills/eval-building codex/skills/reader-context
opencode/AGENTS.md opencode/plugins/agent-config.js opencode/skills/anki-cloze-cards opencode/skills/eval-building"

OPTIONAL="claude/hooks/git-policy.private"   # linked when present; none means no list
apply=0; [ "${1:-}" = --apply ] && apply=1
bad=0

live() { case $1 in claude/*) echo "$HOME/.claude/${1#claude/}" ;; codex/*) echo "$HOME/.codex/${1#codex/}" ;; opencode/*) echo "$HOME/.config/opencode/${1#opencode/}" ;; esac; }

for u in $LINKS; do
  src=$R/$u dst=$(live "$u")
  case "$u" in
    codex/skills/eval-building|opencode/skills/eval-building) src=$R/claude/skills/eval-building ;;
    codex/skills/reader-context) src=$R/claude/skills/reader-context ;;
    opencode/skills/anki-cloze-cards) src=$R/codex/skills/anki-cloze-cards ;;
  esac
  if [ ! -e "$src" ]; then
    case " $OPTIONAL " in
      *" $u "*) [ -e "$dst" ] || [ -L "$dst" ] || continue
        if [ -L "$dst" ]; then echo "OTHERLINK $dst (links elsewhere; this checkout has no $u)"
        else echo "LOCAL     $u is missing, but $dst is a file: move it to $src, then link it"; fi
        bad=1; continue ;;
    esac
    echo "LOCAL     $u is missing: copy $u.example and fill it in"; bad=1; continue
  fi
  if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
    [ -e "$dst" ] || { echo "BROKEN    $dst"; bad=1; }
    continue
  fi
  if [ -L "$dst" ]; then state=OTHERLINK
  elif [ ! -e "$dst" ]; then state=MISSING
  elif [ -f "$dst" ] && cmp -s "$src" "$dst"; then state=SAME
  else state=DIFFERS
  fi
  if [ $apply = 1 ] && { [ $state = MISSING ] || [ $state = SAME ]; }; then
    mkdir -p "$(dirname "$dst")"
    ln -s "$src" "$dst.agent-config-tmp" && mv -f "$dst.agent-config-tmp" "$dst" && { echo "LINKED    $dst"; continue; }
  fi
  echo "$state $dst (should link to $src)"; bad=1
done

while IFS= read -r f; do
  case $f in *.example|*.example.*) continue ;; esac
  [ -e "$R/$f" ] || { echo "LOCAL     $f is missing: copy its .example and fill it in"; bad=1; continue; }
  covered=0
  for u in $LINKS; do case $f in "$u"|"$u"/*) covered=1 ;; esac; done
  [ $covered = 1 ] && continue
  dst=$(live "$f")
  if [ -L "$dst" ]; then echo "LINKED-COPY $dst (its reader ignores links; make it a real file)"; bad=1
  elif ! cmp -s "$R/$f" "$dst"; then echo "DIFFERS   $dst vs copy $f"; bad=1
  fi
done < <(git -C "$R" ls-files claude codex)

python3 "$R/codex-hooks.py" || bad=1

# settings.json holds app-written state, so only its hooks/statusLine/plugin parts are compared.
cur=$(jq -S '{hooks, statusLine, enabledPlugins, extraKnownMarketplaces}' "$HOME/.claude/settings.json" 2>/dev/null)
if [ ! -e "$R/reference/claude-settings.json" ]; then
  echo "LOCAL     reference/claude-settings.json is missing: save the parts above from settings.json"; bad=1
elif [ "$cur" != "$(jq -S . "$R/reference/claude-settings.json")" ]; then
  echo "DIFFERS   ~/.claude/settings.json (hooks/statusLine/plugins) vs reference/claude-settings.json"; bad=1
fi
exit $bad
