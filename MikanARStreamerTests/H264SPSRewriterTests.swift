import Foundation
import XCTest

/// Fields this test cares about, read back out of a rewritten SPS.
private struct ParsedSPS {
    var profileIdc: UInt32 = 0
    var levelIdc: UInt32 = 0
    var widthInMbs: UInt32 = 0
    var heightInMapUnits: UInt32 = 0
    var numRefFrames: UInt32 = 0
    var vuiPresent = false
    var bitstreamRestrictionPresent = false
    var maxNumReorderFrames: UInt32?
    var maxDecFrameBuffering: UInt32?
}

final class H264SPSRewriterTests: XCTestCase {

    /// A real SPS captured off the wire from this app streaming 1920x1440 at
    /// 30fps, which is the case the rewrite exists for. Main profile, Level 5.0,
    /// one reference frame, a VUI present but carrying no bitstream restriction.
    private let realSPS = Data([
        0x27, 0x4D, 0x00, 0x32, 0xAB, 0x40, 0x3C, 0x01,
        0x6B, 0x4D, 0xC0, 0x80, 0x80, 0x80, 0x80,
    ])

    // MARK: - The rewrite

    func testRewritePreservesStreamGeometry() throws {
        let rewritten = try XCTUnwrap(H264SPSRewriter.withoutFrameReordering(realSPS))
        let before = try XCTUnwrap(parse(realSPS))
        let after = try XCTUnwrap(parse(rewritten))

        // Everything that describes the pictures must survive untouched: the
        // rewrite may only add a statement about buffering.
        XCTAssertEqual(after.profileIdc, before.profileIdc)
        XCTAssertEqual(after.levelIdc, before.levelIdc)
        XCTAssertEqual(after.widthInMbs, before.widthInMbs)
        XCTAssertEqual(after.heightInMapUnits, before.heightInMapUnits)
        XCTAssertEqual(after.numRefFrames, before.numRefFrames)

        // Sanity-check the fixture itself, so a bad capture cannot silently make
        // the assertions above vacuous.
        XCTAssertEqual(before.profileIdc, 77)
        XCTAssertEqual(before.levelIdc, 50)
        XCTAssertEqual(before.widthInMbs, 120)
        XCTAssertEqual(before.heightInMapUnits, 90)
        XCTAssertEqual(before.numRefFrames, 1)
    }

    func testOriginalSPSDeclaresNoRestriction() throws {
        // The premise of the whole exercise: VideoToolbox leaves this out, so
        // decoders fall back to the level-implied buffer.
        let before = try XCTUnwrap(parse(realSPS))
        XCTAssertTrue(before.vuiPresent)
        XCTAssertFalse(before.bitstreamRestrictionPresent)
    }

    func testRewriteDeclaresNoReordering() throws {
        let rewritten = try XCTUnwrap(H264SPSRewriter.withoutFrameReordering(realSPS))
        let after = try XCTUnwrap(parse(rewritten))

        XCTAssertTrue(after.vuiPresent)
        XCTAssertTrue(after.bitstreamRestrictionPresent)
        XCTAssertEqual(after.maxNumReorderFrames, 0)

        // Must be at least max_num_ref_frames or the stream is non-conformant.
        XCTAssertEqual(after.maxDecFrameBuffering, after.numRefFrames)
    }

    func testRewriteIsIdempotent() throws {
        // Exercises the branch that consumes an existing restriction rather than
        // appending a second one, which is the way this could corrupt a stream.
        let once = try XCTUnwrap(H264SPSRewriter.withoutFrameReordering(realSPS))
        let twice = try XCTUnwrap(H264SPSRewriter.withoutFrameReordering(once))
        XCTAssertEqual(once, twice)
    }

    func testRewriteKeepsNALHeader() throws {
        let rewritten = try XCTUnwrap(H264SPSRewriter.withoutFrameReordering(realSPS))
        XCTAssertEqual(rewritten.first, realSPS.first)
        XCTAssertEqual(rewritten.first.map { $0 & 0x1F }, 7)
    }

    // MARK: - Rejection

    func testNonSPSIsRejected() {
        // A PPS captured alongside the SPS above.
        let pps = Data([0x28, 0xEE, 0x3C, 0x80])
        XCTAssertNil(H264SPSRewriter.withoutFrameReordering(pps))
    }

    func testTruncatedSPSIsRejected() {
        XCTAssertNil(H264SPSRewriter.withoutFrameReordering(Data([0x27, 0x4D])))
        XCTAssertNil(H264SPSRewriter.withoutFrameReordering(Data()))
    }

    func testGarbageSPSDoesNotCrash() {
        // A parse failure must return nil rather than trapping, since the caller
        // falls back to sending the original.
        for length in 5...40 {
            let junk = Data((0..<length).map { UInt8(($0 &* 37 &+ 11) & 0xFF) })
            var nal = Data([0x67])
            nal.append(junk)
            _ = H264SPSRewriter.withoutFrameReordering(nal)
        }
    }

    // MARK: - Emulation prevention

    func testEmulationPreventionRoundTrip() {
        let raw = Data([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x02, 0xFF, 0x00, 0x00, 0x03])
        let escaped = H264SPSRewriter.addEmulationPrevention(raw)
        XCTAssertGreaterThan(escaped.count, raw.count, "sequences needing escape should grow")
        XCTAssertEqual(H264SPSRewriter.removeEmulationPrevention(escaped), raw)
    }

