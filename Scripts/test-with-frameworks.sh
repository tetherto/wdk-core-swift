#!/bin/bash

# Script to run the WdkCore tests.
# Runs the unit tests of the package, which need no worklet, then generates the worklet
# package of Tests/Integration and runs the tests against it.
#
# Arguments are passed to both `swift test` runs, for example --filter <name>.
#
# Environment:
#   WDK_TEST_CONFIG   Worklet configuration in Tests/Integration (default: wdk.config.js, which
#                     runs on V8). Set it to wdk.config.javascriptcore.js for JavaScriptCore.

set -e

cd "$(dirname "$0")/.."

echo "Running WdkCore unit tests..."
swift test "$@"

# Generates Tests/Integration/wdk-worklet from the configuration in Tests/Integration, the
# same way an app does. It returns at once when the package is already up to date.
js/scripts/bootstrap-app.sh --app-root Tests/Integration --config "${WDK_TEST_CONFIG:-wdk.config.js}"

cd Tests/Integration

echo "Running WdkCore tests against the worklet..."

# The bundle loads each native addon as a framework, by name. In an app Xcode embeds them; a
# test run finds them through the loader path, in the build folder SwiftPM copies them to.
# `swift` is run by its real path because macOS drops DYLD_ variables for /usr/bin/swift.
swift build --build-tests
DYLD_FRAMEWORK_PATH="$(swift build --show-bin-path)" "$(xcrun --find swift)" test "$@"
