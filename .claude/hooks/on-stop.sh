#!/usr/bin/env bash
# Stop hook: when the working tree has changes, run scripts/check.sh before Claude finishes.
# exit 0 = pass (or nothing to check), exit 2 = fail (stderr goes back to Claude).
# Gives up after 3 failed retries per session so an impossible check can't loop forever;
# run scripts/check.sh yourself before merging.
cd "$CLAUDE_PROJECT_DIR" || exit 0
input=$(cat)
sid=$(printf '%s' "$input" | sed -n 's/.*"session_id" *: *"\([^"]*\)".*/\1/p')
counter="${TMPDIR:-/tmp}/claude-stop-${sid:-none}"

if git diff --quiet HEAD 2>/dev/null && [ -z "$(git ls-files --others --exclude-standard)" ]; then
  rm -f "$counter"; echo "No changes to check"; exit 0
fi

n=$(cat "$counter" 2>/dev/null || echo 0)
if [ "$n" -ge 3 ]; then
  rm -f "$counter"; echo "Checks still failing after 3 retries" >&2; exit 0
fi

if out=$(bash scripts/check.sh 2>&1); then
  rm -f "$counter"; echo "Checks passed"; exit 0
fi
echo $((n+1)) > "$counter"
printf '%s\n' "$out" | tail -n 60 >&2
echo "scripts/check.sh failed. Fix the failures above before finishing." >&2
exit 2
