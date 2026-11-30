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

/// The worklet of one core: started by the first call that needs it, and replaced by the next
/// call once it was stopped or its session has ended.
actor CurrentWorklet {
    /// A worklet, by its start, which is running or has ended.
    typealias Starting = Task<WdkSession, Error>

    private let start: WdkWorkletStart
    private var starting: Starting?
    private var lastWalletChange: Task<Void, Never>?

    /// - Parameter start: Starts a worklet and returns its session. It runs once per worklet.
    init(start: @escaping WdkWorkletStart) {
        self.start = start
    }

    /// Returns the worklet in use, starting one if there is none.
    /// Callers that race on the first call get the same worklet.
    func current() -> Starting {
        if let starting { return starting }

        // The core registers no handler yet: the worklet sends it nothing but answers.
        let starting = Starting { [start] in try await start { _ in } }
        self.starting = starting

        // When its session ends, because the worklet died or sent what is not a valid message,
        // the worklet is forgotten, so that the next call starts a new one. It needs no stop
        // here: bare-rpc closes its transport when a session ends, which stops the worklet.
        Task { [weak self] in
            guard let session = try? await starting.value else { return }
            _ = try? await session.rpc.wait()
            await self?.forget(starting)
        }
        return starting
    }

    /// Forgets this worklet, unless a newer one already replaced it.
    func forget(_ ended: Starting) {
        if starting == ended { starting = nil }
    }

    /// Stops the worklet in use and waits for it to end.
    /// Through the IPC handle, which lets the worklet stop by itself and only kills it if it
    /// does not. A start that is still running is waited for, so its worklet is stopped too.
    /// - Returns: The exit code of the worklet, or `nil` if there was none or it reported none
    func stop() async -> Int32? {
        guard let starting else { return nil }

        self.starting = nil
        guard let session = try? await starting.value else { return nil }
        return await session.ipc.terminate()
    }

    /// Runs `change` once the wallet changes queued before it have ended, whether they
    /// succeeded or not.
    func queue(_ change: @escaping @Sendable () async throws -> Data?) -> Task<Data?, Error> {
        let earlier = lastWalletChange
        let queued = Task {
            await earlier?.value
            return try await change()
        }
        lastWalletChange = Task { _ = try? await queued.value }
        return queued
    }
}
