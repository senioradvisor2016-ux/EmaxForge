import Foundation

/// Builds EMAX II banks from WAV files, without EMXP.
///
/// `build(wavs:)` with default options reproduces EMXP 3.11.5's "Basic WAV-to-Sampler
/// Conversion" (batch mode, EMAX-II bank file) byte for byte. Verified 2026-12-17 against banks
/// EMXP made from test WAVs: mono and stereo, looped and unlooped, every EMAX II sample rate.
/// EMXP's rules, as observed:
///   - files in alphabetical order, one key each, from C1 (key 15) upwards, in one preset
///     named "PRESET 0"; zone 0 covers the keys below, the last zone the keys above
///   - samples are stored longest first (ties keep alphabetical order)
///   - a stereo file becomes two voices on the same key: left (pan 15, name "L-VOIC"),
///     right (pan 1, "R-VOIC"), zone flags 0x10
///   - each sample gets 2 zero words before and 40 after its audio; a WAV loop (smpl chunk,
///     end inclusive) becomes the sustain and release loop, and the audio is zero-padded so
///     that at least 4 words follow the loop end
///   - without a loop, the (inactive) loop points sit m words in from both ends, where
///     m = 8 × round(rate / 8000) (banker's rounding), capped at round(length / 4) at the start
///
/// Beyond EMXP: 8/24/32-bit and float WAVs are accepted, sample rates the EMAX lacks are
/// resampled (windowed sinc) to the nearest EMAX rate below, and `keyRanges` can spread a
/// sample over several keys with its own original key.
enum EmaxBankBuilder {

    struct Options {
        var bankName = "PRESET 0"
        /// Key (0 = A-1) for the first file; EMXP uses C1 = 15.
        var firstKey = 15
        /// Optional explicit placement per file (same order as the sorted input):
        /// low key, high key, original key. When set, firstKey is ignored.
        var keyRanges: [(low: Int, high: Int, original: Int)]? = nil
        /// Highest EMAX rate to keep; higher input rates are resampled down to it.
        var maxRate = 44100
    }

    enum BuildError: Error, LocalizedError {
        case noFiles
        case tooManyFiles(Int)
        case badWAV(String, String)
        case sampleMemoryFull(Int)
        var errorDescription: String? {
            switch self {
            case .noFiles: return "Inga WAV-filer valda."
            case .tooManyFiles(let n): return "För många filer (\(n)): en bank har plats för 73 tangenter från C1."
            case .badWAV(let f, let why): return "\(f): \(why)"
            case .sampleMemoryFull(let mb): return "Sampeln tar \(mb) MB; mer än EMAX II:s minne rymmer."
            }
        }
    }

    // Templates EMXP writes (preset bytes 12–34 and a default voice).
    private static let presetTail: [UInt8] = hex("4100002400ab210200000000e02e050000005700020600")
    private static let voiceTemplate: [UInt8] = hex("00800f9a00000000000009000f0000077800000000800f00800000009463fada")

    private static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []; var it = s.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    /// Delphi-style Round (banker's rounding), which EMXP uses.
    static func bankersRound(_ x: Double) -> Int { Int(x.rounded(.toNearestOrEven)) }

    static func build(wavURLs: [URL], options: Options = Options()) throws -> EmaxBank {
        let wavs = try wavURLs.map { url -> WAVFile in
            do { return try WAVFile(url: url) } catch { throw BuildError.badWAV(url.lastPathComponent, error.localizedDescription) }
        }
        return try build(wavs: wavs, options: options)
    }

