import Foundation

/// The OpenCV `DICT_6X6_250` ArUco codebook, as the 36 data bits of each marker.
///
/// MikanXR generates and detects markers with OpenCV
/// (`CalibrationPatternFinder::getArucoDictionary`), and the editor cannot read a
/// marker drawn from a different codebook, so these values are extracted from
/// that same dictionary rather than derived independently. Only `DICT_6X6_250` is
/// carried here, which is MikanXR's default; the other predefined dictionaries it
/// offers would each need their own table.
///
/// Each entry packs the 6x6 grid row-major, most significant bit first, with a
/// set bit meaning a white cell.
enum ArucoDictionary {

    /// Grid edge in cells, excluding the one-cell black border a marker is
    /// printed with.
    static let markerSize = 6

    static var count: Int { markerBits.count }

    /// The 36 data bits for `id`, or nil when the id is outside the dictionary.
    static func bits(forId id: Int) -> UInt64? {
        guard markerBits.indices.contains(id) else { return nil }
        return markerBits[id]
    }

    /// True when the cell at (row, column) of `id` is white.
    static func isWhite(id: Int, row: Int, column: Int) -> Bool? {
        guard let value = bits(forId: id),
              (0..<markerSize).contains(row), (0..<markerSize).contains(column)
        else { return nil }
        let shift = 35 - (row * markerSize + column)
        return (value >> UInt64(shift)) & 1 == 1
    }

