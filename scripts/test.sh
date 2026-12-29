#!/bin/zsh
# Runs every test, unless they already passed on exactly these files. build.sh, release.sh and the pre-push hook all
# come through here, so one release tests the same code once, not five times.
#   ./scripts/test.sh --force   → run them anyway
set -euo pipefail
cd "$(dirname "$0")/.."
STAMP="$(git rev-parse --path-format=absolute --git-common-dir)/keymail-tests-passed"   # shared by all worktrees
# One fingerprint of every file git would commit (saved or not), plus the compiler. Uses a throwaway index, never yours.
fingerprint() {
  local dir; dir=$(mktemp -d)
  GIT_INDEX_FILE="$dir/index" git add -A . || return 1
  echo "$(GIT_INDEX_FILE="$dir/index" git write-tree) $(swift --version 2>/dev/null | cksum)"
  rm -rf "$dir"
}
BEFORE=$(fingerprint)
if [[ "${1:-}" != "--force" && -f "$STAMP" && "$(cat "$STAMP")" == "$BEFORE" ]]; then
  echo "Tests already passed on exactly this code; not running them again."
  exit 0
fi
swift test
# Files edited while the tests ran weren't tested, so only an unchanged fingerprint counts.
if [[ "$(fingerprint)" == "$BEFORE" ]]; then echo "$BEFORE" > "$STAMP"; fi
