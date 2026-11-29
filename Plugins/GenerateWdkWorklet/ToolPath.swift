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

/// The search path the generation script runs with.
///
/// Xcode starts a plugin with the search path of the system, which does not hold a Node.js
/// installed with nvm, Homebrew or Volta. The user's shell has it, so when `node` is not on
/// the search path the shell is asked for its own.
enum ToolPath {
    /// The search path of a process that was given none.
    private static let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// The shell asked when the environment names none.
    private static let defaultShell = "/bin/zsh"

    /// Printed around the search path, to tell it from what the shell's own files print.
    private static let marker = "__WDK_SEARCH_PATH__"

    /// The seconds the shell gets to answer.
    private static let shellTimeout: TimeInterval = 10

    /// Returns the search path of `environment`, followed by the one of the user's shell
    /// when `node` is not on the first.
    static func withNode(_ environment: [String: String]) -> String {
        let current = environment["PATH"] ?? systemPath
        guard !holds("node", current), let shellPath = shellSearchPath(environment) else {
            return current
        }
        return current + ":" + shellPath
    }

    private static func holds(_ tool: String, _ searchPath: String) -> Bool {
        searchPath.split(separator: ":").contains { directory in
            FileManager.default.isExecutableFile(atPath: "\(directory)/\(tool)")
        }
    }

    /// Asks the user's shell for its search path. `nil` if it does not answer.
    private static func shellSearchPath(_ environment: [String: String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? defaultShell)
        // Login and interactive: version managers of Node.js are set up in the files a
        // shell reads only then.
        process.arguments = ["-l", "-i", "-c", "printf '%s%s%s' \(marker) \"$PATH\" \(marker)"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        do {
            try process.run()
        } catch {
            return nil
        }

        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + shellTimeout, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()

        let parts = String(decoding: data, as: UTF8.self).components(separatedBy: marker)
        return parts.count == 3 ? parts[1] : nil
    }
}
