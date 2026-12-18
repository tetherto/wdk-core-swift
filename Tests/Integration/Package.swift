// swift-tools-version: 5.10

import PackageDescription

// The tests of WdkCore against a real worklet. They are a package of their own because they
// depend on the worklet package the bundler generates (wdk-worklet, next to this file), which
// the manifest of WdkCore cannot name: it does not exist in a consumer's checkout, and it brings
// bare-kit-swift. Run them with Scripts/test-with-frameworks.sh, which generates the package.
let package = Package(
    name: "WdkCoreIntegration",
    platforms: [
        .macOS(.v13)
    ],
    dependencies: [
        // The generated package names wdk-core-swift by URL and version. This path takes its
        // place, so the tests run the sources of this checkout.
        .package(name: "wdk-core-swift", path: "../.."),
        .package(path: "wdk-worklet")
    ],
    targets: [
        .testTarget(
            name: "WdkCoreIntegrationTests",
            dependencies: [
                .product(name: "WdkCore", package: "wdk-core-swift"),
                .product(name: "WdkWorklet", package: "wdk-worklet"),
            ]
        ),
    ]
)
