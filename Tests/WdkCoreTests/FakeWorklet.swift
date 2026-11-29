import BareRPC
import BareStowHost
import Foundation
import WdkCore

/// The transport of a worklet that has already ended, for a handle that only has to stop.
private struct EndedTransport: BareStowHost.Transport {
    typealias Element = Data

    func write(_ data: Data) async throws {}

    func makeAsyncIterator() -> AsyncStream<Data>.Iterator {
        AsyncStream<Data> { $0.finish() }.makeAsyncIterator()
    }
}

/// Stand-ins for the worklet: the other end of a bare-rpc session that runs in memory, so that
/// a test decides what the worklet answers.
enum FakeWorklet {
    /// The answer of the fake to `callMethod`: the JSON text of the string "pong".
    static let pongReply = Data(#"{"result":"\"pong\""}"#.utf8)

    /// A frame of length zero, which is not a valid bare-rpc frame.
    static let zeroLengthFrame = Data([0, 0, 0, 0])

    /// Starts a session with a peer that answers every `callMethod` with `pongReply`.
    ///
    /// - Parameter register: The registration the core passes to its start closure.
    static func answeringPong(register: (CommandRouter) -> Void) -> WdkSession {
        let (toWorklet, fromHost) = AsyncStream<Data>.makeStream()
        let (toHost, fromWorklet) = AsyncStream<Data>.makeStream()

        let workletRouter = CommandRouter()
        workletRouter.on(request: callMethodCommand) { _ in pongReply }
        // The session keeps itself alive while its transport is open.
        _ = RPC(
            AnyTransport(
                toWorklet,
                write: { fromWorklet.yield($0) },
                close: { fromWorklet.finish() }
            ),
            handler: workletRouter
        )

        return session(input: toHost, register: register) { fromHost.yield($0) }
    }

    /// Starts a session with a peer that answers every frame it receives with `frame`.
    ///
    /// - Parameters:
    ///   - frame: The bytes the peer writes back.
    ///   - register: The registration the core passes to its start closure.
    static func answeringEveryFrame(with frame: Data, register: (CommandRouter) -> Void) -> WdkSession {
        let (toHost, fromWorklet) = AsyncStream<Data>.makeStream()

        return session(input: toHost, register: register) { _ in fromWorklet.yield(frame) }
    }

    /// The bare-rpc id of the `callMethod` command of the worklet.
    private static let callMethodCommand: UInt = 3

    private static func session(
        input: AsyncStream<Data>,
        register: (CommandRouter) -> Void,
        write: @escaping @Sendable (Data) -> Void
    ) -> WdkSession {
        let router = CommandRouter()
        register(router)
        let rpc = RPC(AnyTransport(input, write: { write($0) }), handler: router)

        let ipc = BareStowHost.IPC(EndedTransport(), kill: {})
        ipc.exited(code: 0)

        return WdkSession(rpc: rpc, ipc: ipc)
    }
}
