import Testing
import Foundation
import WdkWorklet

/// Test suite for WdkCore functionality against a real worklet
/// These tests need the worklet package next to Package.swift (wdk-worklet, generated with
/// wdk-worklet-bundler from wdk.config.js) and the addon frameworks on the loader path.
/// Run them via ./Scripts/test-with-frameworks.sh. See "Running the Tests" in the README.
/// They create the core as an app does: WdkWorklet is the only import, and `WdkCore()` is the
/// initializer js/client-extension.js adds to the generated package.

// MARK: - Standalone WDK Test

@Test("Minimal WDK bundle load", .timeLimit(.minutes(1)))
func testMinimalWDKBundleLoad() async throws {
    let wdk = WdkCore()
    let result = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
    #expect(!result.encryptionKey.isEmpty)
}

// MARK: - WDK Operations (shared worklet)

@Suite("WDK Operations", .serialized)
struct WDKOperationTests {
    // Single shared instance — worklet starts once and stays running, so the
    // suite does not pay a start per test.
    static let wdk = WdkCore()

    @Test("Worklet starts successfully")
    func testWorkletStarts() async throws {
        let result = try await WDKOperationTests.wdk.generateEntropyAndEncrypt(wordCount: 12)

        #expect(!result.encryptionKey.isEmpty)
        #expect(!result.encryptedSeedBuffer.isEmpty)
        #expect(!result.encryptedEntropyBuffer.isEmpty)
    }

    @Test("A second instance works next to the shared one")
    func testSecondInstance() async throws {
        // A separate instance, with a worklet of its own next to the shared one.
        let wdk = WdkCore()
        let result = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
        #expect(!result.encryptionKey.isEmpty)
    }

    @Test("Generate 12-word entropy")
    func testGenerateEntropy12Words() async throws {
        let result = try await WDKOperationTests.wdk.generateEntropyAndEncrypt(wordCount: 12)

        #expect(!result.encryptionKey.isEmpty)
        #expect(!result.encryptedSeedBuffer.isEmpty)
        #expect(!result.encryptedEntropyBuffer.isEmpty)
        #expect(Data(base64Encoded: result.encryptionKey) != nil)
        #expect(Data(base64Encoded: result.encryptedSeedBuffer) != nil)
    }

    @Test("Generate 24-word entropy")
    func testGenerateEntropy24Words() async throws {
        let result = try await WDKOperationTests.wdk.generateEntropyAndEncrypt(wordCount: 24)

        #expect(!result.encryptionKey.isEmpty)
        #expect(!result.encryptedSeedBuffer.isEmpty)
        #expect(!result.encryptedEntropyBuffer.isEmpty)
    }

    @Test("Get mnemonic from encrypted entropy")
    func testGetMnemonicFromEntropy() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let mnemonic = try await wdk.getMnemonicFromEntropy(
            encryptedEntropy: entropy.encryptedEntropyBuffer,
            encryptionKey: entropy.encryptionKey
        )

        let words = mnemonic.split(separator: " ")
        #expect(words.count == 12)

