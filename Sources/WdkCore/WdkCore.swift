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

// MARK: - WdkCore

/// Swift client for WDK operations
/// Sends each call to the worklet as a bare-rpc command and returns its answer.
/// Supports concurrent calls: bare-rpc matches each answer to its request.
/// The worklet starts with the first call made on the instance. If it cannot start, that
/// call throws and the next call tries again.
/// If the session with the worklet fails, the calls in flight and every later call on the
/// instance throw the error that ended it. The instance does not recover; create a
/// new one and initialize it again.
public class WdkCore {
    /// The commands of the worklet, by their bare-rpc id.
    private enum Command: UInt {
        case workletStart = 1
        case dispose = 2
        case callMethod = 3
        case generateEntropyAndEncrypt = 4
        case getMnemonicFromEntropy = 5
        case initializeWDK = 6
        case getSeedAndEntropyFromMnemonic = 7
        case registerWallet = 8
        case registerProtocol = 9
    }

    /// The code reported for an error the worklet sent without one.
    private static let unknownErrorCode = "UNKNOWN"

    private let start: WdkWorkletStart

    private var initializationTask: Task<WdkSession, Error>?
    private let initLock = NSLock()

    /// Creates a core that gets its worklet from `start`.
    ///
    /// The worklet is started by the first call made on the instance. If `start` throws,
    /// that call throws the same error and the next call runs `start` again.
    /// - Parameter start: Starts a worklet and returns its session. It runs once, unless it
    ///   throws.
    public init(start: @escaping WdkWorkletStart) {
        self.start = start
    }

    deinit {
        guard let initializationTask else { return }

        // Through the IPC handle, which lets the worklet stop by itself and only kills it if
        // it does not. A start that is still running is waited for, so its worklet is stopped too.
        Task {
            guard let session = try? await initializationTask.value else { return }
            await session.ipc.terminate()
        }
    }

    /// Returns the shared initialization task, creating one if needed.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func resolveInitTask() -> Task<WdkSession, Error> {
        initLock.lock()
        defer { initLock.unlock() }

        if let existing = initializationTask { return existing }

