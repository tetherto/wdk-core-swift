// Copyright 2026 Tether Operations Limited
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
import Foundation
import PackagePlugin

/// The command `swift package generate-wdk-worklet`.
///
/// Run on a package that depends on wdk-core-swift and has a `wdk.config.js` in its root:
///
///     swift package --allow-writing-to-package-directory --allow-network-connections all \
///       generate-wdk-worklet [--target <name>] [--generate-only]
///
/// 1. Runs js/scripts/bootstrap-app.sh of this package on the root of that package. It installs
///    the pinned JavaScript toolchain into `.wdk` and writes the Swift package `wdk-worklet`.
/// 2. Adds `wdk-worklet` to the dependencies of the package's manifest and its product
///    `WdkWorklet` to a target. What is already there is left alone.
///
/// Afterwards the target writes `import WdkWorklet` and `WdkCore()`.
@main
struct GenerateWdkWorklet: CommandPlugin {
    /// The folder the generation script writes the package to, and the name of the package.
    /// Mirrors PACKAGE_DIR_NAME in js/scripts/bootstrap-app.sh.
    private static let packageName = "wdk-worklet"

    /// The product of the generated package.
    private static let productName = "WdkWorklet"

    /// The folder the generation script keeps its toolchain in.
    /// Mirrors WORK_DIR_NAME in js/scripts/bootstrap-app.sh.
    private static let workDirectoryName = ".wdk"

    /// The checkout of wdk-core-swift this plugin was built from.
    private static let coreDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// - Throws: `PluginFailure` if an argument is not known, if the generation script or a
    ///   manifest edit fails, or if no target can be chosen for the dependency.
    func performCommand(context: PluginContext, arguments: [String]) async throws {
        var extractor = ArgumentExtractor(arguments)
        let generateOnly = extractor.extractFlag(named: "generate-only") > 0
        let targetName = extractor.extractOption(named: "target").last
        guard extractor.remainingArguments.isEmpty else {
            throw PluginFailure(
                "unexpected argument '\(extractor.remainingArguments[0])'. "
                    + "Usage: generate-wdk-worklet [--target <name>] [--generate-only]"
            )
        }

        let root = URL(fileURLWithPath: context.package.directory.string)
        let work = root.appendingPathComponent(Self.workDirectoryName)
        // Chosen before anything is generated, so a wrong or missing --target costs no install.
        let target = generateOnly ? nil : try target(named: targetName, in: context.package)

        try generate(root: root, work: work)

        guard let target else {
            print("Package.swift was left alone (--generate-only).")
            return
        }
        try addToManifest(context: context, root: root, work: work, target: target)
    }

    /// Runs the generation script on the root of the package.
    ///
    /// - Throws: `PluginFailure` if the script fails, for example without a `wdk.config.js`.
    private func generate(root: URL, work: URL) throws {
        var environment = ProcessInfo.processInfo.environment
        // The sandbox of a plugin lets it write to the package folder only, and the default
        // cache of npm is in the home folder.
        environment["npm_config_cache"] = work.appendingPathComponent("npm-cache").path

        let script = Self.coreDirectory.appendingPathComponent("js/scripts/bootstrap-app.sh")
        try run([script.path, "--app-root", root.path], in: root, environment: environment)
    }

    /// Adds the generated package to the manifest of the package, and its product to `target`.
    ///
    /// - Throws: `PluginFailure` if SwiftPM cannot edit the manifest.
    private func addToManifest(
        context: PluginContext,
        root: URL,
        work: URL,
        target: SourceModuleTarget
    ) throws {
        let hasPackage = context.package.dependencies.contains { $0.package.id == Self.packageName }
        let hasProduct = target.dependencies.contains { dependency in
            if case .product(let product) = dependency {
                return product.name == Self.productName
            }
            return false
        }

        // SwiftPM edits the manifest. It runs with folders of its own: the `swift package` that
        // runs this plugin holds the lock of the package's build folder, and the sandbox keeps
        // the user-level folders of SwiftPM out of reach.
        let swift = try context.tool(named: "swift").path.string
        let swiftpm = work.appendingPathComponent("swiftpm")
        let edit = [
            swift, "package",
            "--scratch-path", swiftpm.appendingPathComponent("build").path,
            "--cache-path", swiftpm.appendingPathComponent("cache").path,
            "--config-path", swiftpm.appendingPathComponent("configuration").path,
            "--security-path", swiftpm.appendingPathComponent("security").path,
        ]
        let environment = ProcessInfo.processInfo.environment

        if !hasPackage {
            try run(
                edit + ["add-dependency", Self.packageName, "--type", "path"],
                in: root, environment: environment
            )
        }
        if !hasProduct {
            try run(
                edit + ["add-target-dependency", Self.productName, target.name, "--package", Self.packageName],
                in: root, environment: environment
            )
        }

        if hasPackage && hasProduct {
            print("Package.swift already has \(Self.packageName) and \(Self.productName) on '\(target.name)'.")
        } else {
            print("Package.swift: added \(Self.productName) to the target '\(target.name)'.")
        }
        print("In that target: import \(Self.productName), then let wdk = WdkCore()")
    }

    /// Returns the target that gets the dependency: the one named, or the only library or
    /// executable target of the package.
    ///
    /// - Throws: `PluginFailure` if no target has that name, or if none is named and the
    ///   package does not have exactly one library or executable target.
    private func target(named name: String?, in package: Package) throws -> SourceModuleTarget {
        let modules = package.targets.compactMap { $0 as? SourceModuleTarget }
        if let name {
            guard let target = modules.first(where: { $0.name == name }) else {
                throw PluginFailure("the package has no target named '\(name)'")
            }
            return target
        }

        let candidates = modules.filter { $0.kind == .generic || $0.kind == .executable }
        guard candidates.count == 1 else {
            let names = candidates.map(\.name).sorted().joined(separator: ", ")
            throw PluginFailure(
                candidates.isEmpty
                    ? "the package has no library or executable target. Pass --target <name>."
                    : "several targets can take the dependency (\(names)). Pass --target <name>."
            )
        }
        return candidates[0]
    }

    /// Runs a command and waits for it. Its output goes to the output of the plugin.
    ///
    /// - Throws: `PluginFailure` if the command cannot start or ends with another status than 0.
    private func run(_ command: [String], in directory: URL, environment: [String: String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.currentDirectoryURL = directory
        process.environment = environment
        do {
            try process.run()
        } catch {
            throw PluginFailure("could not run \(command[0]): \(error.localizedDescription)")
        }
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let name = URL(fileURLWithPath: command[0]).lastPathComponent
            throw PluginFailure("\(name) failed with status \(process.terminationStatus), see its output above")
        }
    }
}

/// Why the command stopped.
struct PluginFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
