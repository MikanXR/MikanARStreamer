import CoreMedia
import XCTest

final class H264StreamDecoderTests: XCTestCase {

    private let sps = Data([0x27, 0x4D, 0x40, 0x0D, 0xA9, 0x18, 0x28, 0x3F, 0x60, 0x2D, 0x40, 0x80, 0x80, 0x8C, 0x2B, 0x5E, 0xF7, 0xC0, 0x40])
    private let pps = Data([0x28, 0xFE, 0x09, 0x88])

    func testAvccPrefixesEachUnitWithItsLength() {
        let data = H264StreamDecoder.avccData(from: [Data([0x65, 0x01]), Data([0x41, 0x02, 0x03])])
        XCTAssertEqual([UInt8](data), [0, 0, 0, 2, 0x65, 0x01, 0, 0, 0, 3, 0x41, 0x02, 0x03])
        XCTAssertEqual(H264StreamDecoder.avccData(from: []), Data())
    }

    func testFormatDescriptionFromParameterSets() throws {
        let description = try XCTUnwrap(H264StreamDecoder.makeFormatDescription(sps: sps, pps: pps))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_H264)
        XCTAssertNil(H264StreamDecoder.makeFormatDescription(sps: Data([0x27, 0x4D]), pps: pps))
    }

    func testSampleBufferIsMarkedForImmediateDisplay() throws {
        let description = try XCTUnwrap(H264StreamDecoder.makeFormatDescription(sps: sps, pps: pps))
        let avcc = H264StreamDecoder.avccData(from: [Data([0x65, 0x88, 0x84, 0x00])])
        let sample = try XCTUnwrap(H264StreamDecoder.makeSampleBuffer(avcc: avcc, formatDescription: description))
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(sample), avcc.count)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [NSDictionary])
        XCTAssertEqual(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, true)
    }

    @MainActor
    func testDecoderTracksParameterSetsAndCountsFrames() {
        let decoder = H264StreamDecoder()
        decoder.decode(H264AccessUnit(nalUnits: [Data([0x65, 0x88, 0x84])], rtpTimestamp: 1))
        XCTAssertEqual(decoder.framesEnqueued, 0, "no parameter sets yet")
        decoder.decode(H264AccessUnit(nalUnits: [sps, pps, Data([0x65, 0x88, 0x84, 0x00])], rtpTimestamp: 2))
        XCTAssertEqual(decoder.framesEnqueued, 1)
        decoder.decode(H264AccessUnit(nalUnits: [Data([0x41, 0x9A, 0x00])], rtpTimestamp: 3))
        XCTAssertEqual(decoder.framesEnqueued, 2)
        XCTAssertEqual(decoder.framesFailed, 0)
    }
}
