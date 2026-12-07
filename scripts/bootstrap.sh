#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPOSITORY_ROOT/scripts/versions.env"

install_pinned_tool() {
  local tool_key="$1"
  local binary_name="$2"
  local version="$3"
  local expected_sha256="$4"
  local archive_url="$5"
  local archive_name="$6"
  local version_flag="$7"
  local expected_version_output="$8"

  local tool_root="$REPOSITORY_ROOT/.build-tools/$tool_key-$version"
  local bin_record="$tool_root/bin-path"
  if [[ ! -f "$bin_record" ]] || [[ ! -x "$(cat "$bin_record" 2>/dev/null || true)" ]]; then
    rm -rf "$tool_root"
    mkdir -p "$tool_root/extracted"
    local archive_path="$tool_root/$archive_name"
    curl --fail --location --retry 3 "$archive_url" --output "$archive_path"
    echo "$expected_sha256  $archive_path" | shasum --algorithm 256 --check
    ditto -x -k "$archive_path" "$tool_root/extracted"
    local tool_bin
    tool_bin="$(find "$tool_root/extracted" -type f -name "$binary_name" | head -n 1)"
    [[ -n "$tool_bin" ]] || {
      echo "Pinned $tool_key archive did not contain the expected binary." >&2
      exit 1
    }
    chmod +x "$tool_bin"
    printf '%s\n' "$tool_bin" >"$bin_record"
  fi

  local tool_bin
  tool_bin="$(cat "$bin_record")"
  [[ "$("$tool_bin" "$version_flag")" == "$expected_version_output" ]]
}

install_pinned_tool \
  swiftlint \
  swiftlint \
  "$SWIFTLINT_VERSION" \
  "$SWIFTLINT_SHA256" \
  "https://github.com/realm/SwiftLint/releases/download/$SWIFTLINT_VERSION/portable_swiftlint.zip" \
  portable_swiftlint.zip \
  version \
  "$SWIFTLINT_VERSION"

install_pinned_tool \
  swiftformat \
  swiftformat \
  "$SWIFTFORMAT_VERSION" \
  "$SWIFTFORMAT_SHA256" \
  "https://github.com/nicklockwood/SwiftFormat/releases/download/$SWIFTFORMAT_VERSION/swiftformat.zip" \
  swiftformat.zip \
  --version \
  "$SWIFTFORMAT_VERSION"

install_pinned_tool \
  xcodegen \
  xcodegen \
  "$XCODEGEN_VERSION" \
  "$XCODEGEN_SHA256" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip" \
  xcodegen.zip \
  --version \
  "Version: $XCODEGEN_VERSION"

XCODEGEN_BIN="$(cat "$REPOSITORY_ROOT/.build-tools/xcodegen-$XCODEGEN_VERSION/bin-path")"

(
  cd "$REPOSITORY_ROOT/ios"
  "$XCODEGEN_BIN" generate --spec project.yml
  GENERATED_LOCK="SleepParalysisCompanion.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
  mkdir -p "$(dirname "$GENERATED_LOCK")"
  cp Package.resolved "$GENERATED_LOCK"
  xcodebuild \
    -project SleepParalysisCompanion.xcodeproj \
    -resolvePackageDependencies \
    -clonedSourcePackagesDirPath .generated/SourcePackages
  cmp Package.resolved "$GENERATED_LOCK"
  xcodebuild -project SleepParalysisCompanion.xcodeproj -list
)
