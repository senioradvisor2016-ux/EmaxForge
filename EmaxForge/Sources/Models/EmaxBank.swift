import Foundation

/// An EMAX II sound bank, decoded from its real memory layout.
///
/// A bank (an .EB2 file, or a bank's clusters on an EMAX II hard disk) is a dump of the
/// EMAX II's parameter RAM (28 672 bytes, mapped at address 0x8000 in the EMAX) followed by
/// its sample RAM (16-bit words). Everything below was verified 2026-12-17:
///   - against EMXP 3.11.5's own read-out (sample WAV export identical for every sample tried,
///     bank/preset/sample detail screens),
///   - against the EMAX II OS 2.14 (emax2_os.bin): the bit layout of preset and voice
///     parameters comes from the OS's own SysEx parameter tables at 0x22773 and 0x227AF,
///   - by building banks from WAV files that are byte-identical to EMXP's (see EmaxBankBuilder).
///
/// Parameter RAM (file offset = EMAX address − 0x8000):
///   0x000  UInt16 × 101  preset pointers: [0] = preset 0 start (low bit set in .EB2 files,
///                        clear on disk), [1...99] = start of presets 1–99, [100] = end of presets
///   0x0CA  10 bytes      start-up preset/sequence settings (kept as-is)
///   0x0D4  UInt32 × 51   sequence pointers into sample RAM (all equal = no sequences)
///   0x1A0  UInt32        address of the lowest sample header
///   0x1A4  UInt32        address of sample 1's header (always 0xEFE0)
///   0x1A8  UInt32        sample RAM in use, in words
///   0x1AC  presets       each: 36 parameter bytes (name = first 12), 88-byte key map,
///                        zone table (4 bytes × zone count, count = byte 35), voices (32 bytes each)
///   ...    free
///   ↓      sample headers, 32 bytes each, growing down from 0x7000 (sample 1 at 0x6FE0):
///          UInt32 × 8: number, start, end, sustain loop start/end, release loop start/end, flags
///          (addresses are sample-RAM word addresses; the audio is [start+2, end−40),
///          flags: bit 0 sustain loop on, bit 1 release loop on, bits 8–11 rate code)
///   0x7000 sample RAM (16-bit little-endian words)
struct EmaxBank {

    // MARK: Model

    struct Sample: Identifiable {
        let id: Int             // 1-based sample number, as EMXP and the EMAX show it
        var rateCode: Int
        var flags: UInt32       // full flags word (upper bits are leftovers; kept as-is)
        var audio: [Int16]      // the playable audio, without the EMAX's guard words
        var sustainLoop: Loop   // relative to audio start, end exclusive
        var releaseLoop: Loop
        var sustainLoopOn: Bool { flags & 1 != 0 }
        var releaseLoopOn: Bool { flags & 2 != 0 }
        var sampleRate: Int { EmaxBank.rate(forCode: rateCode) }
        var duration: Double { Double(audio.count) / Double(max(sampleRate, 1)) }
        /// The header's number field as stored (some factory banks have leftovers in the
        /// upper bytes); nil = write the sample number.
        var storedNumber: Int? = nil
        /// Where the sample sits in the original sample RAM (start word) and how many words it
        /// took; a bank whose samples keep their size is written back in its original layout.
        var placement: (start: Int, words: Int)? = nil
        /// Raw words between the header start and the audio (normally 2 zero words).
        var lead: [Int16] = [0, 0]
        /// Raw words after the audio (normally 40 zero words).
        var tail: [Int16] = Array(repeating: 0, count: 40)
    }

    /// Loop points relative to the audio start, end exclusive. EMXP can store an end before
    /// the start for very short unlooped samples, so this is not a Range.
    struct Loop: Equatable { var start: Int; var end: Int }

    struct Zone {
        var flags: UInt8        // 0x10 for a stereo/layered pair as EMXP writes it
        var extra: UInt8
        var primary: Int?       // voice index within the preset
        var secondary: Int?
    }

