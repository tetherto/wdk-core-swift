import Testing
import Foundation
import BareRPC
import WdkCore

/// Test suite for WdkCore functionality that needs no worklet: the worklet is a FakeWorklet.
/// Run with `swift test`. The tests against a real worklet are in
/// Tests/Integration and run via ./Scripts/test-with-frameworks.sh.

/// The error a start closure of these tests throws.
private struct StartFailure: Error, Equatable {
    let attempt: Int
}

/// The fake worklets the start closure of a test started, in the order they were started.
private final class StartedWorklets: @unchecked Sendable {
    private let lock = NSLock()
    private var worklets: [FakeWorklet] = []
    private var startAttempts = 0

    /// Counts one more run of the start closure.
    /// - Returns: The number of runs so far, this one included.
    func attempt() -> Int {
        lock.withLock {
            startAttempts += 1
            return startAttempts
        }
    }

    /// Starts one more fake worklet and returns its session.
    func start(
        _ behaviour: FakeWorklet.Behaviour = .answers,
        holding: Set<UInt> = [],
        register: (CommandRouter) -> Void
    ) async throws -> WdkSession {
        let worklet = try await FakeWorklet(behaviour, holding: holding, register: register)
        lock.withLock { worklets.append(worklet) }
        return worklet.session
    }

    /// The number of runs of the start closure counted with `attempt()`.
    var attempts: Int { lock.withLock { startAttempts } }

    var count: Int { lock.withLock { worklets.count } }

    subscript(index: Int) -> FakeWorklet { lock.withLock { worklets[index] } }
}

/// The bare-rpc ids of the commands these tests name.
private enum Command {
    static let callMethod: UInt = 3
    static let initializeWDK: UInt = 6
    static let resetWdkWallets: UInt = 10
    static let callModule: UInt = 11
    static let moduleEvent: UInt = 12
}

/// The stop of a fake worklet that crashed with the exit code 1.
private let workerExited = WDKError.WorkletStop(
    code: "WORKER_EXITED", message: "Worker exited with code 1", exitCode: 1
)

/// The description of `WDKError.timeout`.
private let timeoutDescription = "Timeout: the worklet did not answer within the deadline of the call"

/// Waits until `condition` holds. Gives up after five seconds, so that a test whose condition
/// never holds fails on its assertions instead of hanging.
private func eventually(_ condition: @escaping @Sendable () -> Bool) async {
    for _ in 0..<5_000 where !condition() {
        try? await Task.sleep(for: .milliseconds(1))
    }
}

/// Describes how `call` ended: the description of the error it threw, or a note that it
/// returned or is still pending. Awaiting a pending call directly would hang the test run
/// instead of failing it.
private func outcome(of call: @escaping @Sendable () async throws -> Void) async -> String? {
    let (outcomes, continuation) = AsyncStream<String>.makeStream()
    Task {
        do {
            try await call()
            continuation.yield("returned without an error")
        } catch {
            continuation.yield(error.localizedDescription)
        }
    }
    Task {
        try? await Task.sleep(for: .seconds(5))
        continuation.yield("still pending after 5 seconds")
    }
    return await outcomes.first { _ in true }
}

/// Returns the `WDKError` that `call` throws, or `nil` if it throws another error or none.
private func wdkError(of call: @Sendable () async throws -> Void) async -> WDKError? {
    do {
        try await call()
        return nil
    } catch {
        return error as? WDKError
    }
}

/// Makes a `callMethod` call and returns its answer as a string.
private func ping(_ wdk: WdkCore) async throws -> String? {
    try await wdk.callMethod(methodName: "ping", network: "none") as? String
}

// MARK: - Start

@Test("A start that fails throws its error to the call, as a worklet that is not running", .timeLimit(.minutes(1)))
func testStartFailureIsThrown() async {
    // Arrange: a client whose worklet cannot start.
    let wdk = WdkCore(start: { _ in throw StartFailure(attempt: 1) })

    // Act
    let thrown = await wdkError { _ = try await wdk.generateEntropyAndEncrypt(wordCount: 12) }

    // Assert
    #expect(thrown == .workletStopped(WDKError.WorkletStop(code: nil, message: "StartFailure(attempt: 1)")))
}

