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

// MARK: - WdkCore

/// Swift client for WDK operations
/// Sends each call to the worklet as a bare-rpc command and returns its answer.
/// Supports concurrent calls: bare-rpc matches each answer to its request.
/// The worklet starts with the first call made on the instance. If it cannot start, that
/// call throws and the next call tries again.
/// If the worklet dies or its session fails, the calls in flight and the wallet changes that
/// wait for their turn throw `WDKError.workletStopped`, and the next call starts a new
/// worklet. A new worklet has no wallet: call `initializeWDK` again.
/// An instance can be used from any task. Releasing the last reference to it stops its
/// worklet.
public final class WdkCore: Sendable {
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
        case callModule = 11
        /// Sent by the worklet, as an event.
        case moduleEvent = 12

        /// Whether the command changes the wallet the worklet holds. Such commands are sent
        /// one after another; the others are sent as they come.
        var changesWallet: Bool {
            switch self {
            case .initializeWDK, .registerWallet, .registerProtocol, .resetWdkWallets, .dispose:
                return true
            case .workletStart, .callMethod, .generateEntropyAndEncrypt, .getMnemonicFromEntropy,
                 .getSeedAndEntropyFromMnemonic, .callModule, .moduleEvent:
                return false
            }
        }
    }

    /// The seconds a read call waits for its answer unless the call says otherwise.
    /// The calls that change the wallet have no deadline, and neither has `callMethod` unless
    /// it is given one: a method can move funds, and in that case is safer to wait or send a cancel while checking on the indexer before resubmiting or displaying a failure for a end consumer.
    public static let defaultReadTimeout: TimeInterval = 30

    /// The number of events a stream of `moduleEvents` keeps while nobody reads it.
    public static let moduleEventBufferSize = 256

    private let worklet: CurrentWorklet
    private let listeners = ModuleEventListeners()

    /// Creates a core that gets its worklet from `start`.
    ///
    /// The worklet is started by the first call made on the instance. If `start` throws,
    /// that call throws `WDKError.workletStopped` and the next call runs `start` again.
    /// - Parameter start: Starts a worklet and returns its session. It runs once per worklet:
    ///   on the first call, and again on the first call after a worklet stopped.
    public init(start: @escaping WdkWorkletStart) {
        worklet = CurrentWorklet(start: start) { [listeners] router in
            router.on(event: Command.moduleEvent.rawValue) { event in
                // An event the core cannot read is dropped: an error thrown here would end
                // the session.
                guard let data = event.data,
                      let moduleEvent = try? JSONDecoder().decode(WdkModuleEvent.self, from: data) else {
                    return
                }
                await listeners.send(moduleEvent)
            }
        }
    }

    deinit {
        // Nothing else stops the worklet of a core that is released, or ends its streams.
        Task { [worklet, listeners] in
            await listeners.finish()
            _ = await worklet.stop()
        }
    }

    // MARK: - Core RPC Call

    /// Sends a request to `starting`, the worklet the call was made on, and returns the bytes
    /// of the answer.
    /// A failed start is not kept: the callers that were waiting for it receive its error,
    /// and the next call starts a new one.
    /// The deadline counts from the moment the request is sent: the start of the worklet has
    /// its own.
    private func request(
        _ command: Command,
        data: Data,
        timeout: TimeInterval?,
        on starting: CurrentWorklet.Starting
    ) async throws -> Data? {
        let session: WdkSession
        do {
            session = try await starting.value
        } catch {
            await worklet.forget(starting)
            throw WDKError.workletStopped(WDKError.WorkletStop(error))
        }

        do {
            // bare-rpc stops the app on a deadline that is negative or not a number. Such a
            // deadline has already passed: it is sent as 0, and the call times out at once.
            let deadline = timeout.map { $0 >= 0 ? $0 : 0 }
            return try await session.rpc.request(command.rawValue, data: data, timeout: deadline)
        } catch let error as RPCRemoteError {
            throw WDKError.worklet(WDKError.WorkletFailure(error))
        } catch RPCError.timeout {
            // Only this request ended: bare-rpc told the worklet to stop handling it, and the
            // worklet keeps running.
            throw WDKError.timeout
        } catch let error as CancellationError {
            throw error
        } catch {
            // Any other error is the one that ended the session. The worklet is forgotten
            // here too, not only when the end of its session is noticed, so that the call
            // made right after this one already gets a new worklet.
            await worklet.forget(starting)
            throw WDKError.workletStopped(WDKError.WorkletStop(error))
        }
    }

    /// Sends a request that changes the wallet, once the answers of the ones made before it
    /// on this instance have arrived. Two of them sent at the same time would be handled by
    /// the worklet at the same time, with a wallet in a state nobody knows.
    /// If the worklet stops while the request waits for its turn, it throws
    /// `WDKError.workletStopped` and is not sent to a new worklet.
    private func requestInOrder(_ command: Command, data: Data, timeout: TimeInterval?) async throws -> Data? {
        let queued = await worklet.queue { starting in
            try await self.request(command, data: data, timeout: timeout, on: starting)
        }

        return try await withTaskCancellationHandler {
            try await queued.value
        } onCancel: {
            queued.cancel()
        }
    }

    /// Send a command to the worklet and await its response.
    /// Multiple concurrent calls are supported -- each gets its own response.
    /// - Parameter timeout: The seconds to wait for the response. `nil` waits without a deadline.
    private func call(
        _ command: Command,
        params: [String: Any],
        timeout: TimeInterval? = nil
    ) async throws -> [String: Any] {
        let requestData = try JSONSerialization.data(withJSONObject: params, options: [])

        let responseData = command.changesWallet
            ? try await requestInOrder(command, data: requestData, timeout: timeout)
            : try await request(command, data: requestData, timeout: timeout, on: await worklet.current())

        guard let responseData,
              let result = try? JSONSerialization.jsonObject(with: responseData, options: []) as? [String: Any] else {
            throw WDKError.invalidResponse("Missing result in response")
        }

        return result
    }

    /// Reads the result of a method, which the worklet sends as JSON text.
    private static func methodResult(in response: [String: Any], of call: String) throws -> Any {
        guard let resultJSON = response["result"] as? String,
              let result = try? JSONSerialization.jsonObject(
                with: Data(resultJSON.utf8), options: [.fragmentsAllowed]
              ) else {
            throw WDKError.invalidResponse("Invalid \(call) response")
        }

        return result
    }

    // MARK: - Public API Methods

    /// Start the worklet
    /// Note: This is called automatically on first use, but can be called explicitly
    /// to ensure the worklet is initialized before other operations.
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `defaultReadTimeout`
    public func workletStart() async throws {
        _ = try await call(.workletStart, params: [:], timeout: Self.defaultReadTimeout)
    }

    /// Stop the worklet and wait for it to end.
    /// The calls that wait for an answer throw. The instance stays usable: the next call
    /// starts a new worklet, which has no wallet.
    /// To lock or switch a wallet, `dispose()` is enough and keeps the worklet running.
    /// - Returns: The exit code of the worklet, or `nil` if none was running or it reported none
    @discardableResult
    public func shutdown() async -> Int32? {
        await worklet.stop()
    }

    /// Generate entropy and encrypt it (for new wallet creation)
    /// - Parameter wordCount: Number of words for mnemonic (12 or 24)
    /// - Returns: Encrypted entropy result
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `defaultReadTimeout`
    public func generateEntropyAndEncrypt(wordCount: Int) async throws -> EntropyResult {
        let result = try await call(.generateEntropyAndEncrypt, params: [
            "wordCount": wordCount
        ], timeout: Self.defaultReadTimeout)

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
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `defaultReadTimeout`
    public func getMnemonicFromEntropy(encryptedEntropy: String, encryptionKey: String) async throws -> String {
        let result = try await call(.getMnemonicFromEntropy, params: [
            "encryptedEntropy": encryptedEntropy,
            "encryptionKey": encryptionKey
        ], timeout: Self.defaultReadTimeout)

        guard let mnemonic = result["mnemonic"] as? String else {
            throw WDKError.invalidResponse("Invalid getMnemonicFromEntropy response")
        }

        return mnemonic
    }

    /// Convert mnemonic phrase to encrypted seed and entropy
    /// - Parameter mnemonic: BIP39 mnemonic phrase
    /// - Returns: Encrypted seed and entropy
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `defaultReadTimeout`
    public func getSeedAndEntropyFromMnemonic(mnemonic: String) async throws -> SeedAndEntropyResult {
        let result = try await call(.getSeedAndEntropyFromMnemonic, params: [
            "mnemonic": mnemonic
        ], timeout: Self.defaultReadTimeout)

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
    ///   - timeout: The seconds to wait for the answer. `nil` waits without a deadline, which
    ///     is the default because the method can be one that moves funds. A negative value
    ///     counts as 0: the call times out at once.
    /// - Returns: Result as Any (can be String, Number, Array, Dictionary, etc.), parsed from
    ///   the JSON the worklet answers with
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `timeout`. The
    ///   worklet is told to stop handling the call, but a method that already started may
    ///   still finish: after a send that timed out, check the account before sending again.
    public func callMethod(
        methodName: String,
        network: String,
        accountIndex: Int = 0,
        args: String? = nil,
        options: String? = nil,
        timeout: TimeInterval? = nil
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

        let result = try await call(.callMethod, params: params, timeout: timeout)

        return try Self.methodResult(in: result, of: "callMethod")
    }

    // MARK: - Modules

    /// Call a method of a module hosted in the worklet
    /// - Parameters:
    ///   - methodName: The method of the module
    ///   - module: The module name of the config (e.g., "addressBook")
    ///   - args: Optional arguments as a JSON array string. A value that is not an array is
    ///     passed as the only argument.
    ///   - timeout: The seconds to wait for the answer. `nil` waits without a deadline. A
    ///     negative value counts as 0: the call times out at once.
    /// - Returns: Result as parsed JSON. Binary values arrive as hex strings.
    /// - Throws: `WDKError.worklet` with the code `badRequest` if the module is not bundled or
    ///   not initialized or has no such method, `methodNotAllowed` for a method outside the
    ///   allowed list, `wdkManagerInit` if the module failed to start, `moduleError` if the
    ///   method throws. `WDKError.timeout` if the worklet does not answer within `timeout`.
    public func callModule(
        methodName: String,
        module: String,
        args: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> Any {
        var params: [String: Any] = [
            "module": module,
            "method": methodName
        ]

        if let args = args {
            params["args"] = args
        }

        let result = try await call(.callModule, params: params, timeout: timeout)

        return try Self.methodResult(in: result, of: "callModule")
    }

    /// The events the modules send.
    ///
    /// Every call returns a new stream. A stream receives the events sent while it exists,
    /// also after the worklet was replaced. It ends when the instance is released. A stream
    /// that is not read keeps its newest `moduleEventBufferSize` events and drops older ones.
    /// - Parameter module: The module to listen to. With `nil`, every module.
    public func moduleEvents(module: String? = nil) async -> AsyncStream<WdkModuleEvent> {
        await listeners.stream(of: module)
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
    /// - Throws: `WDKError.worklet` with the code `wdkManagerInit` if the WDK is not
    ///   initialized or the bundle has no wallet for a network, `badRequest` if the config
    ///   is not valid or names no network, `walletError` if a wallet throws.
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
    ///   - timeout: The seconds to wait for the answer. `nil` waits without a deadline. A
    ///     negative value counts as 0: the call times out at once.
    /// - Returns: Account address
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `timeout`
    public func getAddress(
        network: String,
        accountIndex: Int = 0,
        timeout: TimeInterval? = WdkCore.defaultReadTimeout
    ) async throws -> String {
        let result = try await callMethod(
            methodName: "getAddress",
            network: network,
            accountIndex: accountIndex,
            timeout: timeout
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
    ///   - timeout: The seconds to wait for the answer. `nil` waits without a deadline. A
    ///     negative value counts as 0: the call times out at once.
    /// - Returns: Balance as string
    /// - Throws: `WDKError.timeout` if the worklet does not answer within `timeout`
    public func getBalance(
        network: String,
        accountIndex: Int = 0,
        timeout: TimeInterval? = WdkCore.defaultReadTimeout
    ) async throws -> String {
        let result = try await callMethod(
            methodName: "getBalance",
            network: network,
            accountIndex: accountIndex,
            timeout: timeout
        )

        guard let balance = result as? String else {
            throw WDKError.invalidResponse("Invalid balance format")
        }

        return balance
    }
}