    struct Voice {
        var bytes: [UInt8]      // 32 bytes, decoded with EmaxBank.voiceParameter
        var sampleIndex: Int {  // 0-based index into EmaxBank.samples
            get { Int(bytes[13]) }
            set { bytes[13] = UInt8(newValue & 0xFF) }
        }
        var originalKey: Int {  // 0 = A-1 (MIDI note 21)
            get { Int(bytes[12] & 0x7F) }
            set { bytes[12] = UInt8(newValue & 0x7F) }
        }
        func parameter(_ n: Int) -> Int? { EmaxBank.voiceParameter(bytes, n) }
        mutating func setParameter(_ n: Int, _ v: Int) { EmaxBank.setVoiceParameter(&bytes, n, v) }
        var name: String { EmaxBank.voiceName(bytes) }
    }

    struct Preset: Identifiable {
        let id: Int             // 0–99
        var params: [UInt8]     // 36 bytes; empty presets have params = []
        var keyMap: [UInt8]     // 88 bytes: key → zone index
        var zones: [Zone]
        var voices: [Voice]
        /// Bytes after the last voice that belong to no voice (rare; kept as-is).
        var extra: [UInt8] = []
        var isEmpty: Bool { params.isEmpty || params[0] == 0 }
        var name: String {
            guard !isEmpty else { return "" }
            let chars = params[0..<12].map { $0 & 0x7F }.prefix { $0 != 0 }
            return String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        func parameter(_ n: Int) -> Int? { isEmpty ? nil : EmaxBank.presetParameter(params, n) }
        /// Lowest and highest key (0 = A-1) that plays a voice.
        var keyRange: ClosedRange<Int>? {
            let used = keyMap.indices.filter { k in
                let z = Int(keyMap[k]); return z < zones.count && (zones[z].primary != nil || zones[z].secondary != nil)
            }
            guard let lo = used.first, let hi = used.last else { return nil }
            return lo...hi
        }
    }

    var presets: [Preset]
    var samples: [Sample]
    /// The original parameter RAM, kept so that unknown bytes survive a rewrite.
    private(set) var paramRAM: [UInt8]
    /// Bytes after the last sample (sequence data and leftovers), kept as-is.
    private(set) var trailer: [UInt8]
    /// First word of the bank: 0x81AD in .EB2 files, 0x81AC on disk.
    var firstWordLowBit: Bool
    /// The 44 words at the start of sample RAM, before sample 1 (zero in EMXP's banks).
    private(set) var head: [Int16] = Array(repeating: 0, count: 44)
    /// The original sample RAM (words 0..<used), for writing an unchanged layout back.
    private var originalSampleRAM: [Int16] = []

    var name: String { presets.first?.name ?? "" }
    var usedPresets: [Preset] { presets.filter { !$0.isEmpty } }
    var sampleWords: Int { head.count + samples.reduce(0) { $0 + $1.lead.count + $1.audio.count + $1.tail.count } }
    var sequenceCount: Int {
        let ptrs = (0..<51).map { Self.u32(paramRAM, 0xD4 + 4 * $0) }
        return max(0, Set(ptrs).count - 1)
    }

    enum ParseError: Error, LocalizedError {
        case tooSmall, badPointers, badSamples
        var errorDescription: String? {
            switch self {
            case .tooSmall: return "Banken är för liten för att vara en EMAX II-bank."
            case .badPointers: return "Bankens preset-tabell är trasig."
            case .badSamples: return "Bankens sampeltabell är trasig."
            }
        }
    }

    // MARK: Constants

    static let paramRAMSize = 0x7000
    static let ramBase = 0x8000
    static let sampleHeaderTop = 0xF000
    /// EMAX II sample rates by rate code (verified against EMXP's WAV export).
    static let rates = [10000, 15625, 20000, 22050, 27778, 31250, 41667, 44100, 39063]
    static func rate(forCode c: Int) -> Int { rates.indices.contains(c) ? rates[c] : 0 }

