#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPOSITORY_ROOT/scripts/versions.env"

SWIFTFORMAT_BIN_RECORD="$REPOSITORY_ROOT/.build-tools/swiftformat-$SWIFTFORMAT_VERSION/bin-path"
[[ -f "$SWIFTFORMAT_BIN_RECORD" ]] || {
  echo "Pinned SwiftFormat is unavailable; run scripts/bootstrap.sh first." >&2
  exit 1
}
SWIFTFORMAT_BIN="$(cat "$SWIFTFORMAT_BIN_RECORD")"
[[ -x "$SWIFTFORMAT_BIN" ]] || {
  echo "Pinned SwiftFormat binary is not executable: $SWIFTFORMAT_BIN" >&2
  exit 1
}

ACTUAL_VERSION="$("$SWIFTFORMAT_BIN" --version)"
[[ "$ACTUAL_VERSION" == "$SWIFTFORMAT_VERSION" ]] || {
  echo "Expected SwiftFormat $SWIFTFORMAT_VERSION, found $ACTUAL_VERSION" >&2
  exit 1
}

"$SWIFTFORMAT_BIN" "$REPOSITORY_ROOT/ios/Sources" "$REPOSITORY_ROOT/ios/Tests" \
  --config "$REPOSITORY_ROOT/.swiftformat" \
  --lint
