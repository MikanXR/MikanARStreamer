import AVFoundation
import Foundation

/// Lets `AVPlayer` play a movie that sits inside a capture archive, without
/// copying it out.
///
/// AVFoundation opens media by URL and a member is a byte range of the archive,
/// so the asset is given a URL of a private scheme and this delegate answers
/// its loading requests from the archive file at the member's offset. The
/// content information reply declares byte-range access, which is what lets the
/// player seek, and the `moov` atom `AVAssetWriter` leaves at the end of a file
/// is reached by a range read like any other. Requests arrive on the serial
/// queue the asset is given, and each is answered on the spot, so the file
/// handle is only ever used from that queue.
final class ArchiveMemberResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// A scheme AVFoundation does not know, so every request reaches the delegate.
    static let scheme = "mikan-capture"

    /// Bytes served per `respond(with:)` for a request that wants the rest of
    /// the file, so a request for a whole movie does not read it into memory at once.
    private static let chunkSize = 1 << 20

    let assetURL: URL
    private let handle: FileHandle
    private let dataOffset: UInt64
    private let length: UInt64
    private let contentType: String
    private let queue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.CapturePreview")

    init(archiveURL: URL, member: CaptureArchiveMember, contentType: String = AVFileType.mp4.rawValue) throws {
        handle = try FileHandle(forReadingFrom: archiveURL)
        dataOffset = member.dataOffset
        length = member.size
        self.contentType = contentType
        assetURL = URL(string: "\(Self.scheme)://\(member.name)")!
        super.init()
    }

    deinit {
        try? handle.close()
    }

    /// An asset that plays the member. The asset holds its delegate weakly, so
    /// whoever plays it keeps this loader alive for as long as the player.
    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: assetURL)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(length)
            info.isByteRangeAccessSupported = true
        }

        if let dataRequest = request.dataRequest {
            var offset = UInt64(max(dataRequest.currentOffset, 0))
            let end = dataRequest.requestsAllDataToEndOfResource
                ? length
                : min(length, UInt64(max(dataRequest.requestedOffset, 0)) + UInt64(dataRequest.requestedLength))
            while offset < end, !request.isCancelled {
                let want = Int(min(end - offset, UInt64(Self.chunkSize)))
                do {
                    try handle.seek(toOffset: dataOffset + offset)
                    guard let bytes = try handle.read(upToCount: want), !bytes.isEmpty else { break }
                    dataRequest.respond(with: bytes)
                    offset += UInt64(bytes.count)
                } catch {
                    request.finishLoading(with: error)
                    return true
                }
            }
        }

        if !request.isCancelled {
            request.finishLoading()
        }
        return true
    }
}
