#!/bin/bash

# Script to test the edit the plugin makes to an Xcode project file.
# Runs it on a copy of Tests/XcodeProjectEdit/Fixtures/xcode-template, a project as the iOS app
# template of Xcode 26.3 writes it. Its app imports WdkWorklet, so it builds for the iOS
# simulator only once the package is in the project and its product on the target. The package
# is a stand-in with one constant; no worklet is generated and nothing is downloaded.
#
# The fixture is kept in the repository because only Xcode's "New Project" can write it.

set -euo pipefail

CORE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
readonly CORE_DIR

fail() {
  echo "test-xcode-project-edit: FAILED: $*" >&2
  exit 1
}

# Builds the app of the fixture for the iOS simulator. The output goes to build.log.
build_app() {
  xcodebuild -project App.xcodeproj -scheme App -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$WORK/DerivedData" CODE_SIGNING_ALLOWED=NO build > build.log 2>&1
}

WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

readonly EDIT="$WORK/xcode-project-edit"
xcrun swiftc -o "$EDIT" \
  "$CORE_DIR/Plugins/GenerateWdkWorklet/XcodeProjectFile.swift" \
  "$CORE_DIR/Tests/XcodeProjectEdit/main.swift"

cp -R "$CORE_DIR/Tests/XcodeProjectEdit/Fixtures/xcode-template" "$WORK/app"
cd "$WORK/app"
readonly PROJECT=App.xcodeproj/project.pbxproj

# The stand-in for the generated package.
mkdir -p wdk-worklet/Sources/WdkWorklet
cat > wdk-worklet/Package.swift <<'EOF'
// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WdkWorklet",
    products: [.library(name: "WdkWorklet", targets: ["WdkWorklet"])],
    targets: [.target(name: "WdkWorklet")]
)
EOF
echo 'public let workletStub = "stub"' > wdk-worklet/Sources/WdkWorklet/Stub.swift

echo "Before the edit the app does not build: it cannot find WdkWorklet..."
if build_app; then
  fail "the app builds without the package, so this test proves nothing"
fi
grep -q "Unable to resolve module dependency: 'WdkWorklet'" build.log \
  || { tail -n 30 build.log >&2; fail "the app fails to build for another reason"; }

echo "The edit adds the package and its product to the target..."
[ "$("$EDIT" "$PROJECT" App)" = "added" ] || fail "the first run did not add the package"
cp "$PROJECT" first.pbxproj

echo "A second run changes nothing..."
[ "$("$EDIT" "$PROJECT" App)" = "unchanged" ] || fail "the second run did not report 'unchanged'"
cmp -s "$PROJECT" first.pbxproj || fail "the second run changed the project file"

echo "With the edit the app builds..."
build_app || { tail -n 30 build.log >&2; fail "the app does not build with the edited project"; }

echo "A target the project does not have is refused and the file is left alone..."
if output="$("$EDIT" "$PROJECT" Missing)"; then
  fail "the edit accepted a target the project does not have"
fi
[ "$output" = "refused: expected one target named 'Missing' in the project file, found 0" ] \
  || fail "wrong message: $output"
cmp -s "$PROJECT" first.pbxproj || fail "the refused edit changed the project file"

echo "A file that is not a project file is refused and left alone..."
echo "not a project" > "$WORK/other.pbxproj"
if output="$("$EDIT" "$WORK/other.pbxproj" App)"; then
  fail "the edit accepted a file that is not a project file"
fi
[ "$output" = "refused: the file names no root object" ] || fail "wrong message: $output"
[ "$(cat "$WORK/other.pbxproj")" = "not a project" ] || fail "the refused edit changed the file"

echo "test-xcode-project-edit: passed"
