import Testing
import Foundation
import WdkCore

/// Test suite for WdkCore functionality that needs no worklet: the session is the one of
/// FakeWorklet. Run with `swift test`. The tests against a real worklet are in
/// Tests/Integration and run via ./Scripts/test-with-frameworks.sh.

/// The error a start closure of these tests throws.
private struct StartFailure: Error, Equatable {
    let attempt: Int
}

/// Counts the runs of a start closure.
private final class StartCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Counts one more run.
    /// - Returns: The number of runs so far, this one included.
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    var value: Int { lock.withLock { count } }
}

// MARK: - Start

@Test("A start that fails throws its error to the call", .timeLimit(.minutes(1)))
func testStartFailureIsThrown() async {
    // Arrange: a client whose worklet cannot start.
    let wdk = WdkCore(start: { _ in throw StartFailure(attempt: 1) })

    // Act
    var thrown: Error?
    do {
        _ = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
    } catch {
        thrown = error
    }

    // Assert
    #expect(thrown as? StartFailure == StartFailure(attempt: 1))
}

@Test("The start is retried after it failed", .timeLimit(.minutes(1)))
func testStartRetriedAfterFailure() async throws {
    // Arrange: a client whose worklet cannot start the first time.
    let starts = StartCounter()
    let wdk = WdkCore(start: { register in
        let attempt = starts.increment()
        if attempt == 1 {
            throw StartFailure(attempt: attempt)
        }
        return FakeWorklet.answeringPong(register: register)
    })

    // Act: the first call fails, then the same client is used again.
    var firstError: Error?
    do {
        try await wdk.workletStart()
    } catch {
        firstError = error
    }
    let reply = try await wdk.callMethod(methodName: "ping", network: "none")

    // Assert
    #expect(firstError as? StartFailure == StartFailure(attempt: 1))
    #expect(reply as? String == "pong")
    #expect(starts.value == 2)
}

/// A plain run checks that every call is answered and that the worklet started once. The race
/// between concurrent first calls is only reported under ThreadSanitizer, so run this test
/// with it:
/// `swift test --sanitize=thread --filter testConcurrentFirstCallsShareOneStart`
/// Only a report that names WdkCore.swift matters here.
@Test("Concurrent first calls share one start", .timeLimit(.minutes(1)))
func testConcurrentFirstCallsShareOneStart() async throws {
    // Arrange: a client that no call has started yet.
    let starts = StartCounter()
    let wdk = WdkCore(start: { register in
        _ = starts.increment()
        return FakeWorklet.answeringPong(register: register)
    })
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
                return try await wdk.callMethod(methodName: "ping", network: "none") as? String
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
    #expect(starts.value == 1)
}

// MARK: - Session Failure

/// Describes how `call` ended: the description of the error it threw, or a note that it
/// returned or is still pending. Awaiting a pending call directly would hang the test run
/// instead of failing it.
private func outcome(of call: @escaping () async throws -> Void) async -> String? {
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

@Test("Calls made after the session failed throw the error that ended it", .timeLimit(.minutes(1)))
func testCallsAfterSessionFailureThrowItsError() async throws {
    // Arrange: a worklet whose first reply is a frame of length zero, which ends the session.
    let wdk = WdkCore(start: { register in
        FakeWorklet.answeringEveryFrame(with: FakeWorklet.zeroLengthFrame, register: register)
    })

    // Act: the first call is in flight when the session ends, the second is made afterwards.
    let firstOutcome = await outcome { try await wdk.workletStart() }
    let secondOutcome = await outcome {
        _ = try await wdk.callMethod(methodName: "ping", network: "none")
    }

    // Assert
    #expect(firstOutcome == "IPC Error: invalidMessage(\"Malformed frame\")")
    #expect(secondOutcome == "IPC Error: invalidMessage(\"Malformed frame\")")
}
