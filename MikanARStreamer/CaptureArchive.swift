import Foundation

// MARK: - Kinds and roles

/// What kind of shot a capture archive holds. The kind decides how the editor
/// treats the camera; the file extension carries the same name so the editor
/// can route the file to its captures folder, and the two must agree.
enum CaptureArchiveKind: String, CaseIterable, Sendable, Codable, Identifiable {
    /// A stationary camera's still: a clean plate, and the marker image with
    /// its one-frame pose track.
    case stillphoto
    /// A stationary camera's movie with a moving subject: the stillphoto
    /// members plus the movie, which carries no pose track of its own.
    case stillcamera
    /// A moving camera's movie with its per-frame pose track, and on a LiDAR
    /// phone the depth and confidence tracks.
    case trackcamera

    var id: String { rawValue }

    var fileExtension: String { rawValue }

    init?(fileExtension: String) {
        self.init(rawValue: fileExtension.lowercased())
    }

    /// Human-readable name for the mode picker and the captures list.
    var label: String {
        switch self {
        case .stillphoto: return "Still Photo"
        case .stillcamera: return "Still Camera"
        case .trackcamera: return "Track Camera"
        }
    }

    /// The members an archive of this kind must carry. Everything else in
    /// ``CaptureMemberRole`` is optional.
    var requiredRoles: [CaptureMemberRole] {
        switch self {
        case .stillphoto: return [.plateImage]
        case .stillcamera: return [.movie]
        case .trackcamera: return [.movie, .moviePose]
        }
    }
}

/// The roles a member can play. The manifest maps each role to a member name,
/// so an image may be a jpg or a png.
enum CaptureMemberRole: String, CaseIterable, Sendable, Codable, Hashable {
    case plateImage = "plate_image"
    case markerImage = "marker_image"
    case markerPose = "marker_pose"
    case movie
    case moviePose = "movie_pose"
    case depth
    case confidence

    /// The member name a file playing this role gets inside the archive. Images
    /// and movies keep their own extension; the tracks have fixed names.
    func memberName(forSource url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch self {
        case .plateImage: return "plate.\(ext)"
        case .markerImage: return "marker.\(ext)"
        case .markerPose: return "marker.pose.json"
        case .movie: return "movie.\(ext)"
        case .moviePose: return "movie.pose.json"
        case .depth: return "movie.depth.bin"
        case .confidence: return "movie.conf.bin"
        }
    }
}

/// The space the archive's pose tracks are expressed in. A phone capture is
/// always `arkitWorld`: its poses need the editor's marker alignment.
enum CapturePoseSpace: String, Sendable, Codable {
    case arkitWorld = "arkit_world"
    case stage
}

// MARK: - Manifest

/// The `capture.json` member at the front of every capture archive.
struct CaptureManifest: Codable, Sendable, Equatable {
    static let formatName = "mikan-capture"
    static let currentVersion = 1
    static let memberName = "capture.json"

    var format = CaptureManifest.formatName
    var version = CaptureManifest.currentVersion
    var kind: CaptureArchiveKind
    /// The ARKit world origin's UUID. Every pose track in the archive was
    /// recorded in it.
    var sessionId: String
    var poseSpace = CapturePoseSpace.arkitWorld
    /// ISO 8601 UTC, see ``makeCreatedUtc(_:)``.
    var createdUtc: String
    var producer = CaptureManifest.appProducer
    /// A stillcamera that was stopped because the camera moved.
    var interrupted = false
    var members: [CaptureMemberRole: String] = [:]

    enum CodingKeys: String, CodingKey {
        case format
        case version
        case kind
        case sessionId = "session_id"
        case poseSpace = "pose_space"
        case createdUtc = "created_utc"
        case producer
        case interrupted
        case members
    }

