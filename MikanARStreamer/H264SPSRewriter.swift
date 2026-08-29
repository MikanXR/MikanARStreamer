import Foundation

/// Rewrites an H.264 SPS so its VUI states that the stream needs no frame
/// reordering.
///
/// VideoToolbox is configured with `AllowFrameReordering = false`, so the streams
/// this app produces genuinely contain no reordering and need only the reference
/// frames the SPS already declares. It does not, however, write the VUI
/// `bitstream_restriction` fields that say so. Decoders that find no such
/// statement fall back to the buffer size implied by the profile level, and at
/// 1920x1440 that is large: Level 5.0 implies 10 frames, Level 5.1 implies 16.
///
/// Hardware decoders honour that. Measured against this stream, `nvh264dec` and
/// `d3d11h264dec` both buffered accordingly - 333ms of latency at 30fps with a
/// 101ms standard deviation, and a stall once per keyframe as the buffer flushed
/// and refilled - while `openh264dec`, which ignores it, ran at 51ms with a 12ms
/// standard deviation. The declaration this adds is true rather than merely
/// convenient, so it costs no bandwidth and changes no encoded picture data; only
/// the SPS header grows, by a few bytes, once per keyframe.
enum H264SPSRewriter {

    /// Profiles whose SPS carries the chroma format and scaling list block.
    private static let highProfiles: Set<UInt32> = [
        100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135,
    ]

    /// Return `spsNAL` with a VUI declaring `max_num_reorder_frames = 0`, or nil
    /// if it could not be parsed. The input and output both include the NAL
    /// header byte and emulation prevention bytes, matching what
    /// `CMVideoFormatDescriptionGetH264ParameterSetAtIndex` hands back.
    ///
    /// Returning nil rather than throwing keeps the caller's fallback trivial:
    /// send the original SPS untouched, which is exactly today's behaviour.
    static func withoutFrameReordering(_ spsNAL: Data) -> Data? {
        guard let header = spsNAL.first, (header & 0x1F) == 7, spsNAL.count > 4 else {
            return nil
        }

        let rbsp = removeEmulationPrevention(spsNAL.dropFirst())
        let reader = BitReader(rbsp)
        let writer = BitWriter()

        guard rewrite(reader: reader, writer: writer) else { return nil }

        var out = Data([header])
        out.append(addEmulationPrevention(writer.finish()))
        return out
    }

    // MARK: - SPS walk

    /// Copies the SPS field by field, substituting our own bitstream restriction
    /// at the end. Anything we do not need to change is read and written back
    /// with the same encoding, which round-trips exactly because ue(v) and se(v)
    /// have a single canonical form.
    private static func rewrite(reader: BitReader, writer: BitWriter) -> Bool {
        guard let profileIdc = reader.bits(8) else { return false }
        writer.bits(profileIdc, 8)
        guard let constraints = reader.bits(8) else { return false }
        writer.bits(constraints, 8)
        guard let levelIdc = reader.bits(8) else { return false }
        writer.bits(levelIdc, 8)

        guard copyUE(reader, writer) != nil else { return false }  // seq_parameter_set_id

        if highProfiles.contains(profileIdc) {
            guard let chromaFormatIdc = copyUE(reader, writer) else { return false }
            if chromaFormatIdc == 3 {
                guard copyBits(reader, writer, 1) != nil else { return false }
            }
            guard copyUE(reader, writer) != nil,  // bit_depth_luma_minus8
                  copyUE(reader, writer) != nil,  // bit_depth_chroma_minus8
                  copyBits(reader, writer, 1) != nil  // qpprime_y_zero_transform_bypass_flag
            else { return false }

            guard let scalingPresent = copyBits(reader, writer, 1) else { return false }
            if scalingPresent == 1 {
                let listCount = chromaFormatIdc != 3 ? 8 : 12
                for index in 0..<listCount {
                    guard let present = copyBits(reader, writer, 1) else { return false }
                    if present == 1 {
                        guard copyScalingList(reader, writer, size: index < 6 ? 16 : 64) else { return false }
                    }
                }
            }
        }

        guard copyUE(reader, writer) != nil else { return false }  // log2_max_frame_num_minus4
        guard let pocType = copyUE(reader, writer) else { return false }
        if pocType == 0 {
            guard copyUE(reader, writer) != nil else { return false }
        } else if pocType == 1 {
            guard copyBits(reader, writer, 1) != nil,  // delta_pic_order_always_zero_flag
                  copySE(reader, writer) != nil,       // offset_for_non_ref_pic
                  copySE(reader, writer) != nil        // offset_for_top_to_bottom_field
            else { return false }
            guard let cycleCount = copyUE(reader, writer) else { return false }
            for _ in 0..<cycleCount {
                guard copySE(reader, writer) != nil else { return false }
            }
        }

        // Needed below: max_dec_frame_buffering must be at least this, so the
        // value is read from the stream rather than assumed.
        guard let numRefFrames = copyUE(reader, writer) else { return false }

        guard copyBits(reader, writer, 1) != nil,  // gaps_in_frame_num_value_allowed_flag
              copyUE(reader, writer) != nil,       // pic_width_in_mbs_minus1
              copyUE(reader, writer) != nil        // pic_height_in_map_units_minus1
        else { return false }

        guard let frameMbsOnly = copyBits(reader, writer, 1) else { return false }
        if frameMbsOnly == 0 {
            guard copyBits(reader, writer, 1) != nil else { return false }  // mb_adaptive_frame_field_flag
        }
        guard copyBits(reader, writer, 1) != nil else { return false }  // direct_8x8_inference_flag

        guard let cropping = copyBits(reader, writer, 1) else { return false }
        if cropping == 1 {
            for _ in 0..<4 {
                guard copyUE(reader, writer) != nil else { return false }
            }
        }

        // The VUI is always present on the way out, whether or not it was on the
        // way in, because that is where the restriction lives.
        guard let vuiPresent = reader.bits(1) else { return false }
        writer.bits(1, 1)

        if vuiPresent == 1 {
            guard copyVUIBeforeRestriction(reader, writer) else { return false }
        } else {
            // A minimal VUI: every optional block absent.
            for _ in 0..<8 { writer.bits(0, 1) }
        }

        writeBitstreamRestriction(writer, maxDecFrameBuffering: numRefFrames)

        // rbsp_trailing_bits
        writer.bits(1, 1)
        writer.alignToByte()
        return true
    }