        for word in words {
            #expect(!word.isEmpty)
            #expect(word.lowercased() == String(word))
        }
    }

    @Test("Recover seed from mnemonic")
    func testRecoverSeedFromMnemonic() async throws {
        let wdk = WDKOperationTests.wdk
        let originalEntropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
        let mnemonic = try await wdk.getMnemonicFromEntropy(
            encryptedEntropy: originalEntropy.encryptedEntropyBuffer,
            encryptionKey: originalEntropy.encryptionKey
        )

        let recovered = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: mnemonic)

        #expect(!recovered.encryptionKey.isEmpty)
        #expect(!recovered.encryptedSeedBuffer.isEmpty)
        #expect(!recovered.encryptedEntropyBuffer.isEmpty)
    }

    @Test("Round-trip mnemonic conversion")
    func testRoundTripMnemonic() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy1 = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
        let mnemonic1 = try await wdk.getMnemonicFromEntropy(
            encryptedEntropy: entropy1.encryptedEntropyBuffer,
            encryptionKey: entropy1.encryptionKey
        )

        let entropy2 = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: mnemonic1)
        let mnemonic2 = try await wdk.getMnemonicFromEntropy(
            encryptedEntropy: entropy2.encryptedEntropyBuffer,
            encryptionKey: entropy2.encryptionKey
        )

        #expect(mnemonic1 == mnemonic2)
    }

    @Test("Initialize WDK with basic config")
    func testInitializeWDK() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )
    }

    @Test("Initialize WDK with multiple wallets")
    func testInitializeMultipleWallets() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } },
            "polygon": { "blockchain": "polygon", "config": { "chainId": 137 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )
    }

    @Test("Get Ethereum address")
    func testGetEthereumAddress() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        let address = try await wdk.getAddress(network: "ethereum")

        #expect(address.hasPrefix("0x"))
        #expect(address.count == 42)
    }

    @Test("Get address for different account indices")
    func testGetAddressMultipleIndices() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        let address0 = try await wdk.getAddress(network: "ethereum", accountIndex: 0)
        let address1 = try await wdk.getAddress(network: "ethereum", accountIndex: 1)

        #expect(address0 != address1)
        #expect(address0.hasPrefix("0x"))
        #expect(address1.hasPrefix("0x"))
    }

    @Test("Deterministic address derivation")
    func testDeterministicAddresses() async throws {
        let wdk = WDKOperationTests.wdk
        let testMnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
          }
        }
        """

        // First derivation
        let entropy1 = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: testMnemonic)
        try await wdk.initializeWDK(
            encryptionKey: entropy1.encryptionKey,
            encryptedSeed: entropy1.encryptedSeedBuffer,
            config: config
        )
        let address1 = try await wdk.getAddress(network: "ethereum")

        // Second derivation with same mnemonic (re-initializes WDK)
        let entropy2 = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: testMnemonic)
        try await wdk.initializeWDK(
            encryptionKey: entropy2.encryptionKey,
            encryptedSeed: entropy2.encryptedSeedBuffer,
            config: config
        )
        let address2 = try await wdk.getAddress(network: "ethereum")

        #expect(address1 == address2)
    }

    @Test("Get balance returns string format")
    func testGetBalanceFormat() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": {
              "blockchain": "ethereum",
              "config": { "chainId": 1, "provider": "https://eth.llamarpc.com" }
            }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        do {
            let balance = try await wdk.getBalance(network: "ethereum")

            #expect(!balance.isEmpty)
            #expect(balance == "0" || Double(balance) != nil || balance.contains("e"))
        } catch {
            // Network errors are acceptable in CI (no RPC endpoint)
        }
    }

    @Test("Invalid word count throws error")
    func testInvalidWordCount() async {
        do {
            _ = try await WDKOperationTests.wdk.generateEntropyAndEncrypt(wordCount: 15)
            Issue.record("Should have thrown an error for invalid word count")
        } catch WDKError.worklet {
            // Expected
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Invalid mnemonic throws error")
    func testInvalidMnemonic() async {
        do {
            _ = try await WDKOperationTests.wdk.getSeedAndEntropyFromMnemonic(mnemonic: "invalid mnemonic phrase")
            Issue.record("Should have thrown an error for invalid mnemonic")
        } catch WDKError.worklet {
            // Expected
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Concurrent calls return correct responses", .timeLimit(.minutes(2)))
    func testConcurrentCalls() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } },
            "polygon": { "blockchain": "polygon", "config": { "chainId": 137 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        async let ethAddress = wdk.getAddress(network: "ethereum", accountIndex: 0)
        async let polyAddress = wdk.getAddress(network: "polygon", accountIndex: 0)
        async let ethAddress1 = wdk.getAddress(network: "ethereum", accountIndex: 1)

        let results = try await (ethAddress, polyAddress, ethAddress1)

        #expect(results.0.hasPrefix("0x"))
        #expect(results.0.count == 42)
        #expect(results.1.hasPrefix("0x"))
        #expect(results.1.count == 42)
        #expect(results.2.hasPrefix("0x"))
        #expect(results.2.count == 42)

        // Same chain, different indices must differ
        #expect(results.0 != results.2)

        // Verify determinism: call again sequentially and compare
        let ethAgain = try await wdk.getAddress(network: "ethereum", accountIndex: 0)
        let polyAgain = try await wdk.getAddress(network: "polygon", accountIndex: 0)

        #expect(results.0 == ethAgain)
        #expect(results.1 == polyAgain)
    }

    @Test("Concurrent entropy generation", .timeLimit(.minutes(2)))
    func testConcurrentEntropyGeneration() async throws {
        let wdk = WDKOperationTests.wdk

        async let entropy1 = wdk.generateEntropyAndEncrypt(wordCount: 12)
        async let entropy2 = wdk.generateEntropyAndEncrypt(wordCount: 12)
        async let entropy3 = wdk.generateEntropyAndEncrypt(wordCount: 12)

        let results = try await (entropy1, entropy2, entropy3)

        // All should succeed with non-empty values
        #expect(!results.0.encryptionKey.isEmpty)
        #expect(!results.1.encryptionKey.isEmpty)
        #expect(!results.2.encryptionKey.isEmpty)

        // Each generation should produce unique keys
        #expect(results.0.encryptionKey != results.1.encryptionKey)
        #expect(results.1.encryptionKey != results.2.encryptionKey)
        #expect(results.0.encryptionKey != results.2.encryptionKey)
    }

    @Test("Dispose cleans up resources")
    func testDispose() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        try await wdk.dispose()
    }

    @Test("Dispose specific blockchains keeps the others alive")
    func testDisposePerBlockchain() async throws {
        let wdk = WDKOperationTests.wdk
        let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)

        let config = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } },
            "polygon": { "blockchain": "polygon", "config": { "chainId": 137 } }
          }
        }
        """

        try await wdk.initializeWDK(
            encryptionKey: entropy.encryptionKey,
            encryptedSeed: entropy.encryptedSeedBuffer,
            config: config
        )

        try await wdk.dispose(blockchains: ["ethereum"])

        // If the blockchains argument is not passed through to the worklet,
        // the handler falls back to a full dispose and polygon dies with it.
        let polygonAddress = try await wdk.getAddress(network: "polygon")
        #expect(polygonAddress.hasPrefix("0x"))
        #expect(polygonAddress.count == 42)

        // Full teardown still works after a partial dispose.
        try await wdk.dispose()
    }

    @Test("After dispose, initializeWDK works again on the same worklet")
    func testInitializeAfterDispose() async throws {
        // Arrange: a wallet that was initialized and disposed.
        let wdk = WDKOperationTests.wdk
        let seed = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: knownMnemonic)
        try await wdk.initializeWDK(
            encryptionKey: seed.encryptionKey, encryptedSeed: seed.encryptedSeedBuffer, config: ethereumConfig
        )
        try await wdk.dispose()

        // Act
        let codeAfterDispose = await errorCode { _ = try await wdk.getAddress(network: "ethereum") }
        try await wdk.initializeWDK(
            encryptionKey: seed.encryptionKey, encryptedSeed: seed.encryptedSeedBuffer, config: ethereumConfig
        )
        let address = try await wdk.getAddress(network: "ethereum")

        // Assert
        #expect(codeAfterDispose == "WDK_MANAGER_INIT")
        #expect(address == knownAddress)

        try await wdk.dispose()
    }

    @Test("resetWallets registers a network again and keeps the seed and the other networks")
    func testResetWallets() async throws {
        // Arrange: a wallet with two networks.
        let wdk = WDKOperationTests.wdk
        let seed = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: knownMnemonic)
        let twoNetworks = """
        {
          "networks": {
            "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } },
            "polygon": { "blockchain": "polygon", "config": { "chainId": 137 } }
          }
        }
        """
        try await wdk.initializeWDK(
            encryptionKey: seed.encryptionKey, encryptedSeed: seed.encryptedSeedBuffer, config: twoNetworks
        )

        // Act: only ethereum is reset.
        try await wdk.resetWallets(config: ethereumConfig)
        let ethereumAddress = try await wdk.getAddress(network: "ethereum")
        let polygonAddress = try await wdk.getAddress(network: "polygon")

        // Assert: both networks derive the same address from the seed.
        #expect(ethereumAddress == knownAddress)
        #expect(polygonAddress == knownAddress)

        try await wdk.dispose()
    }

    @Test("resetWallets without an initialized WDK throws the error of the worklet")
    func testResetWalletsWithoutWallet() async throws {
        // Arrange: a worklet without a wallet.
        let wdk = WDKOperationTests.wdk
        try await wdk.dispose()

        // Act
        let code = await errorCode { try await wdk.resetWallets(config: ethereumConfig) }

        // Assert
        #expect(code == "WDK_MANAGER_INIT")
    }

    @Test("callModule on a bundle without a module throws the error of the worklet, with its code, name and message")
    func testCallModuleWithoutModule() async throws {
        // Arrange: the bundle of these tests, which has no module.
        let wdk = WDKOperationTests.wdk

        // Act
        var thrown: WDKError?
        do {
            _ = try await wdk.callModule(methodName: "list", module: "addressBook")
        } catch {
            thrown = error as? WDKError
        }

        // Assert
        #expect(thrown == .worklet(WDKError.WorkletFailure(
            code: .badRequest, name: "Error", message: "No modules are bundled in this worklet"
        )))
    }

    @Test("A call that times out throws a timeout; the worklet keeps running with its wallet")
    func testTimeout() async throws {
        // Arrange: an initialized wallet.
        let wdk = WDKOperationTests.wdk
        try await initializeKnownWallet(wdk)

        // Act: a call whose deadline has passed before the worklet can answer, then a call
        // with the default deadline.
        var thrown: Error?
        do {
            _ = try await wdk.getAddress(network: "ethereum", timeout: 0)
        } catch {
            thrown = error
        }
        let address = try await wdk.getAddress(network: "ethereum")

        // Assert
        #expect(thrown?.localizedDescription == "Timeout: the worklet did not answer within the deadline of the call")
        #expect(address == knownAddress)

        try await wdk.dispose()
    }
}