@Test("The start is retried after it failed", .timeLimit(.minutes(1)))
func testStartRetriedAfterFailure() async throws {
    // Arrange: a client whose worklet cannot start the first time.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        let attempt = worklets.attempt()
        if attempt == 1 {
            throw StartFailure(attempt: attempt)
        }
        return try await worklets.start(register: register)
    })

    // Act: the first call fails, then the same client is used again.
    let firstError = await wdkError { try await wdk.workletStart() }
    let reply = try await ping(wdk)

    // Assert
    #expect(firstError == .workletStopped(WDKError.WorkletStop(code: nil, message: "StartFailure(attempt: 1)")))
    #expect(reply == "pong")
    #expect(worklets.attempts == 2)
}

/// A plain run checks that every call is answered and that the worklet started once. The race
/// between concurrent first calls is only reported under ThreadSanitizer, so run this test
/// with it:
/// `swift test --sanitize=thread --filter testConcurrentFirstCallsShareOneStart`
/// Only a report that names WdkCore.swift matters here.
@Test("Concurrent first calls share one start", .timeLimit(.minutes(1)))
func testConcurrentFirstCallsShareOneStart() async throws {
    // Arrange: a client that no call has started yet.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })
    let callCount = 1024
    let longestDelay = 128

    // Act: each call first yields a different number of times, so the calls arrive before,
    // during and after the start.
    let replies = try await withThrowingTaskGroup(of: String?.self) { group in
        for index in 0..<callCount {
            group.addTask {
                for _ in 0..<(index % longestDelay) {
                    await Task.yield()
                }
                return try await ping(wdk)
            }
        }
        var replies: [String?] = []
        for try await reply in group {
            replies.append(reply)
        }
        return replies
    }

    // Assert
    #expect(replies == Array(repeating: "pong", count: callCount))
    #expect(worklets.count == 1)
}

// MARK: - A worklet that stops by itself

@Test("After the session failed, the call in flight throws its error and the next call gets a new worklet", .timeLimit(.minutes(1)))
func testSessionFailureIsThrownAndWorkletReplaced() async throws {
    // Arrange: a first worklet whose reply is a frame of length zero, which ends the session,
    // and a second one that answers.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(worklets.count == 0 ? .sendsMalformedFrames : .answers, register: register)
    })

    // Act: the first call is in flight when the session ends, the second is made afterwards.
    let firstOutcome = await outcome { try await wdk.workletStart() }
    let reply = try await ping(wdk)
    await worklets[0].stopped()

    // Assert: the worklet whose session failed was still running, so it is stopped.
    #expect(firstOutcome == "IPC Error: invalidMessage(\"Malformed frame\")")
    #expect(reply == "pong")
    #expect(worklets.count == 2)
    #expect(worklets[0].wasStopped)
}

@Test("When the worklet crashes, the call in flight throws and the next call gets a new worklet", .timeLimit(.minutes(1)))
func testCrashWithCallInFlight() async throws {
    // Arrange: a first worklet that answers nothing, and a second one that answers.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(worklets.count == 0 ? .silent : .answers, register: register)
    })

    // Act: the worklet crashes while a call waits for its answer.
    async let pending = wdkError { try await wdk.workletStart() }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }
    worklets[0].crash(exitCode: 1)
    let firstError = await pending
    let reply = try await ping(wdk)

    // Assert
    #expect(firstError == .workletStopped(workerExited))
    #expect(firstError?.localizedDescription == "IPC Error: Worker exited with code 1")
    #expect(reply == "pong")
    #expect(worklets.count == 2)
}

@Test("When the worklet crashes with no call in flight, a new worklet answers within two calls", .timeLimit(.minutes(1)))
func testCrashWhileIdle() async throws {
    // Arrange: a client with a worklet that already answered a call.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })
    let firstReply = try await ping(wdk)

    // Act: a call made in the instant the worklet goes may still reach it and fail; the one
    // after it must not.
    worklets[0].crash(exitCode: 1)
    _ = try? await ping(wdk)
    let reply = try await ping(wdk)

    // Assert
    #expect(firstReply == "pong")
    #expect(reply == "pong")
    #expect(worklets.count == 2)
}

// MARK: - Shutdown

@Test("Shutdown stops the worklet and returns its exit code; the next call gets a new worklet", .timeLimit(.minutes(1)))
func testShutdownStopsWorklet() async throws {
    // Arrange: a client with a running worklet.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })
    _ = try await ping(wdk)

    // Act
    let exitCode = await wdk.shutdown()
    let stoppedBeforeNextCall = worklets[0].wasStopped
    let reply = try await ping(wdk)

    // Assert
    #expect(exitCode == FakeWorklet.exitCodeWhenStopped)
    #expect(stoppedBeforeNextCall)
    #expect(reply == "pong")
    #expect(worklets.count == 2)
}

