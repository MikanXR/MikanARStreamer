import Foundation

// MARK: - Nibble helpers

/// Encode a non-negative integer as a stream of 4-bit nibbles with a continuation bit.
/// Each nibble contributes 3 data bits; the high bit (0x8) signals continuation.
///   value 0 -> [0x0]
///   value 1 -> [0x1]
///   value 7 -> [0x7]
///   value 8 -> [0x8, 0x1]  (continuation on first nibble, then 1)
///   value 127 -> [0x8, 0x8, 0x7]
private func encodeNibbles(_ value: UInt32) -> [UInt8] {
    var remaining = value
    var nibbles: [UInt8] = []

    repeat {
        var nibble = UInt8(remaining & 0x7)
        remaining >>= 3
        if remaining > 0 {
            nibble |= 0x8  // continuation bit
        }
        nibbles.append(nibble)
    } while remaining > 0

    return nibbles
}

/// Decode a variable-length nibble sequence, consuming from `offset` and advancing it.
private func decodeNibbles(_ data: [UInt8], offset: inout Int) -> UInt32 {
    var result: UInt32 = 0
    var shift: UInt32 = 0

    while offset < data.count {
        let nibble = data[offset]
        offset += 1
        result |= UInt32(nibble & 0x7) << shift
        shift += 3
        if nibble & 0x8 == 0 { break }
    }

    return result
}

// MARK: - Zigzag

/// Zigzag encode: map signed Int32 to unsigned UInt32.
///   0 -> 0,  -1 -> 1,   1 -> 2,  -2 -> 3,   2 -> 4, …
private func zigzagEncode(_ value: Int32) -> UInt32 {
    if value >= 0 {
        return UInt32(value * 2)
    } else {
        return UInt32((-value - 1) * 2 + 1)
    }
}

/// Zigzag decode: reverse of zigzag encode.
private func zigzagDecode(_ value: UInt32) -> Int32 {
    let v = Int32(value)
    if v.isMultiple(of: 2) {
        return v / 2
    } else {
        return -(v / 2) - 1
    }
}

// MARK: - Nibble packing

/// Pack a nibble array into bytes: two nibbles per byte, high nibble first.
private func packNibbles(_ nibbles: [UInt8]) -> [UInt8] {
    var bytes: [UInt8] = []
    var i = 0
    while i < nibbles.count {
        let high = nibbles[i]
        let low = (i + 1 < nibbles.count) ? nibbles[i + 1] : 0
        bytes.append((high << 4) | (low & 0xf))
        i += 2
    }
    return bytes
}

/// Unpack a byte array into nibbles: high nibble first, low nibble second.
private func unpackNibbles(_ bytes: [UInt8]) -> [UInt8] {
    var nibbles: [UInt8] = []
    nibbles.reserveCapacity(bytes.count * 2)
    for byte in bytes {
        nibbles.append((byte >> 4) & 0xf)
        nibbles.append(byte & 0xf)
    }
    return nibbles
}

// MARK: - RVL Encode

/// Encode a depth array using the RVL (Run Length Variable length) algorithm.
///
/// The algorithm scans the depth array left-to-right, alternating between two modes:
///
///   1. **Zero-run**: encode the count of consecutive zero (invalid) pixels as a
///      nibble-encoded integer.
///   2. **Non-zero-run**: encode the number of values in the run, then encode each
///      value — the first as-is, subsequent values as zigzag-encoded deltas from
///      the previous value.
///
/// The stream always starts in zero-run mode (the initial zero-run may have length 0
/// if the image begins with valid depth). All nibbles are packed two-per-byte
/// (high nibble first) to produce the final byte array.
///
/// - Parameter depth: array of depth values in micrometers (UInt16).
/// - Returns: compressed byte array.
public func rvlEncode(_ depth: [UInt16]) -> [UInt8] {
    let count = depth.count
    guard count > 0 else { return [] }

    var nibbles: [UInt8] = []
    var i = 0

    while i < count {
        // --- Zero-run mode ---
        var zeroRun = 0
        while i < count && depth[i] == 0 {
            zeroRun += 1
            i += 1
        }
        nibbles.append(contentsOf: encodeNibbles(UInt32(zeroRun)))

        guard i < count else { break }

        // --- Non-zero-run mode ---
        var nonZeroRun = 0
        while i < count && depth[i] != 0 {
            nonZeroRun += 1
            i += 1
        }

        nibbles.append(contentsOf: encodeNibbles(UInt32(nonZeroRun)))

        var prevValue: Int32 = 0
        for j in 0..<nonZeroRun {
            let value = Int32(depth[i - nonZeroRun + j])

            let delta: Int32
            if j == 0 {
                delta = value  // first value: encode as-is
            } else {
                delta = value - prevValue  // subsequent: delta
            }
            prevValue = value

            nibbles.append(contentsOf: encodeNibbles(zigzagEncode(delta)))
        }
    }

    return packNibbles(nibbles)
}

// MARK: - RVL Decode

/// Decode an RVL-encoded byte array back to a depth array.
///
/// - Parameters:
///   - data:          RVL-encoded bytes.
///   - expectedCount: number of UInt16 values to produce (original array length).
/// - Returns: decoded depth array.
public func rvlDecode(_ data: [UInt8], expectedCount: Int) -> [UInt16] {
    guard expectedCount > 0 else { return [] }

    let nibbles = unpackNibbles(data)
    var offset: Int = 0
    var result = [UInt16](repeating: 0, count: expectedCount)
    var pos = 0

    while pos < expectedCount && offset < nibbles.count {
        // --- Zero-run mode ---
        let zeroRun = decodeNibbles(nibbles, offset: &offset)

        for _ in 0..<zeroRun {
            result[pos] = 0
            pos += 1
        }

        guard pos < expectedCount else { break }

        // --- Non-zero-run mode ---
        let runLength = decodeNibbles(nibbles, offset: &offset)

        var prevValue: Int32 = 0
        for k in 0..<runLength {
            let encoded = decodeNibbles(nibbles, offset: &offset)
            let delta = zigzagDecode(encoded)

            let value: Int32
            if k == 0 {
                value = delta
            } else {
                value = prevValue + delta
            }
            prevValue = value

            result[pos] = UInt16(value)
            pos += 1
        }
    }

    return result
}

// MARK: - Confidence RLE

/// Run-length encode a confidence byte array.
///
/// Output format: `[value, runLength]` byte pairs. `runLength` is capped at 255;
/// longer runs are split into multiple pairs.
///
/// - Parameter confidence: array of per-pixel confidence values (0, 1, or 2).
/// - Returns: compressed byte array.
public func packConfidenceRLE(_ confidence: [UInt8]) -> [UInt8] {
    guard !confidence.isEmpty else { return [] }

    var result: [UInt8] = []
    var i = 0

    while i < confidence.count {
        let value = confidence[i]
        var runLength: UInt8 = 0

        while i < confidence.count && runLength < 255 && confidence[i] == value {
            runLength += 1
            i += 1
        }

        result.append(value)
        result.append(runLength)
    }

    return result
}

/// Decode a confidence RLE byte array.
/// Used internally for round-trip verification; the iPhone app never decodes confidence.
public func unpackConfidenceRLE(_ data: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    var i = 0
    while i + 1 < data.count {
        let value = data[i]
        let runLength = data[i + 1]
        result.append(contentsOf: [UInt8](repeating: value, count: Int(runLength)))
        i += 2
    }
    return result
}