    static func build(wavs input: [WAVFile], options: Options = Options()) throws -> EmaxBank {
        guard !input.isEmpty else { throw BuildError.noFiles }
        let wavs = input.sorted { $0.name.uppercased() < $1.name.uppercased() }
        if options.keyRanges == nil, options.firstKey + wavs.count > 88 { throw BuildError.tooManyFiles(wavs.count) }

        struct Item { var file: Int; var len: Int; var key: Int; var orig: Int; var prefix: String; var audio: [Int16]; var rate: Int; var loop: ClosedRange<Int>?; var stereo: Int?; var samp = 0 }
        var items: [Item] = []
        var placements: [(low: Int, high: Int)] = []
        for (k, w) in wavs.enumerated() {
            let (low, high, orig) = options.keyRanges.map { $0[k] } ?? (options.firstKey + k, options.firstKey + k, options.firstKey + k)
            placements.append((low, high))
            let (rate, chans, loop) = targetRate(w, maxRate: options.maxRate)
            for (c, ch) in chans.enumerated() {
                let prefix = chans.count == 2 ? (c == 0 ? "L-" : "R-") : ""
                items.append(Item(file: k, len: w.frameCount, key: low, orig: orig, prefix: prefix, audio: ch, rate: rate,
                                  loop: loop, stereo: chans.count == 2 ? c : nil))
            }
        }

        // Sample memory: longest original first, stable.
        let order = items.indices.sorted { a, b in items[a].len != items[b].len ? items[a].len > items[b].len : a < b }
        var samples: [EmaxBank.Sample] = []
        for (sn, i) in order.enumerated() {
            items[i].samp = sn
            var audio = items[i].audio
            let code = EmaxBank.rates.firstIndex(of: items[i].rate) ?? 7
            var flags: UInt32 = 0x20 | UInt32(code << 8)
            let sus: EmaxBank.Loop
            if let l = items[i].loop, l.upperBound < audio.count + 4 {
                let end = l.upperBound + 1
                if audio.count < end + 4 { audio += Array(repeating: 0, count: end + 4 - audio.count) }
                sus = EmaxBank.Loop(start: l.lowerBound, end: end)
                flags |= 1
            } else {
                let m = 8 * bankersRound(Double(items[i].rate) / 8000)
                let m0 = min(m, bankersRound(Double(audio.count) / 4))
                sus = EmaxBank.Loop(start: m0, end: audio.count - m)
            }
            samples.append(EmaxBank.Sample(id: sn + 1, rateCode: code, flags: flags, audio: audio,
                                           sustainLoop: sus, releaseLoop: sus))
        }

        // Preset 0
        var params = Array(options.bankName.utf8.map { $0 & 0x7F }.prefix(12))
        params += Array(repeating: 0x20, count: 12 - params.count)
        params += presetTail + [0]
        var keyMap = [UInt8](repeating: 0, count: 88)
        var zones: [EmaxBank.Zone] = [EmaxBank.Zone(flags: 0, extra: 0, primary: nil, secondary: nil)]
        var voices: [EmaxBank.Voice] = []
        for (k, place) in placements.enumerated() {
            let its = items.filter { $0.file == k }
            let z = zones.count
            for key in place.low...place.high where key < 88 { keyMap[key] = UInt8(z) }
            let vi = voices.count
            zones.append(its.count == 1
                ? EmaxBank.Zone(flags: 0, extra: 0, primary: vi, secondary: nil)
                : EmaxBank.Zone(flags: 0x10, extra: 0, primary: vi, secondary: vi + 1))
            for it in its {
                var v = EmaxBank.Voice(bytes: voiceTemplate)
                v.originalKey = it.orig
                v.sampleIndex = it.samp
                if let s = it.stereo {
                    v.setParameter(48, s == 0 ? 15 : 1)
                    EmaxBank.setVoiceName(&v.bytes, it.prefix + "VOICE")
                }
                voices.append(v)
            }
        }
        // EMXP: keys above the last file map to a final empty zone.
        let lastKey = placements.map { $0.high }.max() ?? 0
        if lastKey + 1 < 88 { for key in (lastKey + 1)..<88 { keyMap[key] = UInt8(zones.count) } }
        zones.append(EmaxBank.Zone(flags: 0, extra: 0, primary: nil, secondary: nil))

        var presets = [EmaxBank.Preset(id: 0, params: params, keyMap: keyMap, zones: zones, voices: voices)]
        for p in 1..<100 { presets.append(EmaxBank.Preset(id: p, params: [], keyMap: [], zones: [], voices: [])) }

        var ram = [UInt8](repeating: 0, count: EmaxBank.paramRAMSize)
        for i in 0..<51 { EmaxBank.put32(&ram, 0xD4 + 4 * i, 0x80000) }
        let bank = EmaxBank(presets: presets, samples: samples, paramRAM: ram)
        let mb = bank.sampleWords * 2 / 1_048_576
        if bank.sampleWords * 2 > 8 * 1_048_576 { throw BuildError.sampleMemoryFull(mb) }
        return bank
    }

    /// Picks the EMAX rate for a WAV and returns its channels (resampled if needed) and loop.
    private static func targetRate(_ w: WAVFile, maxRate: Int) -> (Int, [[Int16]], ClosedRange<Int>?) {
        let allowed = EmaxBank.rates.filter { $0 <= maxRate }.sorted()
        if allowed.contains(w.sampleRate) { return (w.sampleRate, w.channels, w.loop) }
        let target = allowed.last(where: { $0 <= w.sampleRate }) ?? allowed.first ?? 44100
        let ratio = Double(target) / Double(w.sampleRate)
        let chans = w.channels.map { Resampler.resample($0, ratio: ratio) }
        let loop = w.loop.map { l -> ClosedRange<Int> in
            let a = Int((Double(l.lowerBound) * ratio).rounded()), b = Int((Double(l.upperBound + 1) * ratio).rounded()) - 1
            return a...max(a, b)
        }
        return (target, chans, loop)
    }
}

/// A WAV file read into 16-bit channels (PCM 8/16/24/32-bit or 32-bit float).
struct WAVFile {
    var name: String
    var sampleRate: Int
    var channels: [[Int16]]
    /// First loop from the smpl chunk (end inclusive, as stored in WAV files).
    var loop: ClosedRange<Int>?
    /// MIDI unity note from the smpl chunk, if any.
    var unityNote: Int?
    var frameCount: Int { channels.first?.count ?? 0 }