@Test("Shutdown without a worklet returns nil and starts none", .timeLimit(.minutes(1)))
func testShutdownWithoutWorklet() async {
    // Arrange: a client that no call has started yet.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })

    // Act
    let exitCode = await wdk.shutdown()

    // Assert
    #expect(exitCode == nil)
    #expect(worklets.count == 0)
}

@Test("Shutdown makes the call in flight throw", .timeLimit(.minutes(1)))
func testShutdownWithCallInFlight() async throws {
    // Arrange: a worklet that answers nothing, with a call waiting for its answer.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(.silent, register: register) })
    async let pending = outcome { try await wdk.workletStart() }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }

    // Act
    let exitCode = await wdk.shutdown()
    let pendingOutcome = await pending

    // Assert
    #expect(exitCode == FakeWorklet.exitCodeWhenStopped)
    #expect(pendingOutcome == "IPC Error: channelClosed")
}

@Test("Releasing the client stops its worklet", .timeLimit(.minutes(1)))
func testReleasedClientStopsWorklet() async throws {
    // Arrange: a client with a running worklet, held by one reference. It made both kinds of
    // call: one sent as it comes, and one queued as a wallet change.
    let worklets = StartedWorklets()
    var wdk: WdkCore? = WdkCore(start: { register in try await worklets.start(register: register) })
    if let wdk {
        _ = try await ping(wdk)
        try await wdk.dispose()
    }
    let stoppedWhileHeld = worklets[0].wasStopped

    // Act
    wdk = nil
    await worklets[0].stopped()

    // Assert
    #expect(!stoppedWhileHeld)
    #expect(worklets[0].wasStopped)
}

// MARK: - Wallet Changes

@Test("Calls that change the wallet are sent one after another; other calls are not held back", .timeLimit(.minutes(1)))
func testWalletChangesAreSentInOrder() async throws {
    // Arrange: a worklet that holds its answer to initializeWDK.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(holding: [Command.initializeWDK], register: register)
    })

    // Act: dispose is called while initializeWDK waits for its answer, and so is a read call.
    let initialize = Task { try await wdk.initializeWDK(encryptionKey: "key", encryptedSeed: "seed", config: "{}") }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }
    let dispose = Task { try await wdk.dispose() }
    let reply = try await ping(wdk)
    // Long enough for dispose to reach the worklet if it were not held back.
    try await Task.sleep(for: .milliseconds(200))
    let whileHeld = worklets[0].log
    worklets[0].release(Command.initializeWDK)
    try await initialize.value
    try await dispose.value

    // Assert
    #expect(reply == "pong")
    #expect(whileHeld == ["received 6", "received 3", "answered 3"])
    #expect(worklets[0].log == [
        "received 6", "received 3", "answered 3", "answered 6", "received 2", "answered 2"
    ])
}

@Test("resetWallets sends the configuration with the reset command", .timeLimit(.minutes(1)))
func testResetWalletsSendsCommand() async throws {
    // Arrange
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })

    // Act
    try await wdk.resetWallets(config: #"{"networks":{}}"#)

    // Assert
    #expect(worklets[0].requests == [
        FakeWorklet.Request(command: Command.resetWdkWallets, params: #"{"config":"{\"networks\":{}}"}"#)
    ])
}

@Test("When the worklet stops, the wallet changes that wait for their turn throw and reach no new worklet", .timeLimit(.minutes(1)))
func testQueuedWalletChangesFailWithWorklet() async throws {
    // Arrange: a worklet that holds its answer to initializeWDK, and a dispose that waits
    // behind it.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(holding: [Command.initializeWDK], register: register)
    })
    async let initialize = wdkError {
        try await wdk.initializeWDK(encryptionKey: "key", encryptedSeed: "seed", config: "{}")
    }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }
    async let dispose = wdkError { try await wdk.dispose() }
    // Long enough for dispose to be queued.
    try await Task.sleep(for: .milliseconds(200))

    // Act
    worklets[0].crash(exitCode: 1)
    let initializeError = await initialize
    let disposeError = await dispose

    // Assert
    #expect(initializeError == .workletStopped(workerExited))
    #expect(disposeError == .workletStopped(workerExited))
    #expect(worklets.count == 1)
    #expect(worklets[0].log == ["received 6"])
}

// MARK: - Errors of the worklet