    /// `MikanARStreamer <version>`, from the bundle.
    static var appProducer: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "MikanARStreamer \(version)"
    }

    static func makeCreatedUtc(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }

    /// The kind's required roles are present, depth and confidence come
    /// together, the manifest name is not taken, and no two roles share a name.
    func validate() throws {
        guard format == CaptureManifest.formatName else { throw CaptureArchiveError.badManifest("format is \(format)") }
        guard version == CaptureManifest.currentVersion else {
            throw CaptureArchiveError.badManifest("version \(version) is not \(CaptureManifest.currentVersion)")
        }
        guard !sessionId.isEmpty else { throw CaptureArchiveError.badManifest("session_id is empty") }
        for role in kind.requiredRoles where members[role] == nil {
            throw CaptureArchiveError.missingRequiredMember(kind: kind, role: role)
        }
        if (members[.depth] == nil) != (members[.confidence] == nil) {
            throw CaptureArchiveError.badManifest("depth and confidence come together or not at all")
        }
        if members[.depth] != nil, members[.moviePose] == nil {
            throw CaptureArchiveError.badManifest("depth members need a movie_pose track")
        }
        var seen = Set<String>()
        for name in members.values {
            guard name != CaptureManifest.memberName else { throw CaptureArchiveError.reservedMemberName }
            guard CaptureArchiveWriter.isValidMemberName(name) else { throw CaptureArchiveError.invalidMemberName(name) }
            guard seen.insert(name).inserted else { throw CaptureArchiveError.duplicateMemberName(name) }
        }
    }

    static func decode(_ data: Data) throws -> CaptureManifest {
        let manifest: CaptureManifest
        do {
            manifest = try JSONDecoder().decode(CaptureManifest.self, from: data)
        } catch {
            throw CaptureArchiveError.badManifest(error.localizedDescription)
        }
        try manifest.validate()
        return manifest
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// The members map is written as a JSON object keyed by role name, which is
// what the editor reads. Left to the synthesized Codable, a dictionary keyed
// by an enum encodes as a flat array of alternating keys and values.
extension CaptureManifest {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        version = try container.decode(Int.self, forKey: .version)
        kind = try container.decode(CaptureArchiveKind.self, forKey: .kind)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        poseSpace = try container.decode(CapturePoseSpace.self, forKey: .poseSpace)
        createdUtc = try container.decodeIfPresent(String.self, forKey: .createdUtc) ?? ""
        producer = try container.decodeIfPresent(String.self, forKey: .producer) ?? ""
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false

        let named = try container.decode([String: String].self, forKey: .members)
        var members: [CaptureMemberRole: String] = [:]
        for (name, member) in named {
            guard let role = CaptureMemberRole(rawValue: name) else {
                throw CaptureArchiveError.badManifest("member role " + name + " is not a capture role")
            }
            members[role] = member
        }
        self.members = members
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(poseSpace, forKey: .poseSpace)
        try container.encode(createdUtc, forKey: .createdUtc)
        try container.encode(producer, forKey: .producer)
        try container.encode(interrupted, forKey: .interrupted)
        let named = Dictionary(uniqueKeysWithValues: members.map { ($0.key.rawValue, $0.value) })
        try container.encode(named, forKey: .members)
    }
}

// MARK: - Errors

enum CaptureArchiveError: Error, LocalizedError, Equatable {
    case invalidMemberName(String)
    case reservedMemberName
    case duplicateMemberName(String)
    case missingRequiredMember(kind: CaptureArchiveKind, role: CaptureMemberRole)
    case memberTooLarge(String)
    case badManifest(String)
    case kindMismatch(manifest: CaptureArchiveKind, fileExtension: String)
    case notAnArchive(String)
    case cannotWrite(String)
    case memberNotFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidMemberName(let name): return "Member name is not accepted: \(name)"
        case .reservedMemberName: return "\(CaptureManifest.memberName) is reserved for the manifest"
        case .duplicateMemberName(let name): return "Two roles name the member \(name)"
        case .missingRequiredMember(let kind, let role):
            return "A \(kind.rawValue) capture needs a \(role.rawValue) member"
        case .memberTooLarge(let name): return "Member \(name) exceeds the ustar size limit"
        case .badManifest(let detail): return "Bad manifest: \(detail)"
        case .kindMismatch(let manifest, let ext):
            return "The manifest says \(manifest.rawValue) but the extension says \(ext)"
        case .notAnArchive(let detail): return "Not a capture archive: \(detail)"
        case .cannotWrite(let detail): return "Cannot write the archive: \(detail)"
        case .memberNotFound(let name): return "The archive has no member \(name)"
        }
    }
}

// MARK: - ustar header

/// The 512-byte POSIX ustar header block, in the one shape the editor accepts:
/// a regular file with the POSIX magic, no prefix, no link name, and a size
/// under 8 GiB written as eleven octal digits.
enum UstarHeader {
    static let blockSize = 512
    static let nameFieldSize = 100
    /// Eleven octal digits.
    static let maxMemberSize: UInt64 = 0o77777777777

