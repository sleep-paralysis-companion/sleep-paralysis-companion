#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPOSITORY_ROOT/scripts/simulator_destination.sh"

RESULT_DIR="$REPOSITORY_ROOT/ios/TestResults"
RESULT_BUNDLE="$RESULT_DIR/UI.xcresult"
RETRY_BUNDLE="$RESULT_DIR/UI-LaunchRetry.xcresult"

run_ui_tests() {
  local result_bundle="$1"
  shift
  xcodebuild \
    -project "$REPOSITORY_ROOT/ios/SleepParalysisCompanion.xcodeproj" \
    -scheme SPC-Development \
    -configuration Development \
    -destination "$SIMULATOR_DESTINATION" \
    -derivedDataPath "$REPOSITORY_ROOT/ios/.generated/DerivedData" \
    -parallel-testing-enabled NO \
    -resultBundlePath "$result_bundle" \
    GCC_TREAT_WARNINGS_AS_ERRORS=YES \
    test "$@"
}

rm -rf "$RESULT_BUNDLE" "$RETRY_BUNDLE"
status=0
run_ui_tests "$RESULT_BUNDLE" \
  -only-testing:SPCUITests \
  -skip-testing:SPCUITests/ApplicationLaunchUITests/testVisualShowcaseJourney || status=$?
[[ "$status" -ne 0 ]] || exit 0

# A hosted simulator can lose the app process handle before XCTest reaches an assertion.
# Retry only those failed selectors once and retain both result bundles.
launch_failures="$(xcrun xcresulttool get test-results summary --path "$RESULT_BUNDLE" | jq -er '
  .failedTests as $failed
  | select($failed > 0 and .skippedTests == 0)
  | .testFailures as $issues
  | select(all($issues[];
      .targetName == "SPCUITests"
      and (.testIdentifierString | test("^[A-Za-z0-9_]+/[A-Za-z0-9_]+\\(\\)$"))
      and (.failureText | contains("Failed to get launch progress")
                        and contains("did not return a process handle nor launch error")
                        and contains("No such process"))))
  | [$issues[].testIdentifierString | sub("\\(\\)$"; "")] | unique
  | select(length == $failed) | .[]
')" || exit "$status"

retry_args=()
while IFS= read -r selector; do
  retry_args+=("-only-testing:SPCUITests/$selector")
done <<< "$launch_failures"
echo "Retrying ${#retry_args[@]} UI test(s) after the simulator failed to return an app process handle."
run_ui_tests "$RETRY_BUNDLE" "${retry_args[@]}"
xcrun xcresulttool get test-results summary --path "$RETRY_BUNDLE" | jq -e \
  --argjson expected "${#retry_args[@]}" \
  '.passedTests == $expected and .failedTests == 0 and .skippedTests == 0'
