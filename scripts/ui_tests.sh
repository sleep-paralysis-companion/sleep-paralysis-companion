#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPOSITORY_ROOT/scripts/simulator_destination.sh"

rm -rf "$REPOSITORY_ROOT/ios/TestResults/UI.xcresult"
xcodebuild \
  -project "$REPOSITORY_ROOT/ios/SleepParalysisCompanion.xcodeproj" \
  -scheme SPC-Development \
  -configuration Development \
  -destination "$SIMULATOR_DESTINATION" \
  -derivedDataPath "$REPOSITORY_ROOT/ios/.generated/DerivedData" \
  -parallel-testing-enabled NO \
  -resultBundlePath "$REPOSITORY_ROOT/ios/TestResults/UI.xcresult" \
  GCC_TREAT_WARNINGS_AS_ERRORS=YES \
  test \
  -only-testing:SPCUITests \
  -skip-testing:SPCUITests/ApplicationLaunchUITests/testVisualShowcaseJourney