/// A mnemonic whose first Ethereum address is `knownAddress`.
private let knownMnemonic = "test test test test test test test test test test test junk"
private let knownAddress = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

private let ethereumConfig = """
{
  "networks": {
    "ethereum": { "blockchain": "ethereum", "config": { "chainId": 1 } }
  }
}
"""

/// Returns the code of the `WDKError.worklet` that `call` throws, or a note that it threw
/// something else or nothing.
private func errorCode(of call: () async throws -> Void) async -> String {
    do {
        try await call()
        return "no error"
    } catch WDKError.worklet(let failure) {
        return failure.code.rawValue
    } catch {
        return "another error: \(error)"
    }
}

/// Initializes the wallet of `knownMnemonic` on the ethereum network.
private func initializeKnownWallet(_ wdk: WdkCore) async throws {
    let seed = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: knownMnemonic)
    try await wdk.initializeWDK(
        encryptionKey: seed.encryptionKey, encryptedSeed: seed.encryptedSeedBuffer, config: ethereumConfig
    )
}

// MARK: - Stopping the worklet (each test has a worklet of its own)

@Test("Shutdown stops the worklet; the next call starts a new one, which has no wallet", .timeLimit(.minutes(1)))
func testShutdown() async throws {
    // Arrange: a client with an initialized wallet.
    let wdk = WdkCore()
    try await initializeKnownWallet(wdk)

    // Act
    let exitCode = await wdk.shutdown()
    let codeAfterShutdown = await errorCode { _ = try await wdk.getAddress(network: "ethereum") }
    try await initializeKnownWallet(wdk)
    let address = try await wdk.getAddress(network: "ethereum")
    let secondExitCode = await wdk.shutdown()

    // Assert
    #expect(exitCode == 0)
    #expect(codeAfterShutdown == "WDK_MANAGER_INIT")
    #expect(address == knownAddress)
    #expect(secondExitCode == 0)
}

