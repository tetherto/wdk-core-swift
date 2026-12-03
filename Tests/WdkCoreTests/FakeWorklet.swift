import BareRPC
import BareStowHost
import Foundation
import WdkCore

// The generated package declares the same conformance for the session it starts.
extension BareStowHost.IPC: @retroactive BareRPC.Transport {}

/// The host end of a pipe in memory: what the fake worklet writes arrives here, and what is
/// written here arrives at the fake worklet.
private struct HostEnd: BareStowHost.Transport {
    typealias Element = Data

    let input: AsyncStream<Data>
    let output: AsyncStream<Data>.Continuation

    func write(_ data: Data) async throws {
        output.yield(data)
    }

    func makeAsyncIterator() -> AsyncStream<Data>.Iterator {
        input.makeAsyncIterator()
    }
}

/// A stand-in for the worklet that runs in memory, so that a test decides what the worklet
/// answers and when it stops. The core reaches it as it reaches a real one: through an `IPC`
/// of bare-stow-host-swift and a bare-rpc session over it. The fake is the other end of both.
final class FakeWorklet: @unchecked Sendable {
    /// What the fake does with the requests it receives.
    enum Behaviour {
        /// Answers every request: `callMethod` and `callModule` with `pongReply`, the others
        /// with `{}`.
        case answers
        /// Answers no request.
        case silent
        /// Rejects every request with this message and code.
        case rejects(message: String, code: String)
        /// Answers every request with a frame of length zero, which is not a valid bare-rpc
        /// frame and ends the session.
        case sendsMalformedFrames
    }

    /// A request the fake received.
    struct Request: Equatable {
        let command: UInt
        let params: String
    }

    /// The answer of the fake to `callMethod` and `callModule`: the JSON text of the string
    /// "pong".
    static let pongReply = Data(#"{"result":"\"pong\""}"#.utf8)

    /// The exit code the fake reports when it is asked to stop.
    static let exitCodeWhenStopped: Int32 = 0

    /// The bare-rpc ids of the `callMethod` and `callModule` commands of the worklet.
    private static let commandsWithResult: Set<UInt> = [3, 11]

    /// A frame of length zero, which is not a valid bare-rpc frame.
    private static let zeroLengthFrame = Data([0, 0, 0, 0])

    /// The session the core gets from its start closure.
    let session: WdkSession

    private let toHost: AsyncStream<Data>.Continuation
    private let behaviour: Behaviour
    /// The bare-rpc session of the worklet. Set once, by the initializer.
    private var workletRPC: RPC?

    private let lock = NSLock()
    private var receivedRequests: [Request] = []
    private var events: [String] = []
    private var heldCommands: Set<UInt> = []
    private var heldAnswers: [UInt: [CheckedContinuation<Void, Never>]] = [:]
    private var stopRequested = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    /// Starts a fake worklet and waits until it is ready.
    ///
    /// - Parameters:
    ///   - behaviour: What the fake does with the requests it receives.
    ///   - holding: The commands whose answer waits for `release(_:)`.
    ///   - register: The registration the core passes to its start closure.
    init(
        _ behaviour: Behaviour = .answers,
        holding: Set<UInt> = [],
        register: (CommandRouter) -> Void
    ) async throws {
        self.behaviour = behaviour
        heldCommands = holding

        let (fromHost, toWorklet) = AsyncStream<Data>.makeStream()
        let (fromWorklet, toHost) = AsyncStream<Data>.makeStream()
        self.toHost = toHost

        let ipc = BareStowHost.IPC(
            HostEnd(input: fromWorklet, output: toWorklet),
            kill: { toHost.finish() }
        )
        let router = CommandRouter()
        register(router)
        session = WdkSession(rpc: RPC(ipc, handler: router), ipc: ipc)

        // The bare-rpc session of the worklet, fed with the user frames the host writes. It
        // keeps itself alive while its transport is open.
        let (requests, toRPC) = AsyncStream<Data>.makeStream()
        workletRPC = RPC(
            AnyTransport(requests, write: { toHost.yield(Frame.encode(Frame.user, $0)) }),
            onRequest: { [weak self] request in try await self?.answer(request) }
        )

        Task { [weak self] in
            var decoder = FrameDecoder()
            for await chunk in fromHost {
                for (tag, payload) in decoder.feed(chunk) {
                    if tag == Frame.user {
                        toRPC.yield(payload)
                    } else if decodeControl(payload)?["type"] as? String == "terminate" {
                        self?.stop(ipc)
                    }
                }
            }
            toRPC.finish()
        }

        toHost.yield(Frame.control("ready"))
        try await ipc.ready()
    }

    /// The requests received so far, in the order they arrived.
    var requests: [Request] {
        lock.withLock { receivedRequests }
    }

    /// What happened so far, in order: "received <command>" and "answered <command>".
    var log: [String] {
        lock.withLock { events }
    }

    /// Whether the fake was asked to stop, as `IPC.terminate()` asks.
    var wasStopped: Bool {
        lock.withLock { stopRequested }
    }

    /// Waits until the fake is asked to stop.
    func stopped() async {
        await withCheckedContinuation { continuation in
            let stopped = lock.withLock {
                if !stopRequested { stopWaiters.append(continuation) }
                return stopRequested
            }
            if stopped { continuation.resume() }
        }
    }

    /// Lets the held answers to `command` go, and answers it at once from now on.
    func release(_ command: UInt) {
        let waiting = lock.withLock {
            heldCommands.remove(command)
            return heldAnswers.removeValue(forKey: command) ?? []
        }
        for answer in waiting { answer.resume() }
    }

    /// Sends an event to the host, as the worklet does with the events of its modules.
    func send(event command: UInt, _ json: String) async {
        await workletRPC?.event(command, data: Data(json.utf8))
    }

    /// Ends the fake as a worklet that crashed: its pipe closes and it reports an exit code,
    /// without having been asked to stop.
    func crash(exitCode: Int32) {
        toHost.finish()
        session.ipc.exited(code: exitCode)
    }

    private func answer(_ request: IncomingRequest) async throws {
        let command = request.command
        lock.withLock {
            receivedRequests.append(
                Request(command: command, params: String(decoding: request.data ?? Data(), as: UTF8.self))
            )
            events.append("received \(command)")
        }
        await withCheckedContinuation { continuation in
            let held = lock.withLock {
                if heldCommands.contains(command) {
                    heldAnswers[command, default: []].append(continuation)
                    return true
                }
                return false
            }
            if !held { continuation.resume() }
        }

        switch behaviour {
        case .silent:
            return
        case .sendsMalformedFrames:
            toHost.yield(Frame.encode(Frame.user, Self.zeroLengthFrame))
        case .rejects(let message, let code):
            try await request.reject(message, code: code)
        case .answers:
            lock.withLock { events.append("answered \(command)") }
            try await request.reply(Self.commandsWithResult.contains(command) ? Self.pongReply : Data("{}".utf8))
        }
    }

    /// Stops as a worklet that was asked to: reports its exit code and closes its pipe.
    private func stop(_ ipc: BareStowHost.IPC) {
        let waiters = lock.withLock {
            stopRequested = true
            defer { stopWaiters = [] }
            return stopWaiters
        }
        toHost.yield(Frame.control("exit", ["code": Int(Self.exitCodeWhenStopped)]))
        toHost.finish()
        ipc.exited(code: Self.exitCodeWhenStopped)
        for waiter in waiters { waiter.resume() }
    }
}