    private static let markerBits: [UInt64] = [
        0x1E3DD82A6, 0x0EFBA3891, 0x15907EACD, 0xC91B3069E, 0xD607D6E15,   // 0-4
        0xD8E8E0E68, 0x4268B41F5, 0x88A50F29A, 0x307D524FD, 0x3C2F34B3C,   // 5-9
        0x45DFC74E3, 0x48D85B257, 0x710558FC6, 0x86DCFAD07, 0x8D72A93F6,   // 10-14
        0xA2B89DCDE, 0x09FD1E9C4, 0x154DBD18F, 0x300A310E2, 0x4807EFAFD,   // 15-19
        0x56DF11DB6, 0x66883274C, 0x76E8CB781, 0x9A53D9CF3, 0xA9CB84024,   // 20-24
        0xC67549490, 0xC1D288941, 0xE7480852B, 0xEA2FCA848, 0xE963B77B1,   // 25-29
        0xFA36652AF, 0x065BFF7BD, 0x0541D72D6, 0x0CF7246A2, 0x1338A39EB,   // 30-34
        0x15A893E74, 0x3A417EE9E, 0x4F11E26C0, 0x530DB6D20, 0x589BFAE34,   // 35-39
        0x6409E8A0B, 0x60537A891, 0x6159069BA, 0x6BFF78D7B, 0x70AD96A4F,   // 40-44
        0x75846F71A, 0x7A95192FC, 0x8609760AA, 0x8A2D44C3F, 0x93EB78B14,   // 45-49
        0x988DA84D4, 0x9EDE2B3C8, 0xA529E07B8, 0xB593B855F, 0xB7F8E426F,   // 50-54
        0xBC205225E, 0xC04487765, 0xC4C324259, 0xC5A91BD8D, 0xCE73E6B2C,   // 55-59
        0xCD0CA6272, 0xC9435D44D, 0xCFBE80F34, 0xE57D15877, 0xEFC6858E9,   // 60-64
        0xF77EF3772, 0x2CE43F254, 0x2BDCFF4B3, 0x37C7DDBDA, 0xA1A254E0F,   // 65-69
        0xA982C1BB5, 0xD81B49B08, 0x035829F86, 0x07C4095FC, 0x0FE26617B,   // 70-74
        0x144836441, 0x10AD5FFB7, 0x12829553F, 0x16E13184C, 0x187A496B0,   // 75-79
        0x1AE886112, 0x1913AE0A1, 0x1B67B5A17, 0x25DC95F0B, 0x288961F76,   // 80-84
        0x3354146AA, 0x31C16C1F7, 0x33CB18C66, 0x3ECFE490F, 0x464518A3F,   // 85-89
        0x44BA70B67, 0x419C623E8, 0x48D1914A1, 0x54F499F6D, 0x575A9C813,   // 90-94
        0x558355B2C, 0x57B77610F, 0x5C3436FE4, 0x5C48FC77E, 0x5E6EEF402,   // 95-99
        0x5F233B6FF, 0x5B742A632, 0x650FA33AE, 0x65D3175CC, 0x6A9C245AE,   // 100-104
        0x69C5F3042, 0x69D2484EA, 0x7479E2DE6, 0x72CF23EAB, 0x77B1DC414,   // 105-109
        0x7E0C07217, 0x7A6970647, 0x78B2D8707, 0x79C585794, 0x866F59FC6,   // 110-114
        0x82F6727F5, 0x854E2F414, 0x9A1185934, 0x9C7160C97, 0x9DD194FD8,   // 115-119
        0xA21E12E38, 0xAE701C82C, 0xAD01219C1, 0xB0351F9EE, 0xB64AD80D4,   // 120-124
        0xB537314B4, 0xBEAAC7E3B, 0xBB683DBCF, 0xC672F72C1, 0xC1E74DBAB,   // 125-129
        0xCB55EE59D, 0xCBA053724, 0xD0090FCF1, 0xD06C3AD54, 0xD3F120574,   // 130-134
        0xE6E33B1A7, 0xE3533EA4A, 0xE8068EB14, 0xEC07C0597, 0xEAF3803DA,   // 135-139
        0xF63B27D88, 0xF30798379, 0xFE4BBA9B9, 0xABA57D86B, 0xC0D1625AB,   // 140-144
        0x13CE7BAE7, 0x4E81FD617, 0x56E076320, 0x6A708A540, 0x72A898A18,   // 145-149
        0x815D42F80, 0xCF4CC3D5F, 0xD6BB65864, 0xECD313A31, 0xF521F5207,   // 150-154
        0xF91FA5DF7, 0x0024F47A7, 0x00084D882, 0x043CC2F29, 0x047B50211,   // 155-159
        0x067AE4C1D, 0x00AA968A3, 0x04D138E94, 0x0510A80DA, 0x0140B0007,   // 160-164
        0x019D9CEE1, 0x081057E3B, 0x086B97B66, 0x0EE8B860A, 0x0B6C76B9B,   // 165-169
        0x0FDCB98CB, 0x0FCACF3A0, 0x14249FD98, 0x1407201FD, 0x150910D57,   // 170-174
        0x135CD7307, 0x11479ABB6, 0x1CB9A9238, 0x1CDD07766, 0x1F2E7C24B,   // 175-179
        0x196642477, 0x1957D4C84, 0x1FA8F4F04, 0x1B8246ED8, 0x1BAEE10FE,   // 180-184
        0x22A4B63CA, 0x22BF9012F, 0x232C15B40, 0x255AA966C, 0x27A5AFA97,   // 185-189
        0x25F40E425, 0x286655CDE, 0x2C427E0E0, 0x2AB97CBD0, 0x2946E1D23,   // 190-194
        0x2DA628410, 0x2BFB209A6, 0x368CD66BC, 0x3487777C7, 0x34DDEB840,   // 195-199
        0x3791F76F1, 0x3A228E175, 0x3E13BD408, 0x3C9843CA2, 0x39589D179,   // 200-204
        0x3974DAEEB, 0x3F6DBC731, 0x3D6BC050C, 0x39AB27497, 0x46024E25E,   // 205-209
        0x4682BA0BC, 0x42E9CD5AE, 0x44C9B7B3F, 0x40C7D41E9, 0x46D2B4CCE,   // 210-214
        0x43195356B, 0x4122E6DD9, 0x4753A59AB, 0x4E1EF1E08, 0x4E4AC0960,   // 215-219
        0x4E5FAA06F, 0x4A8D32943, 0x491594B39, 0x4D4DDB621, 0x4BA761E81,   // 220-224
        0x49D483D8E, 0x56290EF6C, 0x537ED5FFC, 0x55F5A7AFA, 0x55D5EA64F,   // 225-229
        0x581BAB1DA, 0x5EBE926DD, 0x5F10F99B5, 0x5D1EDFA5C, 0x5F718DF02,   // 230-234
        0x5DE11E468, 0x6033BB247, 0x64581AFE1, 0x63C8DDA76, 0x61DA3D8FD,   // 235-239
        0x6E3A22AFA, 0x6E6105B71, 0x6A89A9E8C, 0x6A97224F5, 0x6B12C3801,   // 240-244
        0x6B684B22A, 0x6F94C1579, 0x6DA6FEA0D, 0x6FEACA457, 0x703D38A60,   // 245-249
    ]
}