    enum WAVError: Error, LocalizedError {
        case notWAV, noFormat, noData, unsupported(Int, Int)
        var errorDescription: String? {
            switch self {
            case .notWAV: return "Inte en WAV-fil."
            case .noFormat: return "WAV-filen saknar format-del."
            case .noData: return "WAV-filen saknar ljud."
            case .unsupported(let t, let b): return "WAV-formatet stöds inte (typ \(t), \(b) bitar)."
            }
        }
    }

    init(name: String, sampleRate: Int, channels: [[Int16]], loop: ClosedRange<Int>? = nil, unityNote: Int? = nil) {
        self.name = name; self.sampleRate = sampleRate; self.channels = channels; self.loop = loop; self.unityNote = unityNote
    }

    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url), name: url.lastPathComponent)
    }

    init(data: Data, name: String) throws {
        let b = [UInt8](data)
        guard b.count >= 12, String(decoding: b[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: b[8..<12], as: UTF8.self) == "WAVE" else { throw WAVError.notWAV }
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var fmt: (tag: Int, ch: Int, rate: Int, bits: Int)?
        var dataRange: Range<Int>?
        var loop: ClosedRange<Int>?
        var unity: Int?
        var i = 12
        while i + 8 <= b.count {
            let id = String(decoding: b[i..<i + 4], as: UTF8.self)
            let n = u32(i + 4)
            let body = i + 8
            let end = min(body + n, b.count)
            switch id {
            case "fmt ":
                var tag = u16(body)
                if tag == 0xFFFE, n >= 26 { tag = u16(body + 24) }   // WAVE_FORMAT_EXTENSIBLE
                fmt = (tag, u16(body + 2), u32(body + 4), u16(body + 14))
            case "data": dataRange = body..<end
            case "smpl":
                if n >= 36 {
                    unity = u32(body + 12)
                    if u32(body + 28) > 0, n >= 60 { loop = u32(body + 44)...u32(body + 48) }
                }
            default: break
            }
            i = body + n + (n & 1)
        }
        guard let f = fmt else { throw WAVError.noFormat }
        guard let dr = dataRange, f.ch > 0 else { throw WAVError.noData }
        let bps = f.bits / 8
        guard [1, 3].contains(f.tag), [1, 2, 3, 4].contains(bps), !(f.tag == 3 && bps != 4) else {
            throw WAVError.unsupported(f.tag, f.bits)
        }
        let frames = dr.count / (bps * f.ch)
        var chans = [[Int16]](repeating: [], count: min(f.ch, 2))
        for c in chans.indices { chans[c].reserveCapacity(frames) }
        for fr in 0..<frames {
            for c in chans.indices {
                let o = dr.lowerBound + (fr * f.ch + c) * bps
                let v: Int16
                switch (f.tag, bps) {
                case (1, 1): v = Int16((Int(b[o]) - 128) << 8)
                case (1, 2): v = Int16(bitPattern: UInt16(b[o]) | UInt16(b[o + 1]) << 8)
                case (1, 3): v = Int16(bitPattern: UInt16(b[o + 1]) | UInt16(b[o + 2]) << 8)
                case (1, 4): v = Int16(bitPattern: UInt16(b[o + 2]) | UInt16(b[o + 3]) << 8)
                default:
                    let bits = UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
                    v = Int16(clamping: Int((Float(bitPattern: bits) * 32767).rounded()))
                }
                chans[c].append(v)
            }
        }
        self.init(name: name, sampleRate: f.rate, channels: chans, loop: loop, unityNote: unity)
    }
}

/// Windowed-sinc resampler (Kaiser window, 32 zero crossings).
enum Resampler {
    static func resample(_ x: [Int16], ratio: Double) -> [Int16] {
        guard ratio != 1, !x.isEmpty else { return x }
        let n = Int((Double(x.count) * ratio).rounded(.down))
        let cutoff = min(1, ratio) * 0.97
        let half = 32
        let beta = 8.6
        func bessel0(_ v: Double) -> Double {
            var sum = 1.0, term = 1.0, k = 1.0
            repeat { term *= (v / (2 * k)) * (v / (2 * k)); sum += term; k += 1 } while term > 1e-10 * sum
            return sum
        }
        let i0b = bessel0(beta)
        let width = Double(half) / cutoff
        var out = [Int16](repeating: 0, count: n)
        for j in 0..<n {
            let t = Double(j) / ratio
            let lo = Int((t - width).rounded(.up)), hi = Int((t + width).rounded(.down))
            var acc = 0.0
            for k in max(lo, 0)...min(hi, x.count - 1) where lo <= hi {
                let d = t - Double(k)
                let r = d / width
                guard abs(r) <= 1 else { continue }
                let win = bessel0(beta * (1 - r * r).squareRoot()) / i0b
                let arg = Double.pi * d * cutoff
                let sinc = arg == 0 ? 1 : sin(arg) / arg
                let w = cutoff * sinc * win
                acc += w * Double(x[k])
            }
            out[j] = Int16(clamping: Int(acc.rounded()))
        }
        return out
    }
}
