import AVFoundation
import CoreMedia
import Foundation

/// Shows an H.264 access unit stream on an `AVSampleBufferDisplayLayer`, which decodes in
/// hardware and displays each sample as it arrives. The latest SPS and PPS make the
/// format description; the picture NAL units of each access unit become one AVCC
/// sample marked for immediate display, so nothing waits on a presentation clock.
/// A parameter set change or a loss gap flushes the layer before the next keyframe.
/// Main actor only, like the layer it drives.
@MainActor
final class H264StreamDecoder {
    let displayLayer = AVSampleBufferDisplayLayer()

    private(set) var framesEnqueued: UInt64 = 0
    private(set) var framesFailed: UInt64 = 0
    /// Times the layer reported a failure or asked for a flush, and its last error
    private(set) var layerFailures: UInt64 = 0
    private(set) var lastLayerError: String?
    /// Set after a flush: pictures are held back until the next keyframe
    private(set) var awaitingKeyframe = true

    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?

    /// Nonisolated so an owner can make its decoder from a nonisolated initializer.
    /// Nothing here touches the layer: the view that hosts it sets how it is shown.
    nonisolated init() {}

    /// Drops the parameter sets and the queued pictures, for a new stream.
    func reset() {
        sps = nil
        pps = nil
        formatDescription = nil
        awaitingKeyframe = true
        framesEnqueued = 0
        framesFailed = 0
        layerFailures = 0
        lastLayerError = nil
        displayLayer.flush()
    }

    /// The layer's own view of the stream, for the `client status` command.
    func statusLines() -> [String] {
        let status: String
        switch displayLayer.status {
        case .unknown: status = "unknown"
        case .rendering: status = "rendering"
        case .failed: status = "failed"
        @unknown default: status = "other"
        }
        let size = displayLayer.frame.size
        return [
            "returnFeedLayer \(status) ready \(displayLayer.isReadyForMoreMediaData) flushNeeded \(displayLayer.requiresFlushToResumeDecoding) hosted \(displayLayer.superlayer != nil) frame \(Int(size.width))x\(Int(size.height))",
            "returnFeedLayerFailures \(layerFailures) error \(lastLayerError ?? "-")",
        ]
    }

    func decode(_ accessUnit: H264AccessUnit) {
        var pictureNALs: [Data] = []
        var parameterSetsChanged = false
        for nal in accessUnit.nalUnits {
            switch (nal.first ?? 0) & 0x1F {
            case 7:
                if sps != nal {
                    sps = nal
                    parameterSetsChanged = true
                }
            case 8:
                if pps != nal {
                    pps = nal
                    parameterSetsChanged = true
                }
            case 1, 5:
                pictureNALs.append(nal)
            default:
                break
            }
        }

        if parameterSetsChanged || formatDescription == nil {
            guard let sps, let pps, let description = Self.makeFormatDescription(sps: sps, pps: pps) else {
                return
            }
            formatDescription = description
            displayLayer.flush()
            awaitingKeyframe = true
        }
        guard let formatDescription, !pictureNALs.isEmpty else { return }

        // A failed layer, or one interrupted by the app leaving the foreground, shows
        // nothing until it is flushed and fed a keyframe
        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            layerFailures += 1
            lastLayerError = displayLayer.error?.localizedDescription ?? (displayLayer.requiresFlushToResumeDecoding ? "flush required" : "failed")
            displayLayer.flush()
            awaitingKeyframe = true
        }
        if awaitingKeyframe {
            guard accessUnit.containsIDR else { return }
            awaitingKeyframe = false
        }

        guard let sampleBuffer = Self.makeSampleBuffer(avcc: Self.avccData(from: pictureNALs), formatDescription: formatDescription) else {
            framesFailed += 1
            return
        }
        displayLayer.enqueue(sampleBuffer)
        framesEnqueued += 1
    }

    // MARK: - Pure pieces

    /// The picture NAL units as one AVCC buffer: each unit behind its 4-byte big-endian length.
    nonisolated static func avccData(from nalUnits: [Data]) -> Data {
        var data = Data()
        for nal in nalUnits {
            let length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: length) { data.append(contentsOf: $0) }
            data.append(nal)
        }
        return data
    }

    nonisolated static func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes -> OSStatus in
            pps.withUnsafeBytes { ppsBytes -> OSStatus in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        return status == noErr ? description : nil
    }

    /// One sample holding the AVCC data, marked to display as soon as it is decoded.
    nonisolated static func makeSampleBuffer(avcc: Data, formatDescription: CMVideoFormatDescription) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let length = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &blockBuffer) == noErr,
            let block = blockBuffer else { return nil }
        let copied = avcc.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sampleSize = length
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer) == noErr, let sample = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sample
    }
}
