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
import BareRPC
import BareStowHost

/// What the core needs from a started worklet.
public struct WdkSession: Sendable {
    /// The session that carries the commands. It must run over `ipc`, as the session of the
    /// generated package does: bare-rpc closes its transport when a session ends, and that
    /// is what stops a worklet whose session failed.
    public let rpc: RPC
    /// The handle that stops the worklet and reports its exit.
    public let ipc: BareStowHost.IPC

    /// - Parameters:
    ///   - rpc: The session that carries the commands.
    ///   - ipc: The handle that stops the worklet and reports its exit.
    public init(rpc: RPC, ipc: BareStowHost.IPC) {
        self.rpc = rpc
        self.ipc = ipc
    }
}

/// Starts a worklet and returns its session.
///
/// - Parameter register: Registers the handlers of the core on the router of the session.
///   Pass it to the `handlers` argument of the `start` function of the generated package.
public typealias WdkWorkletStart =
    @Sendable (_ register: @escaping @Sendable (CommandRouter) -> Void) async throws -> WdkSession