    /// Copies the VUI up to (and consuming) the original bitstream restriction,
    /// which the caller then replaces.
    private static func copyVUIBeforeRestriction(_ reader: BitReader, _ writer: BitWriter) -> Bool {
        guard let aspectPresent = copyBits(reader, writer, 1) else { return false }
        if aspectPresent == 1 {
            guard let idc = copyBits(reader, writer, 8) else { return false }
            if idc == 255 {
                guard copyBits(reader, writer, 16) != nil, copyBits(reader, writer, 16) != nil else { return false }
            }
        }

        guard let overscanPresent = copyBits(reader, writer, 1) else { return false }
        if overscanPresent == 1 {
            guard copyBits(reader, writer, 1) != nil else { return false }
        }

        guard let videoSignalPresent = copyBits(reader, writer, 1) else { return false }
        if videoSignalPresent == 1 {
            guard copyBits(reader, writer, 3) != nil, copyBits(reader, writer, 1) != nil else { return false }
            guard let colourPresent = copyBits(reader, writer, 1) else { return false }
            if colourPresent == 1 {
                for _ in 0..<3 {
                    guard copyBits(reader, writer, 8) != nil else { return false }
                }
            }
        }

        guard let chromaLocPresent = copyBits(reader, writer, 1) else { return false }
        if chromaLocPresent == 1 {
            guard copyUE(reader, writer) != nil, copyUE(reader, writer) != nil else { return false }
        }

        guard let timingPresent = copyBits(reader, writer, 1) else { return false }
        if timingPresent == 1 {
            guard copyBits(reader, writer, 32) != nil,  // num_units_in_tick
                  copyBits(reader, writer, 32) != nil,  // time_scale
                  copyBits(reader, writer, 1) != nil    // fixed_frame_rate_flag
            else { return false }
        }

        guard let nalHRD = copyBits(reader, writer, 1) else { return false }
        if nalHRD == 1 {
            guard copyHRD(reader, writer) else { return false }
        }
        guard let vclHRD = copyBits(reader, writer, 1) else { return false }
        if vclHRD == 1 {
            guard copyHRD(reader, writer) else { return false }
        }
        if nalHRD == 1 || vclHRD == 1 {
            guard copyBits(reader, writer, 1) != nil else { return false }  // low_delay_hrd_flag
        }

        guard copyBits(reader, writer, 1) != nil else { return false }  // pic_struct_present_flag

        // Consume any existing restriction without writing it: ours replaces it.
        guard let existingRestriction = reader.bits(1) else { return false }
        if existingRestriction == 1 {
            guard reader.bits(1) != nil else { return false }  // motion_vectors_over_pic_boundaries_flag
            for _ in 0..<6 {
                guard reader.ue() != nil else { return false }
            }
        }
        return true
    }

    private static func writeBitstreamRestriction(_ writer: BitWriter, maxDecFrameBuffering: UInt32) {
        writer.bits(1, 1)  // bitstream_restriction_flag
        writer.bits(1, 1)  // motion_vectors_over_pic_boundaries_flag
        writer.ue(0)       // max_bytes_per_pic_denom, 0 meaning no limit
        writer.ue(0)       // max_bits_per_mb_denom, 0 meaning no limit
        writer.ue(16)      // log2_max_mv_length_horizontal
        writer.ue(16)      // log2_max_mv_length_vertical

        // The point of the exercise: no reordering, so nothing need be held back.
        writer.ue(0)       // max_num_reorder_frames

        // Must be at least max_num_ref_frames or the stream is non-conformant and
        // a strict decoder may refuse it, so this mirrors the SPS rather than
        // assuming 1.
        writer.ue(maxDecFrameBuffering)
    }

