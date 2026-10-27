import XCTest

final class MikanRpcTests: XCTestCase {

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testRequestEncodesTheEnvelope() throws {
        let data = try MikanRpc.encodeRequest(method: "GetVideoSourceAlignment", params: GetVideoSourceAlignment(video_source_id: 5), id: 3)
        let frame = try json(data)
        XCTAssertEqual(frame["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(frame["method"] as? String, "GetVideoSourceAlignment")
        XCTAssertEqual(frame["id"] as? Int, 3)
        let params = try XCTUnwrap(frame["params"] as? [String: Any])
        XCTAssertEqual(params["video_source_id"] as? Int, 5)
        XCTAssertEqual(params.count, 1)
    }

    func testEmptyParamsEncodeAsAnObject() throws {
        struct NoFields: Encodable {}
        let frame = try json(MikanRpc.encodeRequest(method: "X", params: NoFields(), id: 1))
        XCTAssertEqual((frame["params"] as? [String: Any])?.isEmpty, true)
    }

    func testNotificationCarriesNoId() throws {
        let frame = try json(MikanRpc.encodeNotification(method: "DisposeClientRequest", params: DisposeClientRequest(clientId: "phone")))
        XCTAssertNil(frame["id"])
        XCTAssertEqual(frame["method"] as? String, "DisposeClientRequest")
    }

    func testResultFrame() throws {
        let frame = MikanRpc.classify(#"{"id":3,"jsonrpc":"2.0","result":{"app_stage_info":{"app_state_name":"MainMenu"}}}"#)
        guard case .result(let id, let result) = frame else { return XCTFail("\(frame)") }
        XCTAssertEqual(id, 3)
        XCTAssertEqual((try json(result))["app_stage_info"] as? [String: String], ["app_state_name": "MainMenu"])
    }

    func testEmptyResultDecodes() throws {
        let frame = MikanRpc.classify(#"{"jsonrpc":"2.0","id":7,"result":{}}"#)
        guard case .result(_, let result) = frame else { return XCTFail("\(frame)") }
        XCTAssertNoThrow(try JSONDecoder().decode(MikanEmptyResponse.self, from: result))
    }

    func testErrorFrame() {
        let frame = MikanRpc.classify(#"{"error":{"code":-32601,"data":{"resultCode":"UnknownFunction"},"message":"UnknownFunction"},"id":2,"jsonrpc":"2.0"}"#)
        XCTAssertEqual(frame, .error(id: 2, error: MikanRpcError(code: -32601, message: "UnknownFunction", resultCode: "UnknownFunction")))
    }

    func testParseErrorHasNoId() {
        let frame = MikanRpc.classify(#"{"error":{"code":-32700,"data":{"resultCode":"MalformedParameters"},"message":"Parse error"},"id":null,"jsonrpc":"2.0"}"#)
        XCTAssertEqual(frame, .error(id: nil, error: MikanRpcError(code: -32700, message: "Parse error", resultCode: "MalformedParameters")))
    }

    func testEventFrame() throws {
        let frame = MikanRpc.classify(#"{"jsonrpc":"2.0","method":"MikanConnectedEvent","params":{"httpPort":8090,"isClientCompatible":true,"minClientVersion":{"version":1},"serverVersion":{"version":1}}}"#)
        guard case .event(let method, let params) = frame else { return XCTFail("\(frame)") }
        XCTAssertEqual(method, "MikanConnectedEvent")
        let event = try JSONDecoder().decode(MikanConnectedEvent.self, from: params)
        XCTAssertEqual(event, MikanConnectedEvent(serverVersion: MikanClientAPIVersion(version: 1), minClientVersion: MikanClientAPIVersion(version: 1), isClientCompatible: true, httpPort: 8090))
    }

    func testEventWithoutParamsGetsAnEmptyObject() throws {
        let frame = MikanRpc.classify(#"{"jsonrpc":"2.0","method":"MikanVideoSourceOpenedEvent"}"#)
        guard case .event(_, let params) = frame else { return XCTFail("\(frame)") }
        XCTAssertEqual(try json(params).isEmpty, true)
    }

    func testInvalidFrames() {
        guard case .invalid = MikanRpc.classify("not json") else { return XCTFail() }
        guard case .invalid = MikanRpc.classify(#"[{"jsonrpc":"2.0","id":1,"result":{}}]"#) else { return XCTFail("batch") }
        guard case .invalid = MikanRpc.classify(#"{"id":1,"result":{}}"#) else { return XCTFail("no version") }
        guard case .invalid = MikanRpc.classify(#"{"jsonrpc":"2.0","method":"X","id":1}"#) else { return XCTFail("a request to the client") }
        guard case .invalid = MikanRpc.classify(#"{"jsonrpc":"2.0","id":1}"#) else { return XCTFail("no result") }
        guard case .invalid = MikanRpc.classify(#"{"jsonrpc":"2.0","id":1,"result":5}"#) else { return XCTFail("scalar result") }
    }

    func testStringIdIsNotOneThisClientSent() {
        let frame = MikanRpc.classify(#"{"jsonrpc":"2.0","id":"1","error":{"code":-32600,"message":"Invalid"}}"#)
        XCTAssertEqual(frame, .error(id: nil, error: MikanRpcError(code: -32600, message: "Invalid", resultCode: nil)))
    }
}