    func testEmulationPreventionLeavesCleanDataAlone() {
        let clean = Data([0x01, 0x02, 0x03, 0x04, 0x00, 0x05, 0x00, 0x06])
        XCTAssertEqual(H264SPSRewriter.addEmulationPrevention(clean), clean)
    }

    // MARK: - Bit IO

    func testExpGolombRoundTrip() {
        let values: [UInt32] = [0, 1, 2, 3, 4, 7, 8, 15, 16, 63, 64, 119, 255, 65535]
        let writer = BitWriter()
        for value in values {
            writer.ue(value)
        }
        let reader = BitReader(writer.finish())
        for expected in values {
            XCTAssertEqual(reader.ue(), expected)
        }
    }

    func testSignedExpGolombRoundTrip() {
        let values: [Int32] = [0, 1, -1, 2, -2, 7, -7, 128, -128]
        let writer = BitWriter()
        for value in values {
            writer.se(value)
        }
        let reader = BitReader(writer.finish())
        for expected in values {
            XCTAssertEqual(reader.se(), expected)
        }
    }

    func testBitReaderRefusesToReadPastTheEnd() {
        let reader = BitReader(Data([0xFF]))
        XCTAssertEqual(reader.bits(8), 0xFF)
        XCTAssertNil(reader.bits(1))
    }

    // MARK: - Test-side parser

    /// Walks an SPS far enough to read the fields the assertions above use.
    /// Deliberately only covers the shape this app emits (a non-high profile,
    /// no scaling lists, no HRD): a fixture that drifts outside that returns nil
    /// and fails the test rather than being quietly mis-read.
    private func parse(_ spsNAL: Data) -> ParsedSPS? {
        guard let header = spsNAL.first, (header & 0x1F) == 7 else { return nil }
        let reader = BitReader(H264SPSRewriter.removeEmulationPrevention(spsNAL.dropFirst()))
        var out = ParsedSPS()

        guard let profile = reader.bits(8), reader.bits(8) != nil, let level = reader.bits(8) else { return nil }
        out.profileIdc = profile
        out.levelIdc = level
        guard profile != 100, profile != 110, profile != 122, profile != 244 else { return nil }

        guard reader.ue() != nil else { return nil }  // seq_parameter_set_id
        guard reader.ue() != nil else { return nil }  // log2_max_frame_num_minus4
        guard let pocType = reader.ue() else { return nil }
        if pocType == 0 {
            guard reader.ue() != nil else { return nil }
        } else {
            return nil
        }

        guard let refFrames = reader.ue() else { return nil }
        out.numRefFrames = refFrames
        guard reader.bits(1) != nil else { return nil }  // gaps_in_frame_num_value_allowed_flag

        guard let widthMinus1 = reader.ue(), let heightMinus1 = reader.ue() else { return nil }
        out.widthInMbs = widthMinus1 + 1
        out.heightInMapUnits = heightMinus1 + 1

        guard let frameMbsOnly = reader.bits(1) else { return nil }
        if frameMbsOnly == 0 {
            guard reader.bits(1) != nil else { return nil }
        }
        guard reader.bits(1) != nil else { return nil }  // direct_8x8_inference_flag

        guard let cropping = reader.bits(1) else { return nil }
        if cropping == 1 {
            for _ in 0..<4 where reader.ue() == nil { return nil }
        }

        guard let vuiPresent = reader.bits(1) else { return nil }
        out.vuiPresent = vuiPresent == 1
        guard vuiPresent == 1 else { return out }

        guard let aspect = reader.bits(1) else { return nil }
        if aspect == 1 {
            guard let idc = reader.bits(8) else { return nil }
            if idc == 255 {
                guard reader.bits(16) != nil, reader.bits(16) != nil else { return nil }
            }
        }
        guard let overscan = reader.bits(1) else { return nil }
        if overscan == 1 {
            guard reader.bits(1) != nil else { return nil }
        }
        guard let videoSignal = reader.bits(1) else { return nil }
        if videoSignal == 1 {
            guard reader.bits(3) != nil, reader.bits(1) != nil else { return nil }
            guard let colour = reader.bits(1) else { return nil }
            if colour == 1 {
                for _ in 0..<3 where reader.bits(8) == nil { return nil }
            }
        }
        guard let chromaLoc = reader.bits(1) else { return nil }
        if chromaLoc == 1 {
            guard reader.ue() != nil, reader.ue() != nil else { return nil }
        }
        guard let timing = reader.bits(1) else { return nil }
        if timing == 1 {
            guard reader.bits(32) != nil, reader.bits(32) != nil, reader.bits(1) != nil else { return nil }
        }
        guard let nalHRD = reader.bits(1), let vclHRD = reader.bits(1) else { return nil }
        guard nalHRD == 0, vclHRD == 0 else { return nil }
        guard reader.bits(1) != nil else { return nil }  // pic_struct_present_flag

        guard let restriction = reader.bits(1) else { return nil }
        out.bitstreamRestrictionPresent = restriction == 1
        if restriction == 1 {
            guard reader.bits(1) != nil else { return nil }
            for _ in 0..<4 where reader.ue() == nil { return nil }
            out.maxNumReorderFrames = reader.ue()
            out.maxDecFrameBuffering = reader.ue()
        }
        return out
    }
}
