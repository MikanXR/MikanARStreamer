import Combine
import Foundation

/// How far along one capture's upload is.
///
/// A capture is one row in the list, so it gets one state even though it may put
/// two files on the wire. `uploading` therefore carries a blended fraction: the
/// media file spans 0 to 0.9 when a sidecar follows it, and the sidecar spans
/// 0.9 to 1.0. With no sidecar the media spans the whole range.
enum UploadState: Equatable, Sendable {
    case idle
    case queued
    case uploading(Double)
    case done(storedPath: String)
    case failed(String)
}

/// Uploads captures to MikanXR's HTTP asset endpoint.
///
/// The editor already accepts an asset over `POST /assets/upload`, so a phone
/// take reaches a project without a cable or a hand-run `devicectl` copy. One
/// file goes at a time through a single pump task rather than in parallel: a
/// take is tens of megabytes over the same Wi-Fi link the live stream uses, and
/// a sequential queue keeps the progress a row shows honest.
///
/// Deliberately free of SwiftUI, UIKit and AVFoundation so the URL building and
/// folder mapping can be unit tested on the simulator.
@MainActor
final class CaptureUploader: ObservableObject {

    /// One state per capture, keyed by its media URL. Rows read this directly,
    /// so a capture the uploader has never seen simply has no entry.
    @Published private(set) var states: [URL: UploadState] = [:]

    /// The queue the pump drains, and the pump itself. Both main-actor confined,
    /// so `upload` appending while the pump runs needs no lock.
    private var queue: [PendingUpload] = []
    private var pump: Task<Void, Never>?

    /// Whether anything is in flight or waiting.
    var isUploading: Bool { pump != nil }

    /// Constructed off the main actor by ``StreamingSession``, which is created
    /// before any view exists. Nothing but the empty defaults above is touched.
    nonisolated init() {}

    // MARK: - Destination

    /// The MikanXR asset folder a capture belongs in. Movies feed a File Video
    /// Source, photos are consumed as textures by the marker alignment flow. A
    /// pose sidecar goes to its media's folder, because the editor finds it by
    /// looking beside the media.
    nonisolated static func folderId(for kind: CaptureKind) -> String {
        switch kind {
        case .movie: return "movies"
        case .photo: return "textures"
        }
    }

    /// The upload endpoint for one file, or nil when the host is empty.
    ///
    /// The query is percent-encoded by hand rather than through `queryItems`,
    /// whose allowed set leaves `&` and `=` untouched: a take name carrying
    /// either would otherwise split into extra parameters on the editor side.
    nonisolated static func uploadURL(host: String, port: Int, folder: String, name: String) -> URL? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = "http"
        components.host = trimmedHost
        components.port = port
        components.path = "/assets/upload"
        components.percentEncodedQuery = "folder=\(percentEncode(folder))&name=\(percentEncode(name))"
        return components.url
    }

    private nonisolated static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - Queue

    /// Queue captures for upload to `host`. A capture already queued or in
    /// flight is ignored, so tapping Upload twice does not send it twice.
    func upload(_ captures: [Capture], host: String, port: Int) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }

        for capture in captures {
            guard !isPending(capture.mediaURL) else { continue }
            queue.append(PendingUpload(capture: capture, host: trimmedHost, port: port))
            states[capture.mediaURL] = .queued
        }

        startPump()
    }

    private func isPending(_ mediaURL: URL) -> Bool {
        switch states[mediaURL] {
        case .queued, .uploading: return true
        default: return false
        }
    }

    private func startPump() {
        guard pump == nil, !queue.isEmpty else { return }

        pump = Task { [weak self] in
            while let next = self?.dequeue() {
                await self?.send(next)
            }
            self?.pump = nil
        }
    }

    private func dequeue() -> PendingUpload? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    /// One pending capture. `Capture` is `Sendable`, so nothing here has to be
    /// copied out before the pump task picks it up.
    private struct PendingUpload: Sendable {
        let capture: Capture
        let host: String
        let port: Int
    }

    // MARK: - Transfer

    private func send(_ pending: PendingUpload) async {
        let capture = pending.capture
        let mediaURL = capture.mediaURL
        let folder = Self.folderId(for: capture.kind)
        let mediaShare = capture.sidecarURL == nil ? 1.0 : 0.9

        states[mediaURL] = .uploading(0)

        let mediaResult = await put(
            file: mediaURL,
            name: capture.name,
            folder: folder,
            pending: pending,
            progress: { [weak self] fraction in
                Task { @MainActor in self?.states[mediaURL] = .uploading(fraction * mediaShare) }
            })

        guard case .success(let storedPath) = mediaResult else {
            if case .failure(let message) = mediaResult {
                states[mediaURL] = .failed(message)
                DebugLog.warning("CaptureUploader", "Upload of \(capture.name) failed: \(message)")
            }
            return
        }

        guard let sidecarURL = capture.sidecarURL else {
            finish(mediaURL, storedPath: storedPath, name: capture.name)
            return
        }

        let sidecarResult = await put(
            file: sidecarURL,
            name: sidecarURL.lastPathComponent,
            folder: folder,
            pending: pending,
            progress: { [weak self] fraction in
                Task { @MainActor in self?.states[mediaURL] = .uploading(mediaShare + fraction * (1 - mediaShare)) }
            })

        if case .failure(let message) = sidecarResult {
            states[mediaURL] = .failed("pose track: \(message)")
            DebugLog.warning("CaptureUploader", "Upload of \(sidecarURL.lastPathComponent) failed: \(message)")
            return
        }

        finish(mediaURL, storedPath: storedPath, name: capture.name)
    }

    private func finish(_ mediaURL: URL, storedPath: String, name: String) {
        states[mediaURL] = .done(storedPath: storedPath)
        DebugLog.info("CaptureUploader", "Uploaded \(name) to \(storedPath)")
    }

    /// POST one file's bytes. Returns the editor's `storedPath` on success, or a
    /// message fit to show in a row on failure.
    private func put(
        file: URL,
        name: String,
        folder: String,
        pending: PendingUpload,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> TransferOutcome {
        guard let url = Self.uploadURL(host: pending.host, port: pending.port, folder: folder, name: name) else {
            return .failure("invalid upload address")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        do {
            let delegate = UploadProgressDelegate(onProgress: progress)
            let (data, response) = try await URLSession.shared.upload(
                for: request, fromFile: file, delegate: delegate)

            guard let http = response as? HTTPURLResponse else {
                return .failure("no HTTP response")
            }
            guard http.statusCode == 200 else {
                let reported = Self.jsonString(data, key: "error")
                    ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                return .failure("HTTP \(http.statusCode): \(reported)")
            }

            return .success(Self.jsonString(data, key: "storedPath") ?? name)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// One string field out of the endpoint's small JSON reply. Anything that
    /// does not parse is treated as an absent field rather than an error: the
    /// HTTP status already decided whether the upload landed.
    private nonisolated static func jsonString(_ data: Data, key: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object[key] as? String
    }
}

// MARK: - Transfer result

/// What one file's transfer produced: the editor's stored path, or a message
/// short enough to show in a list row.
private enum TransferOutcome {
    case success(String)
    case failure(String)
}

// MARK: - Progress

/// Relays `URLSession`'s byte counts to one closure.
///
/// A per-task delegate rather than a session-wide one, so each transfer's
/// progress reaches exactly the row that asked for it. The closure is called on
/// the session's own delegate queue, so it hops to the main actor itself.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(min(1.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}