    /// Key number (0 = A-1, MIDI 21) as text, the way the EMAX and EMXP show it.
    static func keyName(_ key: Int) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let midi = key + 21
        let octave = midi / 12 - 2
        return names[midi % 12] + (octave < 0 ? "-1" : String(octave))
    }

    // MARK: Parameter bit tables (from the EMAX II OS 2.14)

    /// Voice parameter descriptors, OS offset 0x22773 (60 bytes).
    private static let voiceDesc: [UInt8] = [
        0x94, 0x95, 0x96, 0x97, 0xb4, 0xbd, 0xdc, 0xd3, 0xd3, 0xd7, 0xf0, 0xf0, 0xf0, 0xf0, 0xf0, 0xf0,
        0xf0, 0xe4, 0xc5, 0xa6, 0x87, 0x84, 0x65, 0x46, 0x27, 0x3c, 0x00, 0x00, 0x1c, 0x70, 0x90, 0xbc,
        0xdc, 0xfc, 0xdc, 0x00, 0x00, 0x00, 0x00, 0xb4, 0xb5, 0xb6, 0xb7, 0xd4, 0xd5, 0xc6, 0xa7, 0xb0,
        0xb0, 0xb0, 0xb0, 0xb8, 0xb6, 0xa7, 0xb8, 0xba, 0xd8, 0xda, 0xf8, 0xfa]
    /// Preset parameter descriptors, OS offset 0x227AF (70 bytes).
    private static let presetDesc: [UInt8] = [
        0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00,
        0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x9c, 0x00, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90,
        0x90, 0xa4, 0x85, 0x66, 0x47, 0x44, 0x25, 0x07, 0x18, 0x38, 0x58, 0x78, 0x98, 0xb8, 0xc8, 0xbe,
        0xdd, 0xf0, 0xec, 0xc7, 0xcc, 0xab, 0xa5, 0x86, 0x90, 0x90, 0x9c, 0xbc, 0xdc, 0xec, 0x00, 0x00,
        0xd0, 0xc8, 0x00, 0xb0, 0xb0, 0x00]

    /// (bit offset, length) for parameter n, decoded exactly like the OS does.
    private static func field(_ desc: [UInt8], _ n: Int) -> (bit: Int, len: Int)? {
        guard desc.indices.contains(n) else { return nil }
        let d = Int(desc[n])
        let len = (d >> 2) & 7
        guard len > 0 else { return nil }
        return (((n + (d >> 5) - 4) << 2) + (d & 3), len)
    }

    private static func getBits(_ b: [UInt8], _ bit: Int, _ len: Int) -> Int {
        var v = 0
        for i in 0..<3 where bit / 8 + i < b.count { v |= Int(b[bit / 8 + i]) << (8 * i) }
        return (v >> (bit % 8)) & ((1 << len) - 1)
    }

    private static func setBits(_ b: inout [UInt8], _ bit: Int, _ len: Int, _ value: Int) {
        let mask = ((1 << len) - 1) << (bit % 8)
        var v = 0
        for i in 0..<3 where bit / 8 + i < b.count { v |= Int(b[bit / 8 + i]) << (8 * i) }
        v = (v & ~mask) | ((value << (bit % 8)) & mask)
        for i in 0..<3 where bit / 8 + i < b.count { b[bit / 8 + i] = UInt8((v >> (8 * i)) & 0xFF) }
    }

    /// Voice parameter n as the EMAX reports it over SysEx (docs/EMAX2_MIDI_SYSEX.md).
    static func voiceParameter(_ v: [UInt8], _ n: Int) -> Int? {
        if n == 9 {   // tuning: signed 5 bits, shown with +16
            var t = getBits(v, 47, 5); if t & 16 != 0 { t -= 32 }; return t + 16
        }
        if n == 33 { return Int(Int8(bitPattern: v[18])) + 50 }   // filter envelope amount
        guard let f = field(voiceDesc, n) else { return nil }
        return getBits(v, f.bit, f.len)
    }