    private static let modeOffset = 100
    private static let uidOffset = 108
    private static let gidOffset = 116
    private static let sizeOffset = 124
    private static let mtimeOffset = 136
    private static let checksumOffset = 148
    private static let typeFlagOffset = 156
    private static let linkNameOffset = 157
    private static let magicOffset = 257
    private static let versionOffset = 263
    private static let devMajorOffset = 329
    private static let devMinorOffset = 337
    private static let prefixOffset = 345

    static func make(name: String, size: UInt64, modificationTime: Date) -> Data {
        var block = Data(count: blockSize)
        block.replaceSubrange(0..<name.utf8.count, with: Array(name.utf8))
        writeOctal(&block, at: modeOffset, width: 8, value: 0o644)
        writeOctal(&block, at: uidOffset, width: 8, value: 0)
        writeOctal(&block, at: gidOffset, width: 8, value: 0)
        writeOctal(&block, at: sizeOffset, width: 12, value: size)
        let seconds = max(0, modificationTime.timeIntervalSince1970)
        writeOctal(&block, at: mtimeOffset, width: 12, value: UInt64(seconds))
        block[typeFlagOffset] = UInt8(ascii: "0")
        block.replaceSubrange(magicOffset..<(magicOffset + 6), with: [0x75, 0x73, 0x74, 0x61, 0x72, 0x00])
        block.replaceSubrange(versionOffset..<(versionOffset + 2), with: [0x30, 0x30])
        writeOctal(&block, at: devMajorOffset, width: 8, value: 0)
        writeOctal(&block, at: devMinorOffset, width: 8, value: 0)

        // Six octal digits, a NUL, then a space
        let checksum = computeChecksum(block)
        let digits = Array(String(format: "%06o", checksum).utf8)
        block.replaceSubrange(checksumOffset..<(checksumOffset + 6), with: digits)
        block[checksumOffset + 6] = 0
        block[checksumOffset + 7] = UInt8(ascii: " ")
        return block
    }

    /// The name and size of a regular-file header, or an error naming what
    /// put the block outside the accepted subset.
    static func parse(_ block: Data) throws -> (name: String, size: UInt64) {
        precondition(block.count == blockSize)
        let bytes = [UInt8](block)

        guard Array(bytes[magicOffset..<(magicOffset + 6)]) == [0x75, 0x73, 0x74, 0x61, 0x72, 0x00],
              Array(bytes[versionOffset..<(versionOffset + 2)]) == [0x30, 0x30] else {
            throw CaptureArchiveError.notAnArchive("header is not a POSIX ustar header")
        }
        guard let stored = readOctal(bytes, at: checksumOffset, width: 8), stored == UInt64(computeChecksum(block)) else {
            throw CaptureArchiveError.notAnArchive("header checksum does not match")
        }
        let typeFlag = bytes[typeFlagOffset]
        guard typeFlag == UInt8(ascii: "0") || typeFlag == 0 else {
            throw CaptureArchiveError.notAnArchive("header type '\(Character(UnicodeScalar(typeFlag)))' is not a regular file")
        }
        guard bytes[prefixOffset..<blockSize].allSatisfy({ $0 == 0 }) else {
            throw CaptureArchiveError.notAnArchive("header carries a path prefix")
        }
        guard bytes[linkNameOffset..<(linkNameOffset + 100)].allSatisfy({ $0 == 0 }) else {
            throw CaptureArchiveError.notAnArchive("header carries a link name")
        }
        guard let size = readOctal(bytes, at: sizeOffset, width: 12) else {
            throw CaptureArchiveError.notAnArchive("header size is not an octal number")
        }
        let nameBytes = bytes[0..<nameFieldSize].prefix { $0 != 0 }
        return (String(decoding: nameBytes, as: UTF8.self), size)
    }

    static func isZeroBlock(_ block: Data) -> Bool {
        block.allSatisfy { $0 == 0 }
    }

    /// The unsigned sum of every byte with the checksum field read as spaces.
    private static func computeChecksum(_ block: Data) -> UInt32 {
        var sum: UInt32 = 0
        for (index, byte) in block.enumerated() {
            if index >= checksumOffset, index < checksumOffset + 8 {
                sum += UInt32(UInt8(ascii: " "))
            } else {
                sum += UInt32(byte)
            }
        }
        return sum
    }

