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

/// The text of a `project.pbxproj`, and the one change the plugin makes to it: adding a local
/// Swift package and linking one of its products to a target.
///
/// Xcode gives a plugin no way to change a project, so this writes what Xcode itself writes
/// for "Add Local Package": a package reference, a product dependency, a build file, and their
/// entries in the project, the target and the target's Frameworks phase. It handles the file
/// as Xcode writes it, and changes nothing when it finds another shape.
struct XcodeProjectFile {
    /// Why the file was not changed: a part of it is not where Xcode puts it.
    struct UnexpectedShape: Error, CustomStringConvertible {
        let description: String
    }

    /// The text of the file.
    private(set) var text: String

    /// - Parameter text: The contents of a `project.pbxproj`.
    init(text: String) {
        self.text = text
    }

    /// Adds a local package to the project and links one of its products to a target.
    ///
    /// What is already there is kept: a package the project has is not added again, and a
    /// target that has the product is left alone.
    ///
    /// - Parameters:
    ///   - relativePath: The folder of the package, relative to the folder of the project.
    ///   - product: The product of the package to link.
    ///   - targetName: The name of the target that gets the product.
    /// - Returns: `false` if the target already had the product, so nothing changed.
    /// - Throws: `UnexpectedShape` if the file has no target with that name, if that target
    ///   has no Frameworks build phase, or if a part the edit needs is not in the shape Xcode
    ///   writes. `text` is unchanged then.
    @discardableResult
    mutating func addLocalPackage(
        relativePath: String,
        product: String,
        toTarget targetName: String
    ) throws -> Bool {
        var edited = self
        guard try edited.link(product, ofPackageAt: relativePath, toTarget: targetName) else {
            return false
        }
        self = edited
        return true
    }

    // MARK: - The edit

