import Foundation

/// A request to the editor: its wire name is the C++ struct name, its `Codable` fields are
/// the params object, and `Response` is the struct its reply is read into. Field names are
/// the wire names, since this file is the contract rather than a Swift API over it.
protocol MikanRequest: Encodable, Sendable {
    associatedtype Response: Decodable & Sendable
    static var method: String { get }
}

/// A notification from the editor, named by the C++ event struct.
protocol MikanEvent: Decodable, Sendable {
    static var method: String { get }
}

/// The reply to a request whose response is the plain `MikanResponse`: `result` is `{}`.
struct MikanEmptyResponse: Decodable, Sendable {}

// MARK: - Client lifecycle

/// Every field is required on the wire: the editor's deserializer refuses a params object
/// with a reflected field missing. Only `clientId` has to be non-empty.
struct MikanClientInfo: Codable, Sendable, Equatable {
    var clientId: String
    var engineName: String
    var engineVersion: String
    var applicationName: String
    var applicationVersion: String
    var xrDeviceName: String
    /// A `MikanClientGraphicsApi` name: `UNKNOWN`, `Direct3D11`, `OpenGL`, `Metal`, `Vulkan`, ...
    var graphicsAPI: String
    var supportsRGB24: Bool
    var supportsRGBA32: Bool
    var supportsBGRA32: Bool
    var supportsDepth: Bool
}

struct InitClientRequest: MikanRequest {
    typealias Response = MikanEmptyResponse
    static let method = "InitClientRequest"
    let clientInfo: MikanClientInfo
}

struct DisposeClientRequest: MikanRequest {
    typealias Response = MikanEmptyResponse
    static let method = "DisposeClientRequest"
    let clientId: String
}

struct MikanClientAPIVersion: Decodable, Sendable, Equatable {
    let version: Int
}

/// The first frame the editor sends after the handshake.
struct MikanConnectedEvent: MikanEvent, Equatable {
    static let method = "MikanConnectedEvent"
    let serverVersion: MikanClientAPIVersion
    let minClientVersion: MikanClientAPIVersion
    let isClientCompatible: Bool
    let httpPort: Int
}

// MARK: - Components and properties

struct GetComponentListRequest: MikanRequest {
    typealias Response = ComponentListResponse
    static let method = "GetComponentListRequest"
    let ownerSystem: String
    let componentClassName: String
}

struct ComponentListResponse: Decodable, Sendable, Equatable {
    let componentIdList: [Int]
}

struct PropertyGetValueRequest: MikanRequest {
    typealias Response = PropertyGetValueResponse
    static let method = "PropertyGetValueRequest"
    let ownerSystem: String
    let componentId: Int
    let fieldName: String
}

struct MikanPropertyValue: Decodable, Sendable, Equatable {
    let ownerSystem: String
    let ownerComponentClass: String
    let componentId: Int
    let fieldName: String
    let fieldValue: MikanVariant
}

struct PropertyGetValueResponse: Decodable, Sendable, Equatable {
    let propertyValue: MikanPropertyValue
}

struct PropertySetValueRequest: MikanRequest {
    typealias Response = MikanEmptyResponse
    static let method = "PropertySetValueRequest"
    let ownerSystem: String
    let componentId: Int
    let fieldName: String
    let fieldValue: MikanVariant
}

/// A property value as the editor's serializer writes it: the type name, then a polymorphic
/// holder whose class names the kind and whose `value` carries the payload:
///
///     {"value_type":"BOOL_TYPE","value_ptr":{"class_name":"MikanBoolValue","value":{"value":true}}}
///
/// The editor trusts `value_type` and `class_name` to match the property's descriptor, so
/// only the kinds this app writes are encodable, and every other kind read back is kept as
/// `unsupported` rather than guessed at.
enum MikanVariant: Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case float(Double)
    case string(String)
    case unsupported(valueType: String)
}

extension MikanVariant: Codable {
    private enum CodingKeys: String, CodingKey {
        case valueType = "value_type"
        case valuePtr = "value_ptr"
    }

