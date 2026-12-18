#!/bin/bash

# Script to test the command plugin `generate-wdk-worklet`.
# Creates a package with two targets in a temporary folder, which depends on this checkout by
# path, and runs the plugin on it the way a consumer does. Needs Node.js and network access:
# the first run installs the pinned JavaScript toolchain.

set -euo pipefail

CORE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
readonly CORE_DIR
# The first Ethereum address of the mnemonic below.
readonly EXPECTED_ADDRESS="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

fail() {
  echo "test-plugin: FAILED: $*" >&2
  exit 1
}

# Runs the plugin on the consumer with the given arguments. Prints its output.
plugin() {
  swift package --allow-writing-to-package-directory --allow-network-connections all \
    generate-wdk-worklet "$@" 2>&1
}

CONSUMER="$(mktemp -d)/Consumer"
readonly CONSUMER
trap 'rm -rf "$(dirname "$CONSUMER")"' EXIT

mkdir -p "$CONSUMER/Sources/Consumer" "$CONSUMER/Sources/ConsumerKit"
cd "$CONSUMER"

cat > Package.swift <<EOF
// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Consumer",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "$CORE_DIR"),
    ],
    targets: [
        .target(name: "ConsumerKit"),
        .executableTarget(name: "Consumer"),
    ]
)
EOF

cat > wdk.config.js <<'EOF'
module.exports = {
  transport: 'bare-rpc',
  language: 'swift',
  networks: {
    ethereum: { package: '@tetherto/wdk-wallet-evm' }
  },
  options: { targets: ['darwin-arm64', 'darwin-x64'] }
}
EOF

echo "public let consumerKit = true" > Sources/ConsumerKit/ConsumerKit.swift

cat > Sources/Consumer/main.swift <<'EOF'
import WdkWorklet

let wdk = WdkCore()
let seed = try await wdk.getSeedAndEntropyFromMnemonic(
    mnemonic: "test test test test test test test test test test test junk")
try await wdk.initializeWDK(
    encryptionKey: seed.encryptionKey,
    encryptedSeed: seed.encryptedSeedBuffer,
    config: #"{"networks":{"ethereum":{"blockchain":"ethereum","config":{"chainId":1}}}}"#)
print(try await wdk.getAddress(network: "ethereum"))
EOF

cp Package.swift Package.swift.original

echo "An argument that is not known is refused..."
if output="$(plugin --unknown)"; then
  fail "the plugin accepted --unknown"
fi
grep -q "unexpected argument '--unknown'" <<<"$output" || fail "wrong message: $output"

echo "Without --target, a package with two targets is refused before anything is generated..."
if output="$(plugin)"; then
  fail "the plugin chose a target by itself"
fi
grep -q "several targets can take the dependency (Consumer, ConsumerKit). Pass --target <name>." <<<"$output" \
  || fail "wrong message: $output"
[ ! -e wdk-worklet ] || fail "the package was generated although the command was refused"

echo "--generate-only writes the package and leaves the manifest alone..."
plugin --generate-only || fail "--generate-only failed"
[ -f wdk-worklet/Package.swift ] || fail "wdk-worklet/Package.swift was not written"
[ "$(cat .wdk/.gitignore)" = "*" ] || fail ".wdk does not ignore itself"
cmp -s Package.swift Package.swift.original || fail "--generate-only changed Package.swift"

echo "--target adds the package and the product to that target..."
plugin --target Consumer || fail "the plugin failed"
grep -qF '.package(path: "wdk-worklet")' Package.swift || fail "the package is not in Package.swift"
grep -qF '.product(name: "WdkWorklet", package: "wdk-worklet")' Package.swift \
  || fail "the product is not in Package.swift"
cp Package.swift Package.swift.first

echo "A second run changes nothing..."
plugin --target Consumer || fail "the second run failed"
cmp -s Package.swift Package.swift.first || fail "the second run changed Package.swift"

echo "The consumer builds and gets an address from its worklet..."
swift build
# The addons are found through the loader path, as in Scripts/test-with-frameworks.sh.
bin="$(swift build --show-bin-path)"
address="$(DYLD_FRAMEWORK_PATH="$bin" "$bin/Consumer")"
[ "$address" = "$EXPECTED_ADDRESS" ] || fail "expected $EXPECTED_ADDRESS, got '$address'"

echo "test-plugin: passed"