/// The worklets a start closure started, to stop one behind the back of the client.
private final class StartedWorklets: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [Started] = []

    func add(_ worklet: Started) {
        lock.withLock { started.append(worklet) }
    }

    var count: Int { lock.withLock { started.count } }

    subscript(index: Int) -> Started { lock.withLock { started[index] } }
}

@Test("A worklet that was killed is replaced: a new one answers within two calls", .timeLimit(.minutes(1)))
func testKilledWorklet() async throws {
    // Arrange: a client with an initialized wallet, on a worklet the test can reach.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        let started = try await WdkWorklet.start(timeout: 20, handlers: register)
        worklets.add(started)
        return WdkSession(rpc: started.rpc, ipc: started.ipc)
    })
    try await initializeKnownWallet(wdk)

    // Act: the worklet is killed, not asked to stop, and the test waits until it is gone. A
    // call made in the instant after that may still be given the old session and fail; the
    // one after it must not.
    worklets[0].worklet.terminate()
    await worklets[0].ipc.wait()
    _ = try? await wdk.getAddress(network: "ethereum")
    let codeOnNewWorklet = await errorCode { _ = try await wdk.getAddress(network: "ethereum") }
    try await initializeKnownWallet(wdk)
    let address = try await wdk.getAddress(network: "ethereum")

    // Assert: the new worklet has no wallet until initializeWDK is called again.
    #expect(worklets.count == 2)
    #expect(codeOnNewWorklet == "WDK_MANAGER_INIT")
    #expect(address == knownAddress)

    await wdk.shutdown()
}