@Test("An error of the worklet carries its code, name, message and details", .timeLimit(.minutes(1)))
func testWorkletErrorIsStructured() async throws {
    // Arrange: a worklet that rejects every request with the structured error of a wallet.
    let rejection = #"{"code":"WALLET_ERROR","name":"TransactionError","message":"No unspent outputs available.","details":{"reason":"INSUFFICIENT_BALANCE","status":402,"retryable":false}}"#
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(.rejects(message: rejection, code: "WALLET_ERROR"), register: register)
    })

    // Act
    let thrown = await wdkError { _ = try await ping(wdk) }
    var reason: String?
    if case .worklet(let failure)? = thrown {
        reason = failure.reason
    }

    // Assert
    #expect(thrown == .worklet(WDKError.WorkletFailure(
        code: .walletError,
        name: "TransactionError",
        message: "No unspent outputs available.",
        details: ["reason": .string("INSUFFICIENT_BALANCE"), "status": .number(402), "retryable": .bool(false)]
    )))
    #expect(reason == "INSUFFICIENT_BALANCE")
}

@Test("A rejection without the structured error keeps the code and the text of the RPC layer", .timeLimit(.minutes(1)))
func testWorkletErrorWithoutStructure() async throws {
    // Arrange: a worklet that rejects every request as bare-rpc rejects an unknown command.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(.rejects(message: "Unknown command", code: "UNKNOWN_COMMAND"), register: register)
    })

    // Act
    let thrown = await wdkError { _ = try await ping(wdk) }

    // Assert
    #expect(thrown == .worklet(WDKError.WorkletFailure(
        code: WDKError.Code(rawValue: "UNKNOWN_COMMAND"), name: "Error", message: "Unknown command"
    )))
    #expect(thrown?.localizedDescription == "RPC Error [UNKNOWN_COMMAND]: Unknown command")
}

// MARK: - Modules

@Test("callModule sends the module, the method and the arguments, and returns the parsed result", .timeLimit(.minutes(1)))
func testCallModuleSendsCommand() async throws {
    // Arrange
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })

    // Act
    let result = try await wdk.callModule(methodName: "list", module: "addressBook", args: "[1]") as? String
    let request = worklets[0].requests[0]
    let params = try JSONDecoder().decode([String: String].self, from: Data(request.params.utf8))

    // Assert
    #expect(result == "pong")
    #expect(request.command == Command.callModule)
    #expect(params == ["module": "addressBook", "method": "list", "args": "[1]"])
}

