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
#if canImport(XcodeProjectPlugin)
import Foundation
import PackagePlugin
import XcodeProjectPlugin

/// The command in Xcode, on an app project: right-click the project in the navigator, then
/// GenerateWdkWorklet. Xcode passes `--target <name>` for each target chosen in its dialog.
///
/// The `wdk.config.js` is read from the folder of the project file, and `wdk-worklet` is
/// written there. The product is added to the app targets among the chosen ones, or to the
/// only app target of the project when none is chosen.
extension GenerateWdkWorklet: XcodeCommandPlugin {
    /// What to do in Xcode when the project file cannot be edited.
    private static let manualStep = "Add it in Xcode: File > Add Package Dependencies… > Add Local…, "
        + "choose the folder \(packageName), and add \(productName) to the target."

    /// - Throws: `PluginFailure` if an argument is not known, if no app target can be chosen,
    ///   if the project file is not found or not in the shape Xcode writes, or if the
    ///   generation script fails.
    func performCommand(context: XcodePluginContext, arguments: [String]) throws {
        let options = try Options(arguments)
        let project = context.xcodeProject
        let root = URL(fileURLWithPath: project.directory.string)

        guard !options.generateOnly else {
            try generate(root: root)
            print("The project was left alone (--generate-only).")
            return
        }

        // Both are found before anything is generated, so a project the command cannot
        // change costs no install.
        let targets = try appTargets(named: options.targetNames, in: project)
        let file = try projectFile(of: project, in: root)

        try generate(root: root)

        var contents = XcodeProjectFile(text: try String(contentsOf: file, encoding: .utf8))
        var added: [String] = []
        do {
            for target in targets
            where try contents.addLocalPackage(
                relativePath: Self.packageName, product: Self.productName, toTarget: target
            ) {
                added.append(target)
            }
        } catch let error as XcodeProjectFile.UnexpectedShape {
            throw PluginFailure("the project file was left alone: \(error). \(Self.manualStep)")
        }

        if added.isEmpty {
            print("The project already has \(Self.productName) on \(targets.joined(separator: ", ")).")
        } else {
            try contents.text.write(to: file, atomically: true, encoding: .utf8)
            print("Project: added \(Self.packageName) and its product \(Self.productName) to \(added.joined(separator: ", ")).")
        }
        print(Self.usageHint)
    }

    /// Returns the names of the app targets that get the product: those among `names`, or the
    /// only app target of the project when no name is given.
    ///
    /// - Throws: `PluginFailure` if none of the named targets is an app, or if no target is
    ///   named and the project does not have exactly one app target.
    private func appTargets(named names: [String], in project: XcodeProject) throws -> [String] {
        let apps = project.targets
            .filter { target in
                if case .application = target.product?.kind {
                    return true
                }
                return false
            }
            .map(\.displayName)

        if !names.isEmpty {
            let chosen = apps.filter(names.contains)
            guard !chosen.isEmpty else {
                throw PluginFailure(
                    "none of the chosen targets (\(names.joined(separator: ", "))) is an app target"
                )
            }
            return chosen
        }

        guard apps.count == 1 else {
            throw PluginFailure(
                apps.isEmpty
                    ? "the project has no app target"
                    : "the project has several app targets (\(apps.sorted().joined(separator: ", "))). Choose one."
            )
        }
        return apps
    }

    /// Returns the `project.pbxproj` of the project.
    ///
    /// - Throws: `PluginFailure` if `root` holds no project file with the name of the project.
    private func projectFile(of project: XcodeProject, in root: URL) throws -> URL {
        let file = root.appendingPathComponent("\(project.displayName).xcodeproj/project.pbxproj")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw PluginFailure("no project file at \(file.path). \(Self.manualStep)")
        }
        return file
    }
}
#endif
