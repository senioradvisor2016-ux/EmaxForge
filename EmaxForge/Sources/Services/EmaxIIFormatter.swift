import Foundation

/// Builds EMAX II hard disk images from scratch, byte-identical to what EMXP v3.11.05
/// produces with "Create new (blank) EMAX-II Hard Disk Image" (optionally with an OS).
///
/// Verified against EMXP for the presets (96/239/481/633/962 MB) and 60+ custom sizes
/// between 1 and 1024 MB. The Python harness has the same implementation
/// (agent-harness/cli_anything/emaxforge/core/emax2_format.py) with byte-exact tests.
///
/// Layout (little-endian, 512-byte sectors):
/// - sector 0: header "EMX2", checksum word at 0x1FE
/// - sector 1: UInt32 (BNT start + 1), then 0x80 fill
/// - sectors 2...: FAT, one UInt16 per cluster (0x8000 reserved, 0x7FFF end of chain)
/// - "Designed by S&M." block (0xFF fill)
/// - bank name table (BNT): entry 0 = "EMAX2 Software" (the OS), rest 0x42 fill
/// - data area: clusters of (64 << shift) sectors; the OS lives at cluster 1
enum EmaxIIFormatter {

    static let sectorSize = 512

    /// Last LBA of the devices EMXP's preset sizes are modelled on.
    static let presetLastLBA: [Int: Int] = [
        96: 196_607,     // ZIP 100
        239: 489_531,    // ZIP 250
        481: 984_814,    // HD 512 MB
        633: 1_296_511,  // CD 650 MB
        962: 1_969_630   // HD 1 GB
    ]

    static let sizeRangeMB = 1...1024

    /// Sectors EMXP reserves for the OS when it formats a disk.
    static let osReservedSectors = 504

    /// An EMXP EMAX-II OS file (.EMX) is 520 sectors.
    static let emxOSFileBytes = 520 * 512

    enum FormatError: LocalizedError {
        case sizeOutOfRange(Int)
        case notAnOSFile
        case noOSInImage
        case osTooLarge

        var errorDescription: String? {
            switch self {
            case .sizeOutOfRange(let mb): return "Size must be 1-1024 MB (got \(mb) MB)"
            case .notAnOSFile: return "Not an EMAX-II OS file (.EMX) or EMAX II disk image with an OS"
            case .noOSInImage: return "The selected disk image has no operating system"
            case .osTooLarge: return "The OS is larger than the reserved OS area"
            }
        }
    }

    struct Geometry: Equatable {
        let lastLBA: Int
        let usableSectors: Int
        let clusterShift: Int
        let sectorsPerCluster: Int
        let fatSectors: Int
        let smSectors: Int
        let bntSectors: Int
        let clusters: Int

        let fatStart = 2
        var smStart: Int { fatStart + fatSectors }
        var bntStart: Int { smStart + smSectors }
        var dataStart: Int { bntStart + bntSectors }
        var clusterBytes: Int { sectorsPerCluster * 512 }
        var imageBytes: Int {
            let sectors = dataStart + clusters * sectorsPerCluster
            return (sectors + 3) / 4 * 4 * 512
        }
    }

    // MARK: - Geometry

    /// EMXP's last-LBA value for a size in MB (preset, or "Specify another size").
    static func lastLBA(forSizeMB mb: Int) throws -> Int {
        if let preset = presetLastLBA[mb] { return preset }
        guard sizeRangeMB.contains(mb) else { throw FormatError.sizeOutOfRange(mb) }
        return min(mb * 2048, 0x1F_FFFF)
    }