@Test("moduleEvents delivers the events of the modules, to each stream those of its module", .timeLimit(.minutes(1)))
func testModuleEvents() async throws {
    // Arrange: a running worklet, a stream of every module and a stream of one module.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })
    try await wdk.workletStart()
    var allEvents = await wdk.moduleEvents().makeAsyncIterator()
    var chatEvents = await wdk.moduleEvents(module: "chat").makeAsyncIterator()

    // Act: the worklet sends an event of each of two modules.
    await worklets[0].send(
        event: Command.moduleEvent, #"{"module":"addressBook","event":"update","payload":"{\"count\":1}"}"#
    )
    let first = await allEvents.next()
    await worklets[0].send(event: Command.moduleEvent, #"{"module":"chat","event":"message","payload":"null"}"#)
    let second = await allEvents.next()
    let chat = await chatEvents.next()

    // Assert
    #expect(first == WdkModuleEvent(module: "addressBook", event: "update", payload: #"{"count":1}"#))
    #expect(second == WdkModuleEvent(module: "chat", event: "message", payload: "null"))
    #expect(chat == WdkModuleEvent(module: "chat", event: "message", payload: "null"))
}

@Test("A stream of moduleEvents also receives the events of the worklet that replaced the first", .timeLimit(.minutes(1)))
func testModuleEventsAfterRestart() async throws {
    // Arrange: a stream made while the first worklet ran, and a second worklet.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(register: register) })
    try await wdk.workletStart()
    var events = await wdk.moduleEvents().makeAsyncIterator()
    await wdk.shutdown()
    try await wdk.workletStart()

    // Act
    await worklets[1].send(event: Command.moduleEvent, #"{"module":"chat","event":"message","payload":"null"}"#)
    let received = await events.next()

    // Assert
    #expect(received == WdkModuleEvent(module: "chat", event: "message", payload: "null"))
}

@Test("Releasing the client ends its streams of moduleEvents", .timeLimit(.minutes(1)))
func testReleasedClientEndsModuleEvents() async throws {
    // Arrange: a client held by one reference, and a stream of its events.
    let worklets = StartedWorklets()
    var wdk: WdkCore? = WdkCore(start: { register in try await worklets.start(register: register) })
    var events = await wdk?.moduleEvents().makeAsyncIterator()

    // Act
    wdk = nil
    let next = await events?.next()

    // Assert
    #expect(next == nil)
}

// MARK: - Deadlines

@Test("A call with a deadline throws a timeout when the worklet does not answer in time", .timeLimit(.minutes(1)))
func testCallMethodTimesOut() async throws {
    // Arrange: a worklet that answers nothing.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(.silent, register: register) })

    // Act
    let callOutcome = await outcome {
        _ = try await wdk.callMethod(methodName: "getTokenBalance", network: "ethereum", timeout: 0.05)
    }

    // Assert
    #expect(callOutcome == timeoutDescription)
}

@Test("getAddress and getBalance give their deadline to the call", .timeLimit(.minutes(1)))
func testConvenienceCallsTimeOut() async throws {
    // Arrange: a worklet that answers nothing.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(.silent, register: register) })

    // Act
    let addressOutcome = await outcome { _ = try await wdk.getAddress(network: "ethereum", timeout: 0.05) }
    let balanceOutcome = await outcome { _ = try await wdk.getBalance(network: "ethereum", timeout: 0.05) }

    // Assert
    #expect(addressOutcome == timeoutDescription)
    #expect(balanceOutcome == timeoutDescription)
}

@Test("A deadline that is negative or not a number times out at once", .timeLimit(.minutes(1)))
func testNegativeTimeout() async throws {
    // Arrange: a worklet that answers nothing.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in try await worklets.start(.silent, register: register) })

    // Act
    let negativeOutcome = await outcome { _ = try await wdk.getAddress(network: "ethereum", timeout: -1) }
    let notANumberOutcome = await outcome { _ = try await wdk.getAddress(network: "ethereum", timeout: .nan) }

    // Assert
    #expect(negativeOutcome == timeoutDescription)
    #expect(notANumberOutcome == timeoutDescription)
}

@Test("After a timeout the same worklet answers the next call", .timeLimit(.minutes(1)))
func testTimeoutKeepsWorklet() async throws {
    // Arrange: a worklet that holds its answer to callMethod.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(holding: [Command.callMethod], register: register)
    })

    // Act: a call times out, then another call is made on the same client.
    let timedOut = await outcome {
        _ = try await wdk.callMethod(methodName: "ping", network: "none", timeout: 0.05)
    }
    try await wdk.workletStart()

    // Assert
    #expect(timedOut == timeoutDescription)
    #expect(worklets.count == 1)
    #expect(!worklets[0].wasStopped)
    #expect(worklets[0].log == ["received 3", "received 1", "answered 1"])

    worklets[0].release(Command.callMethod)
}

// MARK: - Cancellation

@Test("Cancelling a call throws a cancellation and keeps the worklet", .timeLimit(.minutes(1)))
func testCancelledCall() async throws {
    // Arrange: a call that waits for an answer the worklet holds.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(holding: [Command.callMethod], register: register)
    })
    let call = Task { try await ping(wdk) }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }

    // Act: the call is cancelled, then another call is made on the same client.
    call.cancel()
    var thrown: Error?
    do {
        _ = try await call.value
    } catch {
        thrown = error
    }
    try await wdk.workletStart()

    // Assert
    #expect(thrown is CancellationError)
    #expect(worklets.count == 1)
    #expect(worklets[0].log == ["received 3", "received 1", "answered 1"])

    worklets[0].release(Command.callMethod)
}

@Test("Cancelling a call that changes the wallet lets the next one through", .timeLimit(.minutes(1)))
func testCancelledWalletChange() async throws {
    // Arrange: initializeWDK waits for an answer the worklet holds.
    let worklets = StartedWorklets()
    let wdk = WdkCore(start: { register in
        try await worklets.start(holding: [Command.initializeWDK], register: register)
    })
    let initialize = Task { try await wdk.initializeWDK(encryptionKey: "key", encryptedSeed: "seed", config: "{}") }
    await eventually { worklets.count == 1 && worklets[0].requests.count == 1 }

    // Act: initializeWDK is cancelled, then dispose is called.
    initialize.cancel()
    var thrown: Error?
    do {
        try await initialize.value
    } catch {
        thrown = error
    }
    try await wdk.dispose()

    // Assert
    #expect(thrown is CancellationError)
    #expect(worklets[0].log == ["received 6", "received 2", "answered 2"])

    worklets[0].release(Command.initializeWDK)
}