    /// Zero-padded octal in `width - 1` digits followed by a NUL.
    private static func writeOctal(_ block: inout Data, at offset: Int, width: Int, value: UInt64) {
        var remaining = value
        for index in stride(from: width - 2, through: 0, by: -1) {
            block[offset + index] = UInt8(ascii: "0") + UInt8(remaining & 7)
            remaining >>= 3
        }
        block[offset + width - 1] = 0
    }

    /// An octal field terminated by NUL or space. Rejects the base-256 form.
    private static func readOctal(_ bytes: [UInt8], at offset: Int, width: Int) -> UInt64? {
        guard bytes[offset] & 0x80 == 0 else { return nil }
        var index = offset
        let end = offset + width
        while index < end, bytes[index] == UInt8(ascii: " ") { index += 1 }
        var value: UInt64 = 0
        var anyDigit = false
        while index < end {
            let byte = bytes[index]
            if byte == 0 || byte == UInt8(ascii: " ") { break }
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "7") else { return nil }
            value = (value << 3) | UInt64(byte - UInt8(ascii: "0"))
            anyDigit = true
            index += 1
        }
        return anyDigit ? value : nil
    }
}

// MARK: - Writer

/// Writes the uncompressed ustar archive the editor's `CaptureArchiveReader`
/// reads: the manifest as the first member, then each member streamed from
/// its file in chunks, each member's data starting on a 512-byte boundary.
/// The archive is written to a sibling temporary file and renamed into place,
/// so a reader never sees a partial capture.
enum CaptureArchiveWriter {
    private static let copyChunkSize = 1 << 20

