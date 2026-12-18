import Foundation

// Runs the project-file edit of the plugin on a project.pbxproj, for
// Scripts/test-xcode-project-edit.sh. Compiled together with
// Plugins/GenerateWdkWorklet/XcodeProjectFile.swift: a plugin cannot be imported by a test.
//
//   xcode-project-edit <project.pbxproj> <target>
//
// Prints "added" or "unchanged". Prints "refused: <why>" and exits with status 2 when the
// file is not in the shape the edit handles; the file is left as it was then.

let file = URL(fileURLWithPath: CommandLine.arguments[1])
let target = CommandLine.arguments[2]

var project = XcodeProjectFile(text: try String(contentsOf: file, encoding: .utf8))
do {
    let changed = try project.addLocalPackage(
        relativePath: "wdk-worklet", product: "WdkWorklet", toTarget: target
    )
    if changed {
        try project.text.write(to: file, atomically: true, encoding: .utf8)
    }
    print(changed ? "added" : "unchanged")
} catch let error as XcodeProjectFile.UnexpectedShape {
    print("refused: \(error)")
    exit(2)
}