    private mutating func link(
        _ product: String,
        ofPackageAt relativePath: String,
        toTarget targetName: String
    ) throws -> Bool {
        let project = try rootObject()
        let target = try nativeTarget(named: targetName)

        let hasProduct = try entries(of: "packageProductDependencies", in: target).contains { id in
            try firstMatch(#"^\t\t\tproductName = "?\#(Self.escaped(product))"?;$"#, in: object(id)) != nil
        }
        if hasProduct {
            return false
        }

        // Every app target Xcode creates has this phase.
        guard let frameworks = try frameworksPhase(of: target) else {
            throw UnexpectedShape(description: "the target '\(targetName)' has no Frameworks build phase")
        }

        if try localPackageReference(to: relativePath) == nil {
            let reference = newIdentifier()
            let comment = #"XCLocalSwiftPackageReference "\#(relativePath)""#
            try addObject("""
                \t\t\(reference) /* \(comment) */ = {
                \t\t\tisa = XCLocalSwiftPackageReference;
                \t\t\trelativePath = "\(relativePath)";
                \t\t};
                """)
            try add("\(reference) /* \(comment) */", to: "packageReferences", of: project)
        }

        let dependency = newIdentifier()
        try addObject("""
            \t\t\(dependency) /* \(product) */ = {
            \t\t\tisa = XCSwiftPackageProductDependency;
            \t\t\tproductName = \(product);
            \t\t};
            """)
        let buildFile = newIdentifier()
        try addObject(
            "\t\t\(buildFile) /* \(product) in Frameworks */ = "
                + "{isa = PBXBuildFile; productRef = \(dependency) /* \(product) */; };"
        )
        try add("\(dependency) /* \(product) */", to: "packageProductDependencies", of: target)
        try add("\(buildFile) /* \(product) in Frameworks */", to: "files", of: frameworks)
        return true
    }

    // MARK: - Reading the file

    /// A pattern for the identifier of an object: 24 hexadecimal digits.
    private static let identifier = "[0-9A-F]{24}"

    private static func escaped(_ value: String) -> String {
        NSRegularExpression.escapedPattern(for: value)
    }

    private var wholeText: Range<String.Index> {
        text.startIndex..<text.endIndex
    }

    private func matches(_ pattern: String, in range: Range<String.Index>) throws -> [NSTextCheckingResult] {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        return regex.matches(in: text, range: NSRange(range, in: text))
    }

    private func firstMatch(_ pattern: String, in range: Range<String.Index>) throws -> NSTextCheckingResult? {
        try matches(pattern, in: range).first
    }

    private func group(_ index: Int, of match: NSTextCheckingResult) throws -> String {
        guard let range = Range(match.range(at: index), in: text) else {
            throw UnexpectedShape(description: "a value could not be read from the project file")
        }
        return String(text[range])
    }

    /// The range of an object, from the line that opens it to the line that closes it.
    private func object(_ id: String) throws -> Range<String.Index> {
        guard let head = try firstMatch(#"^\t\t\#(id)(?: /\*.*?\*/)? = \{$"#, in: wholeText),
              let start = Range(head.range, in: text)?.lowerBound,
              let end = text.range(of: "\n\t\t};", range: start..<text.endIndex) else {
            throw UnexpectedShape(description: "the object \(id) is not written over several lines")
        }
        return start..<end.upperBound
    }

    /// The identifier of the project object.
    private func rootObject() throws -> String {
        guard let root = try firstMatch(#"^\trootObject = (\#(Self.identifier))"#, in: wholeText) else {
            throw UnexpectedShape(description: "the file names no root object")
        }
        return try group(1, of: root)
    }

    /// The identifier of the only native target with this name.
    private func nativeTarget(named name: String) throws -> String {
        let head = #"^\t\t(\#(Self.identifier))(?: /\*.*?\*/)? = \{\n\t\t\tisa = PBXNativeTarget;$"#
        let targets = try matches(head, in: wholeText)
            .map { try group(1, of: $0) }
            .filter { try firstMatch(#"^\t\t\tname = "?\#(Self.escaped(name))"?;$"#, in: object($0)) != nil }
        guard targets.count == 1 else {
            throw UnexpectedShape(
                description: "expected one target named '\(name)' in the project file, found \(targets.count)"
            )
        }
        return targets[0]
    }

    /// The identifier of the reference to the local package at this path, if the project has one.
    private func localPackageReference(to relativePath: String) throws -> String? {
        let pattern = #"^\t\t(\#(Self.identifier))(?: /\*.*?\*/)? = \{\n"#
            + #"\t\t\tisa = XCLocalSwiftPackageReference;\n"#
            + #"\t\t\trelativePath = "?\#(Self.escaped(relativePath))"?;$"#
        return try firstMatch(pattern, in: wholeText).map { try group(1, of: $0) }
    }

    /// The identifier of the Frameworks phase of a target, if it has one.
    private func frameworksPhase(of target: String) throws -> String? {
        try entries(of: "buildPhases", in: target).first { phase in
            try firstMatch(#"^\t\t\tisa = PBXFrameworksBuildPhase;$"#, in: object(phase)) != nil
        }
    }

    /// The identifiers listed under a key of an object. Empty when the object has no such list.
    private func entries(of key: String, in id: String) throws -> [String] {
        guard let list = text.range(of: "\t\t\t\(key) = (\n", range: try object(id)) else {
            return []
        }
        guard let end = text.range(of: "\t\t\t);", range: list.upperBound..<text.endIndex) else {
            throw UnexpectedShape(description: "the list '\(key)' of the object \(id) is not closed")
        }
        return try matches(#"^\t\t\t\t(\#(Self.identifier))"#, in: list.upperBound..<end.lowerBound)
            .map { try group(1, of: $0) }
    }

    // MARK: - Writing the file

    /// Returns an identifier no object of the file has.
    private func newIdentifier() -> String {
        while true {
            let id = String((0..<24).map { _ in "0123456789ABCDEF".randomElement() ?? "0" })
            if !text.contains(id) {
                return id
            }
        }
    }

    /// Adds an object at the end of the objects of the file.
    private mutating func addObject(_ source: String) throws {
        guard let end = text.range(of: "\n\t};\n\trootObject = ") else {
            throw UnexpectedShape(description: "the end of the objects was not found")
        }
        text.insert(contentsOf: "\n" + source, at: end.lowerBound)
    }

    /// Adds an entry to a list of an object, and adds the list when the object has none.
    private mutating func add(_ entry: String, to key: String, of id: String) throws {
        let range = try object(id)
        if let list = text.range(of: "\t\t\t\(key) = (\n", range: range) {
            text.insert(contentsOf: "\t\t\t\t\(entry),\n", at: list.upperBound)
        } else {
            let closing = text.index(range.upperBound, offsetBy: -"\t\t};".count)
            text.insert(contentsOf: "\t\t\t\(key) = (\n\t\t\t\t\(entry),\n\t\t\t);\n", at: closing)
        }
    }
}