    private static func copyHRD(_ reader: BitReader, _ writer: BitWriter) -> Bool {
        guard let cpbCountMinus1 = copyUE(reader, writer) else { return false }
        guard copyBits(reader, writer, 4) != nil, copyBits(reader, writer, 4) != nil else { return false }
        for _ in 0...cpbCountMinus1 {
            guard copyUE(reader, writer) != nil,
                  copyUE(reader, writer) != nil,
                  copyBits(reader, writer, 1) != nil
            else { return false }
        }
        for _ in 0..<4 {
            guard copyBits(reader, writer, 5) != nil else { return false }
        }
        return true
    }

    private static func copyScalingList(_ reader: BitReader, _ writer: BitWriter, size: Int) -> Bool {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                guard let delta = copySE(reader, writer) else { return false }
                nextScale = (lastScale + Int(delta) + 256) % 256
            }
            lastScale = nextScale == 0 ? lastScale : nextScale
        }
        return true
    }

    // MARK: - Copy helpers

    private static func copyBits(_ reader: BitReader, _ writer: BitWriter, _ count: Int) -> UInt32? {
        guard let value = reader.bits(count) else { return nil }
        writer.bits(value, count)
        return value
    }

    private static func copyUE(_ reader: BitReader, _ writer: BitWriter) -> UInt32? {
        guard let value = reader.ue() else { return nil }
        writer.ue(value)
        return value
    }

    private static func copySE(_ reader: BitReader, _ writer: BitWriter) -> Int32? {
        guard let value = reader.se() else { return nil }
        writer.se(value)
        return value
    }

    // MARK: - Emulation prevention

    /// Strip the 0x03 the encoder inserts to stop payload bytes looking like a
    /// start code, giving the raw RBSP the syntax above is defined over.
    static func removeEmulationPrevention<C: Collection>(_ input: C) -> Data where C.Element == UInt8 {
        var out = Data()
        out.reserveCapacity(input.count)
        var zeros = 0
        for byte in input {
            if zeros >= 2 && byte == 0x03 {
                zeros = 0
                continue
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// Re-insert emulation prevention bytes.
    static func addEmulationPrevention(_ input: Data) -> Data {
        var out = Data()
        out.reserveCapacity(input.count + input.count / 64 + 4)
        var zeros = 0
        for byte in input {
            if zeros >= 2 && byte <= 0x03 {
                out.append(0x03)
                zeros = 0
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }
}

// MARK: - Bit IO

/// Reads big-endian bit fields and exp-Golomb codes from an RBSP.
/// Every read returns nil past the end rather than trapping, so a truncated or
/// malformed SPS falls out as a parse failure instead of a crash.
final class BitReader {
    private let data: Data
    private var bitPos = 0

    init(_ data: Data) { self.data = data }

    func bits(_ count: Int) -> UInt32? {
        guard count > 0, count <= 32, bitPos + count <= data.count * 8 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<count {
            let byte = data[data.startIndex + (bitPos >> 3)]
            let bit = (byte >> (7 - UInt8(bitPos & 7))) & 1
            value = (value << 1) | UInt32(bit)
            bitPos += 1
        }
        return value
    }

    func ue() -> UInt32? {
        var leadingZeros = 0
        while true {
            guard let bit = bits(1) else { return nil }
            if bit == 1 { break }
            leadingZeros += 1
            if leadingZeros > 31 { return nil }
        }
        if leadingZeros == 0 { return 0 }
        guard let remainder = bits(leadingZeros) else { return nil }
        return (1 << UInt32(leadingZeros)) - 1 + remainder
    }

    func se() -> Int32? {
        guard let coded = ue() else { return nil }
        let magnitude = Int32((coded + 1) / 2)
        return coded % 2 == 1 ? magnitude : -magnitude
    }
}

/// Writes big-endian bit fields and exp-Golomb codes.
final class BitWriter {
    private var data = Data()
    private var current: UInt8 = 0
    private var bitCount = 0

    func bits(_ value: UInt32, _ count: Int) {
        guard count > 0, count <= 32 else { return }
        for index in stride(from: count - 1, through: 0, by: -1) {
            let bit = UInt8((value >> UInt32(index)) & 1)
            current = (current << 1) | bit
            bitCount += 1
            if bitCount == 8 {
                data.append(current)
                current = 0
                bitCount = 0
            }
        }
    }

    func ue(_ value: UInt32) {
        let mapped = value &+ 1
        var length = 0
        var probe = mapped
        while probe > 1 {
            probe >>= 1
            length += 1
        }
        // length leading zeros, then the value itself in length+1 bits
        if length > 0 { bits(0, length) }
        bits(mapped, length + 1)
    }

    func se(_ value: Int32) {
        let mapped: UInt32 = value <= 0 ? UInt32(-value) * 2 : UInt32(value) * 2 - 1
        ue(mapped)
    }

    /// Pad to a byte boundary with zeros, as rbsp_trailing_bits requires.
    func alignToByte() {
        while bitCount != 0 {
            bits(0, 1)
        }
    }

    func finish() -> Data {
        alignToByte()
        return data
    }
}
