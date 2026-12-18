#!/bin/bash
# Builds and tests the ReosSDK package on an iOS simulator. Runs on a Mac.
#
# Env:
#   SIM_UDID      simulator to use (default: the newest available iPhone)
#   ONLY_TESTING  e.g. ReosSDKTests/BridgeTests
#   DERIVED_DATA  default build/dd
set -euo pipefail
cd "$(dirname "$0")/.."

UDID="${SIM_UDID:-$(bash scripts/pick-simulator.sh)}"
[ -n "$UDID" ] || { echo "FATAL: no available iPhone simulator"; exit 91; }
echo ">> simulator $UDID"
# Boot before xcodebuild and wait until it is fully up: a cold boot on a
# CI runner is slow, and tests should not run while it is still settling.
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true

ONLY=()
[ -n "${ONLY_TESTING:-}" ] && ONLY=("-only-testing:${ONLY_TESTING}")
mkdir -p build
rm -rf build/Result.xcresult
set +e
xcodebuild test \
  -scheme ReosSDK \
  -destination "platform=iOS Simulator,id=$UDID" \
  -derivedDataPath "${DERIVED_DATA:-build/dd}" \
  -resultBundlePath build/Result.xcresult \
  ${ONLY[@]+"${ONLY[@]}"} \
  CODE_SIGNING_ALLOWED=NO 2>&1 | tee build/xcodebuild-test.log | grep -E '(error:|warning: .*ReosSDK|Test Case .* failed|Executed|\*\* TEST)'
rc=${PIPESTATUS[0]}
set -e
if [ -d build/Result.xcresult ]; then
  echo "---- test summary ----"
  xcrun xcresulttool get test-results summary --path build/Result.xcresult 2>/dev/null | sed -n '1,40p' || true
fi
exit "$rc"
