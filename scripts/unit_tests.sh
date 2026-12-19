#!/usr/bin/env bash
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPOSITORY_ROOT/scripts/simulator_destination.sh"

run_unit_tests() {
  local result_bundle="$REPOSITORY_ROOT/ios/TestResults/$1.xcresult"
  local test_selection="$2"
  rm -rf "$result_bundle"
  xcodebuild \
    -project "$REPOSITORY_ROOT/ios/SleepParalysisCompanion.xcodeproj" \
    -scheme SPC-Development \
    -configuration Development \
    -destination "$SIMULATOR_DESTINATION" \
    -derivedDataPath "$REPOSITORY_ROOT/ios/.generated/DerivedData" \
    -parallel-testing-enabled NO \
    -resultBundlePath "$result_bundle" \
    GCC_TREAT_WARNINGS_AS_ERRORS=YES \
    test "$test_selection"
}

# A new simulator's first app process can connect to the App Store sandbox before
# SKTestSession registers the local catalog. Relaunch after registering the fixture.
run_unit_tests StoreKitPreparation \
  -only-testing:SPCUnitTests/StoreKitEntitlementIntegrationTests/testPrepareStoreKitCatalog
run_unit_tests Unit -only-testing:SPCUnitTests