        // The core registers no handler yet: the worklet sends it nothing but answers.
        let newTask = Task<WdkSession, Error> { [start] in
            try await start { _ in }
        }
        initializationTask = newTask
        return newTask
    }

    /// Returns the session with the worklet, starting the worklet exactly once
    /// even when multiple callers race on the first call.
    /// A failed start is not kept: the callers that were waiting for it
    /// receive its error, and the next call starts a new one.
    private func ensureWorkletStarted() async throws -> WdkSession {
        let task = resolveInitTask()
        do {
            return try await task.value
        } catch {
            discardInitTask(task)
            throw error
        }
    }

    /// Forgets `task` after it failed, unless a newer initialization already replaced it.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func discardInitTask(_ task: Task<WdkSession, Error>) {
        initLock.lock()
        defer { initLock.unlock() }

        if initializationTask == task {
            initializationTask = nil
        }
    }

    // MARK: - Core RPC Call

    /// Converts the error the worklet rejected a request with. Its message is the JSON of a
    /// structured error, which carries the code and the message of what was thrown.
    private static func rpcError(from error: RPCRemoteError) -> WDKError {
        let structured = error.message.data(using: .utf8)
            .flatMap { try? JSONSerialization.jsonObject(with: $0, options: []) as? [String: Any] }
        let code = structured?["code"] as? String ?? error.code

        return .rpcError(
            code: code.isEmpty ? unknownErrorCode : code,
            message: structured?["message"] as? String ?? error.message
        )
    }

    /// Send a command to the worklet and await its response.
    /// Multiple concurrent calls are supported -- each gets its own response.
    private func call(_ command: Command, params: [String: Any]) async throws -> [String: Any] {
        let session = try await ensureWorkletStarted()

        let requestData = try JSONSerialization.data(withJSONObject: params, options: [])

        let responseData: Data?
        do {
            responseData = try await session.rpc.request(command.rawValue, data: requestData)
        } catch let error as RPCRemoteError {
            throw Self.rpcError(from: error)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw WDKError.ipcError(String(describing: error))
        }

        guard let responseData,
              let result = try? JSONSerialization.jsonObject(with: responseData, options: []) as? [String: Any] else {
            throw WDKError.invalidResponse("Missing result in response")
        }

        return result
    }

    // MARK: - Public API Methods

    /// Start the worklet
    /// Note: This is called automatically on first use, but can be called explicitly
    /// to ensure the worklet is initialized before other operations.
    public func workletStart() async throws {
        _ = try await call(.workletStart, params: [:])
    }

    /// Generate entropy and encrypt it (for new wallet creation)
    /// - Parameter wordCount: Number of words for mnemonic (12 or 24)
    /// - Returns: Encrypted entropy result
    public func generateEntropyAndEncrypt(wordCount: Int) async throws -> EntropyResult {
        let result = try await call(.generateEntropyAndEncrypt, params: [
            "wordCount": wordCount
        ])

        guard let encryptionKey = result["encryptionKey"] as? String,
              let encryptedSeedBuffer = result["encryptedSeedBuffer"] as? String,
              let encryptedEntropyBuffer = result["encryptedEntropyBuffer"] as? String else {
            throw WDKError.invalidResponse("Invalid generateEntropyAndEncrypt response")
        }

        return EntropyResult(
            encryptionKey: encryptionKey,
            encryptedSeedBuffer: encryptedSeedBuffer,
            encryptedEntropyBuffer: encryptedEntropyBuffer
        )
    }

    /// Get mnemonic from encrypted entropy
    /// - Parameters:
    ///   - encryptedEntropy: Base64-encoded encrypted entropy
    ///   - encryptionKey: Base64-encoded encryption key
    /// - Returns: Mnemonic phrase
    public func getMnemonicFromEntropy(encryptedEntropy: String, encryptionKey: String) async throws -> String {
        let result = try await call(.getMnemonicFromEntropy, params: [
            "encryptedEntropy": encryptedEntropy,
            "encryptionKey": encryptionKey
        ])

        guard let mnemonic = result["mnemonic"] as? String else {
            throw WDKError.invalidResponse("Invalid getMnemonicFromEntropy response")
        }

        return mnemonic
    }

    /// Convert mnemonic phrase to encrypted seed and entropy
    /// - Parameter mnemonic: BIP39 mnemonic phrase
    /// - Returns: Encrypted seed and entropy
    public func getSeedAndEntropyFromMnemonic(mnemonic: String) async throws -> SeedAndEntropyResult {
        let result = try await call(.getSeedAndEntropyFromMnemonic, params: [
            "mnemonic": mnemonic
        ])

        guard let encryptionKey = result["encryptionKey"] as? String,
              let encryptedSeedBuffer = result["encryptedSeedBuffer"] as? String,
              let encryptedEntropyBuffer = result["encryptedEntropyBuffer"] as? String else {
            throw WDKError.invalidResponse("Invalid getSeedAndEntropyFromMnemonic response")
        }

        return SeedAndEntropyResult(
            encryptionKey: encryptionKey,
            encryptedSeedBuffer: encryptedSeedBuffer,
            encryptedEntropyBuffer: encryptedEntropyBuffer
        )
    }

    /// Initialize WDK with encrypted seed
    /// - Parameters:
    ///   - encryptionKey: Base64-encoded encryption key
    ///   - encryptedSeed: Base64-encoded encrypted seed
    ///   - config: WDK configuration JSON string
    public func initializeWDK(encryptionKey: String, encryptedSeed: String, config: String) async throws {
        _ = try await call(.initializeWDK, params: [
            "encryptionKey": encryptionKey,
            "encryptedSeed": encryptedSeed,
            "config": config
        ])
    }

    /// Call any method on a WDK account
    /// - Parameters:
    ///   - methodName: The method name to call (e.g., "getAddress", "getBalance")
    ///   - network: Network name (e.g., "ethereum", "polygon")
    ///   - accountIndex: Account index (default: 0)
    ///   - args: Optional arguments as JSON string
    ///   - options: Optional options as JSON string
    /// - Returns: Result as Any (can be String, Number, Array, Dictionary, etc.), parsed from
    ///   the JSON the worklet answers with
    public func callMethod(
        methodName: String,
        network: String,
        accountIndex: Int = 0,
        args: String? = nil,
        options: String? = nil
    ) async throws -> Any {
        var params: [String: Any] = [
            "methodName": methodName,
            "network": network,
            "accountIndex": accountIndex
        ]

        if let args = args {
            params["args"] = args
        }

        if let options = options {
            params["options"] = options
        }

        let result = try await call(.callMethod, params: params)

        // The worklet sends the result of the method as JSON text.
        guard let resultJSON = result["result"] as? String,
              let methodResult = try? JSONSerialization.jsonObject(
                with: Data(resultJSON.utf8), options: [.fragmentsAllowed]
              ) else {
            throw WDKError.invalidResponse("Invalid callMethod response")
        }

        return methodResult
    }

    /// Register additional wallet(s) to an already initialized WDK instance
    /// - Parameter config: Wallet configuration JSON string
    public func registerWallet(config: String) async throws -> [String] {
        let result = try await call(.registerWallet, params: [
            "config": config
        ])

        guard let blockchainsString = result["blockchains"] as? String else {
            throw WDKError.invalidResponse("Invalid registerWallet response")
        }

        guard let data = blockchainsString.data(using: .utf8),
              let blockchains = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            throw WDKError.invalidResponse("Invalid blockchains format")
        }

        return blockchains
    }

    /// Register protocol to an already initialized WDK instance
    /// - Parameter config: Protocol configuration JSON string
    public func registerProtocol(config: String) async throws {
        _ = try await call(.registerProtocol, params: [
            "config": config
        ])
    }

    /// Dispose the WDK instance and clean up resources.
    ///
    /// - Parameter blockchains: The blockchains to dispose. Pass a non-empty
    ///   array to release only those blockchains while keeping the WDK instance
    ///   alive. Omit to wipe the seed and every registered wallet. The worklet
    ///   keeps running; see Known Limitations in the README.
    public func dispose(blockchains: [String] = []) async throws {
        var params: [String: Any] = [:]
        if !blockchains.isEmpty {
            params["blockchains"] = blockchains
        }
        _ = try await call(.dispose, params: params)
    }

    // MARK: - Convenience Methods

    /// Get account address
    /// - Parameters:
    ///   - network: Network name
    ///   - accountIndex: Account index
    /// - Returns: Account address
    public func getAddress(network: String, accountIndex: Int = 0) async throws -> String {
        let result = try await callMethod(
            methodName: "getAddress",
            network: network,
            accountIndex: accountIndex
        )

        guard let address = result as? String else {
            throw WDKError.invalidResponse("Invalid address format")
        }

        return address
    }

    /// Get account balance
    /// - Parameters:
    ///   - network: Network name
    ///   - accountIndex: Account index
    /// - Returns: Balance as string
    public func getBalance(network: String, accountIndex: Int = 0) async throws -> String {
        let result = try await callMethod(
            methodName: "getBalance",
            network: network,
            accountIndex: accountIndex
        )

        guard let balance = result as? String else {
            throw WDKError.invalidResponse("Invalid balance format")
        }

        return balance
    }
}