    /// 1 to 100 printable ASCII characters, no slash of either kind, and
    /// neither "." nor "..".
    static func isValidMemberName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= UstarHeader.nameFieldSize, name != ".", name != ".." else {
            return false
        }
        return name.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E && $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "\\") }
    }

    /// Writes `url` from the manifest and the member files, naming each member
    /// by its role (``CaptureMemberRole/memberName(forSource:)``) and filling
    /// the manifest's `members` from them. The url's extension must name the
    /// manifest's kind.
    static func write(to url: URL, manifest: CaptureManifest, memberFiles: [CaptureMemberRole: URL]) throws {
        var manifest = manifest
        manifest.members = Dictionary(uniqueKeysWithValues: memberFiles.map { ($0.key, $0.key.memberName(forSource: $0.value)) })
        try manifest.validate()
        guard CaptureArchiveKind(fileExtension: url.pathExtension) == manifest.kind else {
            throw CaptureArchiveError.kindMismatch(manifest: manifest.kind, fileExtension: url.pathExtension)
        }

        let manager = FileManager.default
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        try? manager.removeItem(at: tempURL)
        guard manager.createFile(atPath: tempURL.path, contents: nil) else {
            throw CaptureArchiveError.cannotWrite("cannot create \(tempURL.lastPathComponent)")
        }
        let output = try FileHandle(forWritingTo: tempURL)
        var succeeded = false
        defer {
            try? output.close()
            if !succeeded { try? manager.removeItem(at: tempURL) }
        }

        let now = Date()
        let manifestData = try manifest.encoded()
        try output.write(contentsOf: UstarHeader.make(name: CaptureManifest.memberName, size: UInt64(manifestData.count), modificationTime: now))
        try output.write(contentsOf: manifestData)
        try writePadding(output, size: UInt64(manifestData.count))

        // Role order keeps the archive layout stable: the images and tracks
        // first, the movie and its depth last, which is also upload order
        for role in CaptureMemberRole.allCases {
            guard let file = memberFiles[role], let name = manifest.members[role] else { continue }
            let attributes = try manager.attributesOfItem(atPath: file.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size <= UstarHeader.maxMemberSize else { throw CaptureArchiveError.memberTooLarge(name) }

            try output.write(contentsOf: UstarHeader.make(name: name, size: size, modificationTime: now))
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            var remaining = size
            while remaining > 0 {
                let chunk = try input.read(upToCount: Int(min(UInt64(copyChunkSize), remaining))) ?? Data()
                guard !chunk.isEmpty else { throw CaptureArchiveError.cannotWrite("\(file.lastPathComponent) ended early") }
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            try writePadding(output, size: size)
        }

        // Two zero blocks end the archive
        try output.write(contentsOf: Data(count: 2 * UstarHeader.blockSize))
        try output.close()

        try? manager.removeItem(at: url)
        try manager.moveItem(at: tempURL, to: url)
        succeeded = true
    }

    private static func writePadding(_ output: FileHandle, size: UInt64) throws {
        let padding = (UInt64(UstarHeader.blockSize) - size % UInt64(UstarHeader.blockSize)) % UInt64(UstarHeader.blockSize)
        if padding > 0 {
            try output.write(contentsOf: Data(count: Int(padding)))
        }
    }
}

// MARK: - Reader

/// One regular file inside an archive.
struct CaptureArchiveMember: Sendable, Equatable {
    let name: String
    let dataOffset: UInt64
    let size: UInt64
}

/// Reads the member table of an archive the writer above produced, and
/// members into memory. Used to list the captures panel from the manifest and
/// to read back what the writer wrote.
struct CaptureArchiveReader {
    let url: URL
    let members: [CaptureArchiveMember]

    init(url: URL) throws {
        self.url = url
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw CaptureArchiveError.notAnArchive("cannot open \(url.lastPathComponent)")
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0

        var members: [CaptureArchiveMember] = []
        var offset: UInt64 = 0
        while true {
            guard offset + UInt64(UstarHeader.blockSize) <= fileSize else {
                throw CaptureArchiveError.notAnArchive("archive ends without an end-of-archive block")
            }
            try handle.seek(toOffset: offset)
            guard let block = try handle.read(upToCount: UstarHeader.blockSize), block.count == UstarHeader.blockSize else {
                throw CaptureArchiveError.notAnArchive("read failed at offset \(offset)")
            }
            if UstarHeader.isZeroBlock(block) { break }

            let (name, size) = try UstarHeader.parse(block)
            guard CaptureArchiveWriter.isValidMemberName(name) else { throw CaptureArchiveError.invalidMemberName(name) }
            guard size <= UstarHeader.maxMemberSize else { throw CaptureArchiveError.memberTooLarge(name) }
            let dataOffset = offset + UInt64(UstarHeader.blockSize)
            guard dataOffset + size <= fileSize else {
                throw CaptureArchiveError.notAnArchive("member \(name) runs past the end of the archive")
            }
            if members.isEmpty, name != CaptureManifest.memberName {
                throw CaptureArchiveError.notAnArchive("the first member is \(name), not \(CaptureManifest.memberName)")
            }
            guard !members.contains(where: { $0.name == name }) else { throw CaptureArchiveError.duplicateMemberName(name) }
            members.append(CaptureArchiveMember(name: name, dataOffset: dataOffset, size: size))

            let padded = (size + UInt64(UstarHeader.blockSize) - 1) / UInt64(UstarHeader.blockSize) * UInt64(UstarHeader.blockSize)
            offset = dataOffset + padded
        }
        guard !members.isEmpty else { throw CaptureArchiveError.notAnArchive("archive has no members") }
        self.members = members
    }

    func member(named name: String) -> CaptureArchiveMember? {
        members.first { $0.name == name }
    }

    func readMember(_ member: CaptureArchiveMember) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: member.dataOffset)
        return try handle.read(upToCount: Int(member.size)) ?? Data()
    }

    func readMember(named name: String) throws -> Data {
        guard let member = member(named: name) else { throw CaptureArchiveError.memberNotFound(name) }
        return try readMember(member)
    }

    /// The validated manifest, whose kind must match the file's extension and
    /// whose members must all be in the archive.
    func readManifest() throws -> CaptureManifest {
        let manifest = try CaptureManifest.decode(try readMember(named: CaptureManifest.memberName))
        guard CaptureArchiveKind(fileExtension: url.pathExtension) == manifest.kind else {
            throw CaptureArchiveError.kindMismatch(manifest: manifest.kind, fileExtension: url.pathExtension)
        }
        for name in manifest.members.values where member(named: name) == nil {
            throw CaptureArchiveError.memberNotFound(name)
        }
        return manifest
    }

    /// The member playing a role, by the manifest.
    func member(for role: CaptureMemberRole, in manifest: CaptureManifest) -> CaptureArchiveMember? {
        manifest.members[role].flatMap { member(named: $0) }
    }
}