    static func geometry(lastLBA: Int) -> Geometry {
        let usable = lastLBA & ~0xFF
        var shift = 1
        while usable / (64 << shift) > 1792 { shift += 1 }
        let spc = 64 << shift
        // ceil(usable / spc / 256) and ceil(usable / spc / 16), computed exactly
        let fatSectors = ceilDiv(usable, spc * 256)
        let smNominal = usable > 20480 ? (usable - 20480) / 327_680 + 1 : 1
        let smSectors = min(smNominal, 6)
        let bntSectors = max(ceilDiv(usable, spc * 16), 2) + 15 * smSectors + 3 * (smNominal - smSectors)
        let dataStart = 2 + fatSectors + smSectors + bntSectors
        let clusters = (usable - dataStart) / spc
        return Geometry(lastLBA: lastLBA, usableSectors: usable, clusterShift: shift,
                        sectorsPerCluster: spc, fatSectors: fatSectors, smSectors: smSectors,
                        bntSectors: bntSectors, clusters: clusters)
    }

    private static func ceilDiv(_ a: Int, _ b: Int) -> Int { (a + b - 1) / b }

    // MARK: - Metadata

    /// Sum of the first 255 little-endian words of sector 0 (stored at 0x1FE).
    static func headerChecksum(_ sector0: Data) -> UInt16 {
        let bytes = [UInt8](sector0.prefix(510))
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum &+= UInt32(bytes[i]) | (UInt32(bytes[i + 1]) << 8)
            i += 2
        }
        return UInt16(truncatingIfNeeded: sum)
    }

    /// Sectors 0 ..< dataStart of a freshly formatted image.
    static func metadata(for g: Geometry, osInstalled: Bool = false) -> Data {
        var m = [UInt8](repeating: 0, count: g.dataStart * sectorSize)

        // Sector 0: header
        m.replaceSubrange(0..<4, with: Array("EMX2".utf8))
        let fields: [Int] = [g.usableSectors, g.smStart, g.smSectors, g.bntStart, g.bntSectors,
                             g.fatStart, g.fatSectors, g.dataStart, g.clusters]
        for (i, value) in fields.enumerated() { putU32(&m, 4 + 4 * i, value) }
        m[0x28] = UInt8(g.clusterShift)
        m[0x29] = 1
        putU32(&m, 0x2A, g.lastLBA)
        m[0x32] = 0x02
        m[0x33] = 0x0D
        putU16(&m, 0x1FE, Int(headerChecksum(Data(m[0..<sectorSize]))))

        // Sector 1
        putU32(&m, sectorSize, g.bntStart + 1)
        for i in (sectorSize + 4)..<(2 * sectorSize) { m[i] = 0x80 }

        // FAT: reserved entry 0, OS chain from cluster 1, entries past the last cluster reserved
        let fat = g.fatStart * sectorSize
        let osClusters = max(1, ceilDiv(osReservedSectors, g.sectorsPerCluster))
        putU16(&m, fat, 0x8000)
        for i in 1...osClusters {
            putU16(&m, fat + 2 * i, i < osClusters ? i + 1 : 0x7FFF)
        }
        if g.clusters + 1 < g.fatSectors * 256 {
            for i in (g.clusters + 1)..<(g.fatSectors * 256) { putU16(&m, fat + 2 * i, 0x8000) }
        }

        // "Designed by S&M." block
        let sm = g.smStart * sectorSize
        for i in sm..<(sm + g.smSectors * sectorSize) { m[i] = 0xFF }
        m.replaceSubrange(sm..<(sm + 16), with: Array("Designed by S&M.".utf8))
        putU16(&m, sm + 16, 0x4000)
        putU16(&m, sm + 18, g.bntStart)

        // Bank name table: OS entry, then 0x42 fill (EMXP zeroes the rest once an OS is installed)
        let bnt = g.bntStart * sectorSize
        let fill: UInt8 = osInstalled ? 0x00 : 0x42
        for i in (bnt + sectorSize)..<(g.dataStart * sectorSize) { m[i] = fill }
        if osInstalled {
            for i in (bnt + 32)..<(bnt + sectorSize) { m[i] = 0 }
        }
        let lastSectors = osReservedSectors - (osClusters - 1) * g.sectorsPerCluster
        m.replaceSubrange(bnt..<(bnt + 14), with: Array("EMAX2 Software".utf8))
        putU16(&m, bnt + 16, 0x7800)
        putU16(&m, bnt + 18, 1)
        putU16(&m, bnt + 20, osClusters)
        putU16(&m, bnt + 22, lastSectors)
        putU16(&m, bnt + 24, 0x0200)
        putU16(&m, bnt + 26, osInstalled ? 0x0081 : 0x0080)
        return Data(m)
    }

    // MARK: - Operating system

    /// OS version ("2.14") if `data` is an EMXP EMAX-II .EMX OS file.
    static func emxOSVersion(_ data: Data) -> String? {
        guard data.count == emxOSFileBytes else { return nil }
        let start = data.startIndex + 393 * sectorSize
        let tag = data[start..<(start + 16)]
        guard tag.starts(with: Array("Emax II rev ".utf8)) else { return nil }
        return String(decoding: tag.dropFirst(12), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }

    /// The bytes EMXP writes at cluster 1 for an .EMX OS file:
    /// file sectors 0-367, then 393-512, then 368 (verified with OS rev 2.14).
    static func osData(fromEMX data: Data) throws -> Data {
        guard emxOSVersion(data) != nil else { throw FormatError.notAnOSFile }
        let base = data.startIndex
        var out = Data()
        for (a, b) in [(0, 368), (393, 513), (368, 369)] {
            out.append(data[(base + a * sectorSize)..<(base + b * sectorSize)])
        }
        return out
    }

    /// The OS area (cluster 1 onward, as BNT entry 0 describes it) of an existing image.
    static func osData(fromImage image: Data) throws -> Data {
        let bytes = [UInt8](image)
        guard bytes.count > 0x30, Array(bytes[0..<4]) == Array("EMX2".utf8) else {
            throw FormatError.notAnOSFile
        }
        let bntStart = getU32(bytes, 0x10)
        let dataStart = getU32(bytes, 0x20)
        let spc = 64 << Int(bytes[0x28])
        let e = bntStart * sectorSize
        guard bytes.count >= e + 32,
              Array(bytes[e..<(e + 14)]) == Array("EMAX2 Software".utf8),
              bytes[e + 26] == 0x81 else {
            throw FormatError.noOSInImage
        }
        let first = getU16(bytes, e + 18)
        let count = getU16(bytes, e + 20)
        let last = getU16(bytes, e + 22)
        let sectors = (count - 1) * spc + last
        let start = (dataStart + (first - 1) * spc) * sectorSize
        let end = min(start + sectors * sectorSize, bytes.count)
        guard start < end else { throw FormatError.noOSInImage }
        return Data(bytes[start..<end])
    }

    /// OS bytes from an .EMX OS file or from an EMAX II disk image that has an OS.
    static func loadOSData(from url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        if data.starts(with: Array("EMX2".utf8)) {
            return try osData(fromImage: data)
        }
        return try osData(fromEMX: data)
    }

    // MARK: - Writing

    /// Format a new image at `url`. Pass `osData` to install an OS (EMXP's "select OS" step).
    @discardableResult
    static func createImage(at url: URL, sizeMB: Int, osData: Data? = nil) throws -> Geometry {
        let g = geometry(lastLBA: try lastLBA(forSizeMB: sizeMB))
        if let os = osData, os.count > osReservedSectors * sectorSize {
            throw FormatError.osTooLarge
        }
        var head = metadata(for: g, osInstalled: osData != nil)
        if let os = osData { head.append(os) }

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: head)
        try handle.truncate(atOffset: UInt64(g.imageBytes))
        try handle.synchronize()
        return g
    }

    // MARK: - Byte helpers

    private static func putU16(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        b[o] = UInt8(truncatingIfNeeded: v)
        b[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
    }

    private static func putU32(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) }
    }

    private static func getU16(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | Int(b[o + 1]) << 8
    }

    private static func getU32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
    }
}