    private struct Holder<V: Codable>: Codable {
        let value: V
    }

    private struct Pointer<V: Codable>: Codable {
        let class_name: String
        let value: Holder<V>
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let valueType = try container.decode(String.self, forKey: .valueType)
        switch valueType {
        case "BOOL_TYPE":
            self = .bool(try container.decode(Pointer<Bool>.self, forKey: .valuePtr).value.value)
        case "INT_TYPE":
            self = .int(try container.decode(Pointer<Int>.self, forKey: .valuePtr).value.value)
        case "FLOAT_TYPE", "DOUBLE_TYPE":
            self = .float(try container.decode(Pointer<Double>.self, forKey: .valuePtr).value.value)
        case "MK_STRING_TYPE":
            self = .string(try container.decode(Pointer<String>.self, forKey: .valuePtr).value.value)
        default:
            self = .unsupported(valueType: valueType)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool(let value):
            try container.encode("BOOL_TYPE", forKey: .valueType)
            try container.encode(Pointer(class_name: "MikanBoolValue", value: Holder(value: value)), forKey: .valuePtr)
        case .int(let value):
            try container.encode("INT_TYPE", forKey: .valueType)
            try container.encode(Pointer(class_name: "MikanIntValue", value: Holder(value: value)), forKey: .valuePtr)
        case .float(let value):
            try container.encode("FLOAT_TYPE", forKey: .valueType)
            try container.encode(Pointer(class_name: "MikanFloatValue", value: Holder(value: value)), forKey: .valuePtr)
        case .string(let value):
            try container.encode("MK_STRING_TYPE", forKey: .valueType)
            try container.encode(Pointer(class_name: "MikanStringValue", value: Holder(value: value)), forKey: .valuePtr)
        case .unsupported(let valueType):
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "unsupported variant type \(valueType)"))
        }
    }
}

// MARK: - Compositor return feed

/// Asks the editor to send its return feed to this device while the client is connected.
/// The feed is a stream of its own, H.264 at 720 lines and 4000 kbps, whatever the
/// project's RTP outputs are set to. `compositor_id` -1 follows the current scene's
/// compositor. The destination lives on the connection: it goes with the connection or
/// with `enable` false.
struct SetCompositorReturnFeed: MikanRequest {
    typealias Response = MikanEmptyResponse
    static let method = "SetCompositorReturnFeed"
    let compositor_id: Int
    let host: String
    let port: Int
    let enable: Bool
}

// MARK: - Video source alignment

/// The editor's names for the ARKit video source, for the component list and property requests.
enum MikanARKitSource {
    static let systemName = "ARKitVideoObjectSystem"
    static let componentClassName = "ARKitVideoSourceComponent"
    static let basePortField = "base_port"
}

/// Asks the editor to watch the source's frames for the origin marker while this client is
/// connected, so an unaligned stream is aligned even when nothing else in the editor consumes
/// the source. The watch ends with the connection or with `watch` false.
struct SetVideoSourceAlignmentWatch: MikanRequest {
    typealias Response = MikanEmptyResponse
    static let method = "SetVideoSourceAlignmentWatch"
    let video_source_id: Int
    let watch: Bool
}

struct GetVideoSourceAlignment: MikanRequest {
    typealias Response = MikanVideoSourceAlignmentResponse
    static let method = "GetVideoSourceAlignment"
    let video_source_id: Int
}

/// Whether a video source holds a stage alignment, and when it does not, whether the editor
/// is watching its frames for the origin marker and has the marker in view.
struct MikanVideoSourceAlignmentResponse: Decodable, Sendable, Equatable {
    let video_source_id: Int
    let is_aligned: Bool
    let marker_visible: Bool
    let is_watching: Bool
}

struct MikanVideoSourceAlignmentEvent: MikanEvent, Equatable {
    static let method = "MikanVideoSourceAlignmentEvent"
    let video_source_id: Int
    let is_aligned: Bool
    let marker_visible: Bool
    let is_watching: Bool
}