    static func setVoiceParameter(_ v: inout [UInt8], _ n: Int, _ value: Int) {
        if n == 9 { setBits(&v, 47, 5, (value - 16) & 31); return }
        if n == 33 { v[18] = UInt8(bitPattern: Int8(clamping: value - 50)); return }
        guard let f = field(voiceDesc, n) else { return }
        setBits(&v, f.bit, f.len, value)
    }

    static func presetParameter(_ p: [UInt8], _ n: Int) -> Int? {
        guard let f = field(presetDesc, n) else { return nil }
        return getBits(p, f.bit, f.len)
    }

    static func setPresetParameter(_ p: inout [UInt8], _ n: Int, _ value: Int) {
        guard let f = field(presetDesc, n) else { return }
        setBits(&p, f.bit, f.len, value)
    }

    /// Voice name: parameters 54–59, 6-bit characters (value + 32), stored last-first.
    static func voiceName(_ v: [UInt8]) -> String {
        let chars = (54...59).reversed().compactMap { voiceParameter(v, $0) }.map { UInt8($0 + 32) }
        return String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func setVoiceName(_ v: inout [UInt8], _ name: String) {
        let s = Array((name.uppercased() + "      ").utf8.prefix(6))
        for k in 0..<6 {
            let c = Int(s[5 - k])
            setVoiceParameter(&v, 54 + k, max(0, min(63, c - 32)))
        }
    }

    // MARK: Parsing

    static func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    static func u32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
    }

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.paramRAMSize else { throw ParseError.tooSmall }
        let ram = Array(bytes[0..<Self.paramRAMSize])
        paramRAM = ram
        firstWordLowBit = ram[0] & 1 != 0

        // Presets
        var starts = [Self.u16(ram, 0) & ~1]
        for i in 1...100 { starts.append(Self.u16(ram, 2 * i)) }
        let offs = starts.map { $0 - Self.ramBase }
        guard offs.allSatisfy({ $0 >= 0x1AC && $0 <= Self.paramRAMSize }),
              zip(offs, offs.dropFirst()).allSatisfy({ $0 <= $1 }) else { throw ParseError.badPointers }
        var presets: [Preset] = []
        for p in 0..<100 {
            let a = offs[p], e = offs[p + 1]
            if e - a < 36 + 88 || ram[a] == 0 {
                presets.append(Preset(id: p, params: [], keyMap: [], zones: [], voices: [], extra: Array(ram[a..<e])))
                continue
            }
            let params = Array(ram[a..<a + 36])
            let keyMap = Array(ram[a + 36..<a + 124])
            let nz = Int(params[35])
            var zones: [Zone] = []
            var o = a + 124
            for _ in 0..<nz where o + 4 <= e {
                zones.append(Zone(flags: ram[o], extra: ram[o + 1],
                                  primary: ram[o + 2] == 0xFF ? nil : Int(ram[o + 2]),
                                  secondary: ram[o + 3] == 0xFF ? nil : Int(ram[o + 3])))
                o += 4
            }
            var voices: [Voice] = []
            while o + 32 <= e { voices.append(Voice(bytes: Array(ram[o..<o + 32]))); o += 32 }
            presets.append(Preset(id: p, params: params, keyMap: keyMap, zones: zones, voices: voices,
                                  extra: Array(ram[o..<e])))
        }
        self.presets = presets

