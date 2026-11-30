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
/// If the worklet dies or its session fails, the calls in flight throw the error that ended
/// it and the next call starts a new worklet. A new worklet has no wallet: call
/// `initializeWDK` again.
/// An instance can be used from any task. Releasing the last reference to it stops its
/// worklet.
public final class WdkCore: @unchecked Sendable {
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
        case resetWdkWallets = 10

        /// Whether the command changes the wallet the worklet holds. Such commands are sent
        /// one after another; the others are sent as they come.
        var changesWallet: Bool {
            switch self {
            case .initializeWDK, .registerWallet, .registerProtocol, .resetWdkWallets, .dispose:
                return true
            case .workletStart, .callMethod, .generateEntropyAndEncrypt, .getMnemonicFromEntropy,
                 .getSeedAndEntropyFromMnemonic:
                return false
            }
        }
    }

    /// A worklet of this instance: its start, which is running or has ended.
    private struct StartedWorklet {
        /// Tells the worklets of one instance apart.
        let id: Int
        let session: Task<WdkSession, Error>
    }

    /// The code reported for an error the worklet sent without one.
    private static let unknownErrorCode = "UNKNOWN"

    private let start: WdkWorkletStart

    // The three below are only read and written while `lock` is held.
    private var worklet: StartedWorklet?
    private var startedWorklets = 0
    private var lastWalletChange: Task<Void, Never>?
    private let lock = NSLock()

    /// Creates a core that gets its worklet from `start`.
    ///
    /// The worklet is started by the first call made on the instance. If `start` throws,
    /// that call throws the same error and the next call runs `start` again.
    /// - Parameter start: Starts a worklet and returns its session. It runs once per worklet:
    ///   on the first call, and again on the first call after a worklet stopped.
    public init(start: @escaping WdkWorkletStart) {
        self.start = start
    }

    deinit {
        guard let worklet else { return }

        Self.stop(worklet)
    }

    /// Stops a worklet without waiting for it.
    /// Through the IPC handle, which lets the worklet stop by itself and only kills it if
    /// it does not. A start that is still running is waited for, so its worklet is stopped too.
    private static func stop(_ worklet: StartedWorklet) {
        Task {
            guard let session = try? await worklet.session.value else { return }
            await session.ipc.terminate()
        }
    }

    /// Returns the worklet of the instance, starting one if it has none.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func currentWorklet() -> StartedWorklet {
        lock.lock()
        defer { lock.unlock() }

        if let worklet { return worklet }

        startedWorklets += 1
        let id = startedWorklets
        let session = Task<WdkSession, Error> { [start, weak self] in
            // The core registers no handler yet: the worklet sends it nothing but answers.
            let session = try await start { _ in }

            // When the session ends, because the worklet died or sent what is not a valid
            // message, the worklet is forgotten, so that the next call starts a new one, and
            // stopped in case it is still running.
            Task { [weak self] in
                _ = try? await session.rpc.wait()
                self?.forget(id)
                await session.ipc.terminate()
            }
            return session
        }
        let started = StartedWorklet(id: id, session: session)
        worklet = started
        return started
    }

    /// Returns the worklet of the instance, if it has one, and leaves the instance without.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func takeWorklet() -> StartedWorklet? {
        lock.lock()
        defer { lock.unlock() }

        let taken = worklet
        worklet = nil
        return taken
    }

    /// Forgets the worklet with this identifier, unless a newer one already replaced it.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func forget(_ id: Int) {
        lock.lock()
        defer { lock.unlock() }

        if worklet?.id == id {
            worklet = nil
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

    /// Sends a request to the worklet, starting the worklet exactly once even when multiple
    /// callers race on the first call, and returns the bytes of the answer.
    /// A failed start is not kept: the callers that were waiting for it receive its error,
    /// and the next call starts a new one.
    private func request(_ command: Command, data: Data) async throws -> Data? {
        let worklet = currentWorklet()
        let session: WdkSession
        do {
            session = try await worklet.session.value
        } catch {
            forget(worklet.id)
            throw error
        }

        do {
            return try await session.rpc.request(command.rawValue, data: data)
        } catch let error as RPCRemoteError {
            throw Self.rpcError(from: error)
        } catch let error as CancellationError {
            throw error
        } catch {
            // Any other error is the one that ended the session. The worklet is forgotten
            // here too, not only when the end of its session is noticed, so that the call
            // made right after this one already gets a new worklet.
            forget(worklet.id)
            Self.stop(worklet)
            throw WDKError.ipcError(String(describing: error))
        }
    }

    /// Sends a request that changes the wallet, once the answers of the ones made before it
    /// on this instance have arrived. Two of them sent at the same time would be handled by
    /// the worklet at the same time, with a wallet in a state nobody knows.
    private func requestInOrder(_ command: Command, data: Data) async throws -> Data? {
        let request = queueWalletChange(command, data: data)

        return try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            request.cancel()
        }
    }

    /// Queues a request behind the last one that changes the wallet.
    /// Synchronous so that NSLock is never held across a suspension point.
    private func queueWalletChange(_ command: Command, data: Data) -> Task<Data?, Error> {
        lock.lock()
        defer { lock.unlock() }

        let earlier = lastWalletChange
        let request = Task<Data?, Error> {
            await earlier?.value
            return try await self.request(command, data: data)
        }
        lastWalletChange = Task { _ = try? await request.value }
        return request
    }

    /// Send a command to the worklet and await its response.
    /// Multiple concurrent calls are supported -- each gets its own response.
    private func call(_ command: Command, params: [String: Any]) async throws -> [String: Any] {
        let requestData = try JSONSerialization.data(withJSONObject: params, options: [])

        let responseData = command.changesWallet
            ? try await requestInOrder(command, data: requestData)
            : try await request(command, data: requestData)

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

    /// Stop the worklet and wait for it to end.
    /// The calls that wait for an answer throw. The instance stays usable: the next call
    /// starts a new worklet, which has no wallet.
    /// To lock or switch a wallet, `dispose()` is enough and keeps the worklet running.
    /// - Returns: The exit code of the worklet, or `nil` if none was running or it reported none
    @discardableResult
    public func shutdown() async -> Int32? {
        // A start that is still running is waited for, so its worklet is stopped too.
        guard let stopping = takeWorklet(), let session = try? await stopping.session.value else {
            return nil
        }

        return await session.ipc.terminate()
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

    /// Dispose the wallets of some networks and register them again with a new configuration,
    /// on an already initialized WDK instance. The seed, the other wallets and the modules
    /// are kept.
    /// - Parameter config: WDK configuration JSON string, holding only the networks to reset
    /// - Throws: `WDKError.rpcError` with the code `WDK_MANAGER_INIT` if the WDK is not
    ///   initialized or the bundle has no wallet for a network, `BAD_REQUEST` if the config
    ///   is not valid or names no network, `WALLET_ERROR` if a wallet throws.
    public func resetWallets(config: String) async throws {
        _ = try await call(.resetWdkWallets, params: [
            "config": config
        ])
    }

    /// Dispose the WDK instance and clean up resources.
    ///
    /// - Parameter blockchains: The blockchains to dispose. Pass a non-empty
    ///   array to release only those blockchains while keeping the WDK instance
    ///   alive. Omit to wipe the seed and every registered wallet. The worklet
    ///   keeps running, ready for `initializeWDK`; `shutdown()` stops it.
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
