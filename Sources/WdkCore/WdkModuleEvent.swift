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

/// An event of a module hosted in the worklet.
public struct WdkModuleEvent: Sendable, Equatable, Decodable {
    /// The module that sent the event.
    public let module: String
    /// The event name, for example `"update"`. A module that fails to start sends `"error"`
    /// with a payload of `name` and `message`.
    public let event: String
    /// The payload as JSON text. The worklet sends `"null"` for an event without one.
    public let payload: String?

    /// - Parameters:
    ///   - module: The module that sent the event.
    ///   - event: The event name.
    ///   - payload: The payload as JSON text.
    public init(module: String, event: String, payload: String?) {
        self.module = module
        self.event = event
        self.payload = payload
    }
}

/// The streams of module events a core handed out.
actor ModuleEventListeners {
    private var listeners: [UUID: (module: String?, events: AsyncStream<WdkModuleEvent>.Continuation)] = [:]

    /// Returns a new stream of the events of `module`, or of every module with `nil`.
    func stream(of module: String?) -> AsyncStream<WdkModuleEvent> {
        let id = UUID()
        let (stream, events) = AsyncStream.makeStream(
            of: WdkModuleEvent.self,
            bufferingPolicy: .bufferingNewest(WdkCore.moduleEventBufferSize)
        )
        events.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        listeners[id] = (module, events)
        return stream
    }

    /// Hands an event to the streams that listen to its module.
    func send(_ event: WdkModuleEvent) {
        for listener in listeners.values where listener.module == nil || listener.module == event.module {
            listener.events.yield(event)
        }
    }

    /// Ends every stream.
    func finish() {
        for listener in listeners.values {
            listener.events.finish()
        }
        listeners = [:]
    }

    private func remove(_ id: UUID) {
        listeners[id] = nil
    }
}