        // Samples
        let lowest = Self.u32(ram, 0x1A0)
        let usedWords = Self.u32(ram, 0x1A8)
        guard lowest >= Self.ramBase + 0x1AC, lowest <= Self.sampleHeaderTop,
              (Self.sampleHeaderTop - lowest) % 32 == 0 else { throw ParseError.badSamples }
        let wordsAvailable = (bytes.count - Self.paramRAMSize) / 2
        func word(_ i: Int) -> Int16 {
            let o = Self.paramRAMSize + 2 * i
            return Int16(bitPattern: UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8)
        }
        guard wordsAvailable >= 44 else { throw ParseError.badSamples }
        head = (0..<44).map(word)
        var samples: [Sample] = []
        let count = (Self.sampleHeaderTop - lowest) / 32
        for n in 1...max(count, 1) where count > 0 {
            let h = Self.paramRAMSize - 32 * n
            let start = Self.u32(ram, h + 4), end = Self.u32(ram, h + 8)
            guard start + 2 <= end - 40, end <= wordsAvailable else { throw ParseError.badSamples }
            let flags = UInt32(truncatingIfNeeded: Self.u32(ram, h + 28))
            let a0 = start + 2
            samples.append(Sample(
                id: n, rateCode: Int((flags >> 8) & 0xF), flags: flags,
                audio: (a0..<end - 40).map(word),
                sustainLoop: Loop(start: Self.u32(ram, h + 12) - a0, end: Self.u32(ram, h + 16) - a0),
                releaseLoop: Loop(start: Self.u32(ram, h + 20) - a0, end: Self.u32(ram, h + 24) - a0),
                storedNumber: Self.u32(ram, h) == n ? nil : Self.u32(ram, h),
                placement: (start, end - start),
                lead: (start..<a0).map(word), tail: (end - 40..<end).map(word)))
        }
        self.samples = samples
        guard usedWords <= wordsAvailable else { throw ParseError.badSamples }
        originalSampleRAM = (0..<usedWords).map(word)
        let used = Self.paramRAMSize + 2 * usedWords
        trailer = used < bytes.count ? Array(bytes[used...]) : []
    }

    init(url: URL) throws { try self.init(data: Data(contentsOf: url)) }

    /// A bank built from scratch (used by EmaxBankBuilder).
    init(presets: [Preset], samples: [Sample], paramRAM: [UInt8], firstWordLowBit: Bool = true) {
        self.presets = presets
        self.samples = samples
        self.paramRAM = paramRAM
        self.trailer = []
        self.firstWordLowBit = firstWordLowBit
    }

    // MARK: Serializing

    enum WriteError: Error, LocalizedError {
        case parameterMemoryFull(Int)
        var errorDescription: String? {
            switch self {
            case .parameterMemoryFull(let n):
                return "Banken får inte plats i EMAX II:s parameterminne (28 672 byte); \(n) byte för mycket."
            }
        }
    }

    /// The bank as bytes. `forDisk` sets the first byte the way the EMAX writes banks on
    /// its hard disks (0xAC); .EB2 files have 0xAD.
    func serialized(forDisk: Bool = false) throws -> Data {
        var ram = paramRAM
        // Presets
        var body: [UInt8] = []
        var starts: [Int] = []
        for p in presets {
            starts.append(0x1AC + body.count)
            if p.isEmpty { body += p.extra.isEmpty ? [0] : p.extra; continue }
            var params = p.params
            params[35] = UInt8(p.zones.count)
            body += params + p.keyMap
            for z in p.zones {
                body += [z.flags, z.extra, UInt8(z.primary ?? 0xFF), UInt8(z.secondary ?? 0xFF)]
            }
            for v in p.voices { body += v.bytes }
            body += p.extra
        }
        let presetEnd = 0x1AC + body.count
        let headerLow = Self.paramRAMSize - 32 * samples.count
        if presetEnd > headerLow { throw WriteError.parameterMemoryFull(presetEnd - headerLow) }
        let oldEnd = Self.u16(paramRAM, 200) - Self.ramBase
        // Clear what the old preset area used beyond the new one, keep other leftovers.
        if oldEnd > presetEnd { for i in presetEnd..<min(oldEnd, headerLow) { ram[i] = 0 } }
        ram.replaceSubrange(0x1AC..<presetEnd, with: body)
        Self.put16(&ram, 0, (Self.ramBase + starts[0]) | (forDisk ? 0 : 1))
        for i in 1..<100 { Self.put16(&ram, 2 * i, Self.ramBase + starts[i]) }
        Self.put16(&ram, 200, Self.ramBase + presetEnd)

        // Sample headers and sample RAM: keep the original layout when every sample still
        // fits its old place, otherwise pack the samples in order after the 44 head words.
        let keepLayout = !originalSampleRAM.isEmpty && samples.allSatisfy { s in
            guard let p = s.placement else { return false }
            return s.lead.count + s.audio.count + s.tail.count == p.words && p.start + p.words <= originalSampleRAM.count
        }
        var words: [Int16] = keepLayout ? originalSampleRAM : head
        for (i, s) in samples.enumerated() {
            let start: Int
            if keepLayout, let p = s.placement {
                start = p.start
                words.replaceSubrange(start..<start + p.words, with: s.lead + s.audio + s.tail)
            } else {
                start = words.count
                words += s.lead + s.audio + s.tail
            }
            let end = start + s.lead.count + s.audio.count + s.tail.count
            let a0 = start + s.lead.count
            let h = Self.paramRAMSize - 32 * (i + 1)
            Self.put32(&ram, h, s.storedNumber ?? (i + 1))
            Self.put32(&ram, h + 4, start)
            Self.put32(&ram, h + 8, end)
            Self.put32(&ram, h + 12, a0 + s.sustainLoop.start)
            Self.put32(&ram, h + 16, a0 + s.sustainLoop.end)
            Self.put32(&ram, h + 20, a0 + s.releaseLoop.start)
            Self.put32(&ram, h + 24, a0 + s.releaseLoop.end)
            let flags = (s.flags & ~0xF00) | UInt32(s.rateCode << 8)
            Self.put32(&ram, h + 28, Int(flags))
        }
        Self.put32(&ram, 0x1A0, Self.ramBase + headerLow)
        Self.put32(&ram, 0x1A4, Self.ramBase + Self.paramRAMSize - 32)
        Self.put32(&ram, 0x1A8, words.count)

        var out = Data(ram)
        out.reserveCapacity(ram.count + 2 * words.count + trailer.count)
        words.withUnsafeBufferPointer { buf in
            for w in buf { let u = UInt16(bitPattern: w); out.append(UInt8(u & 0xFF)); out.append(UInt8(u >> 8)) }
        }
        out.append(contentsOf: trailer)
        return out
    }

    static func put16(_ b: inout [UInt8], _ o: Int, _ v: Int) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8((v >> 8) & 0xFF) }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        for i in 0..<4 { b[o + i] = UInt8((v >> (8 * i)) & 0xFF) }
    }

    // MARK: WAV export (byte-identical to EMXP's "Extract all Samples to WAV Files")

    /// A 16-bit mono WAV of the sample. A looped sample gets a `smpl` chunk with the sustain
    /// loop (end inclusive, unity note 60), exactly as EMXP writes it.
    static func wavData(for s: Sample) -> Data {
        let rate = s.sampleRate
        var d = Data()
        func a32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func a16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        let dataBytes = s.audio.count * 2
        let smplBytes = s.sustainLoopOn ? 8 + 60 : 0
        d.append(contentsOf: Array("RIFF".utf8)); a32(4 + 24 + smplBytes + 8 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); a32(16); a16(1); a16(1); a32(rate); a32(rate * 2); a16(2); a16(16)
        if s.sustainLoopOn {
            d.append(contentsOf: Array("smpl".utf8)); a32(60)
            a32(0); a32(0); a32(Int(1_000_000_000 / Double(rate))); a32(60); a32(0); a32(0); a32(0); a32(1); a32(0)
            a32(0); a32(0); a32(s.sustainLoop.start); a32(s.sustainLoop.end - 1); a32(0); a32(0)
        }
        d.append(contentsOf: Array("data".utf8)); a32(dataBytes)
        s.audio.withUnsafeBufferPointer { buf in
            for w in buf { let u = UInt16(bitPattern: w); d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8)) }
        }
        return d
    }
}
