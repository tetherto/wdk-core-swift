import Testing
import Foundation
import WdkCore
import WdkWorklet

/// Test suite for WdkCore functionality against a real worklet
/// These tests need the worklet package next to Package.swift (wdk-worklet, generated with
/// wdk-worklet-bundler from wdk.config.js) and the addon frameworks on the loader path.
/// Run them via ./Scripts/test-with-frameworks.sh. See "Running the Tests" in the README.

/// The seconds a test waits for the worklet to be ready.
private let startTimeout: TimeInterval = 20

/// Starts the worklet of the generated package.
private let startWorklet: WdkWorkletStart = { register in
    let started = try await WdkWorklet.start(timeout: startTimeout, handlers: register)
    return WdkSession(rpc: started.rpc, ipc: started.ipc)
}

// MARK: - Standalone WDK Test

@Test("Minimal WDK bundle load", .timeLimit(.minutes(1)))
func testMinimalWDKBundleLoad() async throws {
    let wdk = WdkCore(start: startWorklet)
    let result = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
    #expect(!result.encryptionKey.isEmpty)
}

// MARK: - WDK Operations (shared worklet)

@Suite("WDK Operations", .serialized)
struct WDKOperationTests {
    // Single shared instance — worklet starts once and stays running, so the
    // suite does not pay a start per test.
    nonisolated(unsafe) static let wdk = WdkCore(start: startWorklet)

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
        let wdk = WdkCore(start: startWorklet)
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
        } catch WDKError.rpcError {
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
        } catch WDKError.rpcError {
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
}
