import XCTest

final class MikanAPITypesTests: XCTestCase {

    private func roundTrip(_ variant: MikanVariant) throws -> MikanVariant {
        let data = try JSONEncoder().encode(variant)
        return try JSONDecoder().decode(MikanVariant.self, from: data)
    }

    func testClientInfoCarriesEveryWireField() throws {
        let info = MikanClientInfo(
            clientId: "phone", engineName: "iOS", engineVersion: "26.0", applicationName: "MikanARStreamer",
            applicationVersion: "1.0", xrDeviceName: "iPhone", graphicsAPI: "Metal",
            supportsRGB24: false, supportsRGBA32: false, supportsBGRA32: false, supportsDepth: false)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(info)) as? [String: Any])
        let expected: Set<String> = [
            "clientId", "engineName", "engineVersion", "applicationName", "applicationVersion", "xrDeviceName",
            "graphicsAPI", "supportsRGB24", "supportsRGBA32", "supportsBGRA32", "supportsDepth",
        ]
        XCTAssertEqual(Set(object.keys), expected)
        XCTAssertEqual(object["graphicsAPI"] as? String, "Metal")
    }

    func testVariantWireShape() throws {
        let data = try JSONEncoder().encode(MikanVariant.bool(true))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["value_type"] as? String, "BOOL_TYPE")
        let pointer = try XCTUnwrap(object["value_ptr"] as? [String: Any])
        XCTAssertEqual(pointer["class_name"] as? String, "MikanBoolValue")
        XCTAssertEqual((pointer["value"] as? [String: Any])?["value"] as? Bool, true)
    }

    func testVariantRoundTrips() throws {
        XCTAssertEqual(try roundTrip(.bool(false)), .bool(false))
        XCTAssertEqual(try roundTrip(.int(27015)), .int(27015))
        XCTAssertEqual(try roundTrip(.float(29.97)), .float(29.97))
        XCTAssertEqual(try roundTrip(.string("192.168.1.50")), .string("192.168.1.50"))
    }

    func testVariantClassNames() throws {
        func className(_ variant: MikanVariant) throws -> String? {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(variant)) as? [String: Any])
            return (object["value_ptr"] as? [String: Any])?["class_name"] as? String
        }
        XCTAssertEqual(try className(.int(1)), "MikanIntValue")
        XCTAssertEqual(try className(.float(1)), "MikanFloatValue")
        XCTAssertEqual(try className(.string("")), "MikanStringValue")
    }

    func testUnknownVariantKindIsKeptNotGuessed() throws {
        let text = #"{"value_type":"VECTOR3F_TYPE","value_ptr":{"class_name":"MikanVector3fValue","value":{"value":{"x":1,"y":0,"z":0}}}}"#
        let variant = try JSONDecoder().decode(MikanVariant.self, from: Data(text.utf8))
        XCTAssertEqual(variant, .unsupported(valueType: "VECTOR3F_TYPE"))
        XCTAssertThrowsError(try JSONEncoder().encode(variant))
    }

    func testPropertyGetValueResponseDecodes() throws {
        let text = #"{"propertyValue":{"ownerSystem":"ARKitVideoObjectSystem","ownerComponentClass":"","componentId":12,"fieldName":"base_port","fieldValue":{"value_type":"INT_TYPE","value_ptr":{"class_name":"MikanIntValue","value":{"value":27015}}}}}"#
        let reply = try JSONDecoder().decode(PropertyGetValueResponse.self, from: Data(text.utf8))
        XCTAssertEqual(reply.propertyValue.componentId, 12)
        XCTAssertEqual(reply.propertyValue.fieldValue, .int(27015))
    }

    func testAlignmentReplyAndEventDecode() throws {
        let text = #"{"video_source_id":12,"is_aligned":false,"marker_visible":true,"is_watching":true}"#
        let reply = try JSONDecoder().decode(MikanVideoSourceAlignmentResponse.self, from: Data(text.utf8))
        XCTAssertEqual(reply, MikanVideoSourceAlignmentResponse(video_source_id: 12, is_aligned: false, marker_visible: true, is_watching: true))
        let event = try JSONDecoder().decode(MikanVideoSourceAlignmentEvent.self, from: Data(text.utf8))
        XCTAssertEqual(event.video_source_id, 12)
        XCTAssertEqual(MikanVideoSourceAlignmentEvent.method, "MikanVideoSourceAlignmentEvent")
    }

    func testAlignmentWatchEncodesBothFields() throws {
        let data = try JSONEncoder().encode(SetVideoSourceAlignmentWatch(video_source_id: 12, watch: true))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["video_source_id"] as? Int, 12)
        XCTAssertEqual(object["watch"] as? Bool, true)
        XCTAssertEqual(object.count, 2)
        XCTAssertEqual(SetVideoSourceAlignmentWatch.method, "SetVideoSourceAlignmentWatch")
    }

    func testReturnFeedRequestEncodesEveryField() throws {
        let data = try JSONEncoder().encode(SetCompositorReturnFeed(compositor_id: -1, host: "192.168.1.209", port: 5004, enable: true))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["compositor_id"] as? Int, -1)
        XCTAssertEqual(object["host"] as? String, "192.168.1.209")
        XCTAssertEqual(object["port"] as? Int, 5004)
        XCTAssertEqual(object["enable"] as? Bool, true)
        XCTAssertEqual(object.count, 4)
        XCTAssertEqual(SetCompositorReturnFeed.method, "SetCompositorReturnFeed")
    }

    func testComponentListDecodes() throws {
        let reply = try JSONDecoder().decode(ComponentListResponse.self, from: Data(#"{"componentIdList":[3,12]}"#.utf8))
        XCTAssertEqual(reply.componentIdList, [3, 12])
    }
}
