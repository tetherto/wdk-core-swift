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

/// What a call on `WdkCore` throws, next to `CancellationError`.
public enum WDKError: Error, Sendable, Equatable {
    /// The worklet answered the call with an error.
    case worklet(WorkletFailure)
    /// The worklet did not answer within the deadline of the call. The worklet keeps running.
    case timeout
    /// The worklet is not running: it could not start, it died, or it was shut down while
    /// the call was waiting.
    case workletStopped(WorkletStop)
    /// The worklet answered with something the core cannot read.
    case invalidResponse(String)
}

extension WDKError {
    /// An error the worklet answered a call with.
    public struct WorkletFailure: Sendable, Equatable {
        /// Which kind of call failed.
        public let code: Code
        /// The name of the thrown error, for example `"TransactionError"`.
        public let name: String
        /// The message of the thrown error.
        public let message: String
        /// The simple properties of the thrown error.
        public let details: [String: Detail]

        /// The reason a wallet error carries, for example `"INSUFFICIENT_BALANCE"`: the string
        /// in `details["reason"]`.
        public var reason: String? {
            if case .string(let reason)? = details["reason"] { return reason }
            return nil
        }

        /// - Parameters:
        ///   - code: Which kind of call failed.
        ///   - name: The name of the thrown error.
        ///   - message: The message of the thrown error.
        ///   - details: The simple properties of the thrown error.
        public init(code: Code, name: String, message: String, details: [String: Detail] = [:]) {
            self.code = code
            self.name = name
            self.message = message
            self.details = details
        }
    }

    /// The code of a worklet error. More codes can appear in later worklets.
    public struct Code: RawRepresentable, Hashable, Sendable, Decodable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        /// An unexpected failure in the worklet's own code.
        public static let internalError = Code(rawValue: "INTERNAL_ERROR")
        /// The WDK is not initialized, or it failed to initialize.
        public static let wdkManagerInit = Code(rawValue: "WDK_MANAGER_INIT")
        /// The request is missing or not valid.
        public static let badRequest = Code(rawValue: "BAD_REQUEST")
        /// The method is not in the list of allowed methods.
        public static let methodNotAllowed = Code(rawValue: "METHOD_NOT_ALLOWED")
        /// The seed or the entropy could not be decrypted with the given key.
        public static let decryptionFailed = Code(rawValue: "DECRYPTION_FAILED")
        /// A wallet threw.
        public static let walletError = Code(rawValue: "WALLET_ERROR")
        /// A protocol threw.
        public static let protocolError = Code(rawValue: "PROTOCOL_ERROR")
        /// A module threw.
        public static let moduleError = Code(rawValue: "MODULE_ERROR")
    }

    /// A simple property of an error.
    public enum Detail: Sendable, Equatable, Decodable {
        case string(String)
        case number(Double)
        case bool(Bool)

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) {
                self = .string(string)
            } else if let bool = try? value.decode(Bool.self) {
                self = .bool(bool)
            } else {
                self = .number(try value.decode(Double.self))
            }
        }
    }

    /// Why the worklet is not running.
    public struct WorkletStop: Sendable, Equatable {
        /// The kind of stop as bare-stow reports it, for example `"WORKER_EXITED"`,
        /// `"WORKER_KILLED"` or `"WORKER_TIMEOUT"`. `nil` when the stop has none: the session
        /// was closed or failed, or a start closure threw an error of its own.
        public let code: String?
        /// The message of the stop.
        public let message: String
        /// The exit code of a worklet that exited.
        public let exitCode: Int32?

        /// - Parameters:
        ///   - code: The kind of stop as bare-stow reports it, if it has one.
        ///   - message: The message of the stop.
        ///   - exitCode: The exit code of a worklet that exited.
        public init(code: String?, message: String, exitCode: Int32? = nil) {
            self.code = code
            self.message = message
            self.exitCode = exitCode
        }
    }
}

extension WDKError.WorkletFailure: Decodable {
    /// The code reported for an error the worklet sent without one.
    private static let unknownCode = "UNKNOWN"

    /// The name reported for an error the worklet sent without its description.
    private static let defaultName = "Error"

    private enum CodingKeys: String, CodingKey {
        case code, name, message, details
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        code = try fields.decode(WDKError.Code.self, forKey: .code)
        name = try fields.decode(String.self, forKey: .name)
        message = try fields.decode(String.self, forKey: .message)
        details = try fields.decodeIfPresent([String: WDKError.Detail].self, forKey: .details) ?? [:]
    }

    /// Converts the error the worklet rejected a request with. Its message is the JSON of a
    /// structured error. A rejection without one, for example of an unknown command, keeps
    /// the code and the text of the RPC layer.
    init(_ error: RPCRemoteError) {
        self = (try? JSONDecoder().decode(Self.self, from: Data(error.message.utf8))) ?? Self(
            code: WDKError.Code(rawValue: error.code.isEmpty ? Self.unknownCode : error.code),
            name: Self.defaultName,
            message: error.message
        )
    }
}

extension WDKError.WorkletStop {
    /// Converts the error that kept a worklet from starting or ended its session.
    init(_ error: Error) {
        let worker = error as? WorkerError
        self.init(
            code: worker?.code,
            message: worker?.message ?? String(describing: error),
            exitCode: worker?.exitCode
        )
    }
}

extension WDKError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .worklet(let failure):
            return "RPC Error [\(failure.code.rawValue)]: \(failure.message)"
        case .timeout:
            return "Timeout: the worklet did not answer within the deadline of the call"
        case .workletStopped(let stop):
            return "IPC Error: \(stop.message)"
        case .invalidResponse(let message):
            return "Invalid Response: \(message)"
        }
    }
}
