// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "WdkCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "WdkCore",
            targets: ["WdkCore"]
        ),
        .plugin(
            name: "GenerateWdkWorklet",
            targets: ["GenerateWdkWorklet"]
        )
    ],
    dependencies: [
        // The session with the worklet and the handle that stops it. The worklet itself comes
        // from the package the bundler generates in the app, which also brings bare-kit-swift
        // and selects its engine with a package trait. This manifest must not name
        // bare-kit-swift: on tools 5.10 it cannot select a trait, so it would turn on V8 next
        // to an app's JavaScriptCore, and that app does not build.
        .package(url: "https://github.com/holepunchto/bare-rpc-swift", from: "3.0.0"),
        .package(url: "https://github.com/holepunchto/bare-stow-host-swift", .upToNextMinor(from: "0.2.2"))
    ],
    targets: [
        .target(
            name: "WdkCore",
            dependencies: [
                .product(name: "BareRPC", package: "bare-rpc-swift"),
                .product(name: "BareStowHost", package: "bare-stow-host-swift"),
            ]
        ),
        // `swift package generate-wdk-worklet`, run on a package that depends on this one:
        // generates its worklet package from its wdk.config.js and adds it to its manifest.
        .plugin(
            name: "GenerateWdkWorklet",
            capability: .command(
                intent: .custom(
                    verb: "generate-wdk-worklet",
                    description: "Generate the WDK worklet package from wdk.config.js and add it to the package"
                ),
                permissions: [
                    .writeToPackageDirectory(
                        reason: "Writes the worklet package (wdk-worklet), its toolchain (.wdk) and the dependency in Package.swift"
                    ),
                    .allowNetworkConnections(
                        scope: .all(),
                        reason: "Installs the bundler and the WDK packages named in wdk.config.js with npm"
                    ),
                ]
            )
        ),
        // Runs without a worklet. The tests that need one are in Tests/Integration, a package
        // of its own, because they depend on the generated package.
        .testTarget(
            name: "WdkCoreTests",
            dependencies: [
                "WdkCore",
                .product(name: "BareRPC", package: "bare-rpc-swift"),
                .product(name: "BareStowHost", package: "bare-stow-host-swift"),
            ]
        ),
    ]
)
