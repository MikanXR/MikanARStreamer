import Foundation

/// One JSON-RPC 2.0 frame from the editor, classified the way every Mikan runtime does:
/// a frame with an id and a result or an error is a response, a frame with a method and
/// no id is an event, and anything else is invalid.
enum MikanRpcFrame: Equatable, Sendable {
    /// A reply to a request this client sent. `result` is the result object as JSON bytes,
    /// ready for a `Decodable` response type.
    case result(id: Int, result: Data)
    /// A reply that failed. The id is nil when the editor could not read it (a parse error).
    case error(id: Int?, error: MikanRpcError)
    /// A notification from the editor. `params` is the params object as JSON bytes.
    case event(method: String, params: Data)
    case invalid(String)
}

/// The error object of a failed reply. `resultCode` is the `MikanAPIResult` name the editor
/// puts in `data.resultCode`, which is what a runtime reads its result code from.
struct MikanRpcError: Error, Equatable, Sendable {
    let code: Int
    let message: String
    let resultCode: String?
}

/// The JSON-RPC 2.0 envelope every websocket text frame between the editor and a client
/// travels in. Pure functions over text and bytes, so they are tested without a socket.
enum MikanRpc {
    static let version = "2.0"

    /// `{"jsonrpc":"2.0","method":<method>,"params":<params>,"id":<id>}`. The params object
    /// is the request struct's own encoding, an object even when the struct has no fields.
    static func encodeRequest<P: Encodable>(method: String, params: P, id: Int) throws -> Data {
        var frame = try envelope(method: method, params: params)
        frame["id"] = id
        return try JSONSerialization.data(withJSONObject: frame)
    }

    /// The same frame without an id: a notification, which the editor runs and never answers.
    static func encodeNotification<P: Encodable>(method: String, params: P) throws -> Data {
        let frame = try envelope(method: method, params: params)
        return try JSONSerialization.data(withJSONObject: frame)
    }

    private static func envelope<P: Encodable>(method: String, params: P) throws -> [String: Any] {
        let paramsData = try JSONEncoder().encode(params)
        let paramsObject = try JSONSerialization.jsonObject(with: paramsData)
        return ["jsonrpc": version, "method": method, "params": paramsObject]
    }

    static func classify(_ text: String) -> MikanRpcFrame {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .invalid("not a JSON object")
        }
        guard object["jsonrpc"] as? String == version else {
            return .invalid("not a JSON-RPC 2.0 frame")
        }

        let hasId = object.keys.contains("id")
        if let method = object["method"] as? String, !hasId {
            let params = object["params"] as? [String: Any] ?? [:]
            guard let paramsData = try? JSONSerialization.data(withJSONObject: params) else {
                return .invalid("params could not be re-encoded")
            }
            return .event(method: method, params: paramsData)
        }

        guard hasId else {
            return .invalid("neither a response nor an event")
        }

        // A string or null id is one this client never sent, so it stays nil and the
        // reply is dropped by the caller
        let id = object["id"] as? Int
        if let errorObject = object["error"] as? [String: Any] {
            let data = errorObject["data"] as? [String: Any]
            return .error(
                id: id,
                error: MikanRpcError(
                    code: errorObject["code"] as? Int ?? 0,
                    message: errorObject["message"] as? String ?? "",
                    resultCode: data?["resultCode"] as? String))
        }
        if let id, let result = object["result"] {
            guard let resultObject = result as? [String: Any],
                  let resultData = try? JSONSerialization.data(withJSONObject: resultObject) else {
                return .invalid("result is not an object")
            }
            return .result(id: id, result: resultData)
        }
        return .invalid("response without a result or an error")
    }
}
