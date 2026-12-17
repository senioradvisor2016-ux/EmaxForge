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

    /// One key area of a preset: keys low...high play `sound` (an index into the sounds list)
    /// with its pitch at `original`. `voiceParams` sets further voice parameters (number → value).
    struct Area {
        var low: Int
        var high: Int
        var sound: Int
        var original: Int
        var voiceParams: [Int: Int] = [:]
    }

    struct PresetPlan {
        var name: String
        var areas: [Area]
    }

    /// EMXP's basic WAV conversion: files in alphabetical order, one key each from C1,
    /// 61 keys (C1–C6) per preset, further presets "PRESET 1", "PRESET 2", ...
    static func build(wavs input: [WAVFile], options: Options = Options()) throws -> EmaxBank {
        guard !input.isEmpty else { throw BuildError.noFiles }
        let wavs = input.sorted { $0.name.uppercased() < $1.name.uppercased() }
        var plans: [PresetPlan] = []
        if let ranges = options.keyRanges {
            plans = [PresetPlan(name: options.bankName, areas: ranges.enumerated().map {
                Area(low: $0.element.low, high: $0.element.high, sound: $0.offset, original: $0.element.original) })]
        } else {
            let perPreset = min(61, 88 - options.firstKey)
            guard perPreset > 0, wavs.count <= perPreset * 100 else { throw BuildError.tooManyFiles(wavs.count) }
            for start in stride(from: 0, to: wavs.count, by: perPreset) {
                let p = plans.count
                let name = p == 0 ? options.bankName : "PRESET \(p)"
                plans.append(PresetPlan(name: name, areas: (start..<min(start + perPreset, wavs.count)).map {
                    let key = options.firstKey + $0 - start
                    return Area(low: key, high: key, sound: $0, original: key)
                }))
            }
        }
        return try build(sounds: wavs, presets: plans, maxRate: options.maxRate)
    }

    /// Builds a bank from sounds and preset layouts; sounds may be shared by several areas and presets.
    static func build(sounds wavs: [WAVFile], presets plans: [PresetPlan], maxRate: Int = 44100) throws -> EmaxBank {
        guard !wavs.isEmpty, !plans.isEmpty else { throw BuildError.noFiles }
        guard plans.count <= 100 else { throw BuildError.tooManyFiles(plans.count) }
        struct Item { var file: Int; var len: Int; var prefix: String; var audio: [Int16]; var rate: Int; var loop: ClosedRange<Int>?; var stereo: Int?; var samp = 0 }
        var items: [Item] = []
        for (k, w) in wavs.enumerated() {
            let (rate, chans, loop) = targetRate(w, maxRate: maxRate)
            for (c, ch) in chans.enumerated() {
                let prefix = chans.count == 2 ? (c == 0 ? "L-" : "R-") : ""
                items.append(Item(file: k, len: w.frameCount, prefix: prefix, audio: ch, rate: rate,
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

        var presets: [EmaxBank.Preset] = []
        for (pi, plan) in plans.enumerated() {
            var params = Array(plan.name.utf8.map { $0 & 0x7F }.prefix(12))
            params += Array(repeating: 0x20, count: 12 - params.count)
            params += presetTail + [0]
            var keyMap = [UInt8](repeating: 0, count: 88)
            var zones: [EmaxBank.Zone] = [EmaxBank.Zone(flags: 0, extra: 0, primary: nil, secondary: nil)]
            var voices: [EmaxBank.Voice] = []
            for area in plan.areas {
                let its = items.filter { $0.file == area.sound }
                guard !its.isEmpty, area.low <= area.high else { continue }
                let z = zones.count
                guard z < 255 else { break }
                for key in max(0, area.low)...min(87, area.high) { keyMap[key] = UInt8(z) }
                let vi = voices.count
                zones.append(its.count == 1
                    ? EmaxBank.Zone(flags: 0, extra: 0, primary: vi, secondary: nil)
                    : EmaxBank.Zone(flags: 0x10, extra: 0, primary: vi, secondary: vi + 1))
                for it in its {
                    var v = EmaxBank.Voice(bytes: voiceTemplate)
                    v.originalKey = max(0, min(87, area.original))
                    v.sampleIndex = it.samp
                    if let s = it.stereo {
                        v.setParameter(48, s == 0 ? 15 : 1)
                        EmaxBank.setVoiceName(&v.bytes, it.prefix + "VOICE")
                    }
                    for (n, value) in area.voiceParams.sorted(by: { $0.key < $1.key }) { v.setParameter(n, value) }
                    voices.append(v)
                }
            }
            // EMXP: keys above the last area map to a final empty zone.
            let lastKey = plan.areas.map { $0.high }.max() ?? 0
            if lastKey + 1 < 88 { for key in (lastKey + 1)..<88 { keyMap[key] = UInt8(zones.count) } }
            zones.append(EmaxBank.Zone(flags: 0, extra: 0, primary: nil, secondary: nil))
            presets.append(EmaxBank.Preset(id: pi, params: params, keyMap: keyMap, zones: zones, voices: voices))
        }
        for p in presets.count..<100 { presets.append(EmaxBank.Preset(id: p, params: [], keyMap: [], zones: [], voices: [])) }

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

/// Makes a bank fit a smaller EMAX II (for example 2 MB), like EMXP's EMAX-II → EMAX-II conversion:
/// samples are moved to lower EMAX rates step by step (largest samples first, never below the
/// minimum rate), and if the bank still does not fit, its presets are split over several banks.
/// Pitch is kept, because each sample carries its own rate. Loops are scaled with the audio.
enum EmaxBankFitter {
    /// Sample-RAM words available on an EMAX II with `megabytes` of memory. The 2 MB figure
    /// matches the largest banks EMXP produced for "EMAX-II 2MB Sampler" (1 048 472 words).
    static func capacityWords(megabytes: Int) -> Int { megabytes * 524_288 - 104 }

    /// EMAX rates from high to low; 39063 (the EMAX I "compressed" rate) is left out on purpose.
    static let steps = [44100, 41667, 31250, 27778, 22050, 20000, 15625, 10000]

    struct FitResult {
        var banks: [EmaxBank]
        /// Presets that do not fit even alone at the lowest allowed rate (EMXP leaves these out too).
        var skipped: [String]
    }

    /// One bank if possible, otherwise several; presets are kept whole.
    static func fit(_ bank: EmaxBank, megabytes: Int = 2, maxRate: Int = 44100, minRate: Int = 15625) -> FitResult {
        let cap = capacityWords(megabytes: megabytes)
        func fits(_ b: EmaxBank) -> Bool { chooseRates(b, capacity: cap, maxRate: maxRate, minRate: minRate) != nil }
        if fits(bank), let one = lowerRates(bank, capacity: cap, maxRate: maxRate, minRate: minRate) {
            return FitResult(banks: [longestFirst(one, originalLengths: bank)], skipped: [])
        }
        // Split, first fit: each preset (in order) goes into the first bank it still fits in, so
        // presets that share samples end up together (as EMXP does).
        var groups: [[EmaxBank.Preset]] = []
        var skipped: [String] = []
        for p in bank.usedPresets {
            if let g = groups.indices.first(where: { fits(subBank(bank, presets: groups[$0] + [p])) }) {
                groups[g].append(p)
            } else if fits(subBank(bank, presets: [p])) {
                groups.append([p])
            } else {
                skipped.append(p.name)
            }
        }
        // A bank left with only text presets (no voices) is of no use on its own.
        if !skipped.isEmpty { groups.removeAll { g in g.allSatisfy { $0.voices.isEmpty } } }
        let banks = groups.compactMap { g -> EmaxBank? in
            let sub = subBank(bank, presets: g)
            return lowerRates(sub, capacity: cap, maxRate: maxRate, minRate: minRate).map { longestFirst($0, originalLengths: sub) }
        }
        return FitResult(banks: banks, skipped: skipped)
    }

    /// EMXP stores converted samples longest original first (stable); voices follow their samples.
    static func longestFirst(_ bank: EmaxBank, originalLengths src: EmaxBank) -> EmaxBank {
        let order = bank.samples.indices.sorted { a, b in
            let la = src.samples[a].audio.count, lb = src.samples[b].audio.count
            return la != lb ? la > lb : a < b
        }
        var newIndex = [Int](repeating: 0, count: order.count)
        for (n, old) in order.enumerated() { newIndex[old] = n }
        var out = bank
        out.samples = order.enumerated().map { n, old in
            let s = bank.samples[old]
            return EmaxBank.Sample(id: n + 1, rateCode: s.rateCode, flags: s.flags, audio: s.audio,
                                   sustainLoop: s.sustainLoop, releaseLoop: s.releaseLoop)
        }
        for p in out.presets.indices {
            for v in out.presets[p].voices.indices where newIndex.indices.contains(out.presets[p].voices[v].sampleIndex) {
                out.presets[p].voices[v].sampleIndex = newIndex[out.presets[p].voices[v].sampleIndex]
            }
        }
        return out
    }

    /// Bank holding only `presets` (renumbered from 0) and the samples they use.
    static func subBank(_ bank: EmaxBank, presets: [EmaxBank.Preset]) -> EmaxBank {
        let usedSamples = Set(presets.flatMap { $0.voices.map { $0.sampleIndex } }).sorted()
        let remap = Dictionary(uniqueKeysWithValues: usedSamples.enumerated().map { ($0.element, $0.offset) })
        var samples: [EmaxBank.Sample] = []
        for (n, old) in usedSamples.enumerated() where bank.samples.indices.contains(old) {
            let s = bank.samples[old]
            samples.append(EmaxBank.Sample(id: n + 1, rateCode: s.rateCode, flags: s.flags, audio: s.audio,
                                           sustainLoop: s.sustainLoop, releaseLoop: s.releaseLoop))
        }
        var out: [EmaxBank.Preset] = []
        for (i, p) in presets.enumerated() {
            var q = EmaxBank.Preset(id: i, params: p.params, keyMap: p.keyMap, zones: p.zones,
                                    voices: p.voices.map { v in var v = v; v.sampleIndex = remap[v.sampleIndex] ?? 0; return v })
            q.extra = []
            out.append(q)
        }
        for i in out.count..<100 { out.append(EmaxBank.Preset(id: i, params: [], keyMap: [], zones: [], voices: [])) }
        // Sequences live between the presets; a split bank starts without them (pointer 0x80000 = none).
        var ram = bank.paramRAM
        for i in 0..<51 { EmaxBank.put32(&ram, 0xD4 + 4 * i, 0x80000) }
        return EmaxBank(presets: out, samples: samples, paramRAM: ram)
    }

    /// Lowers sample rates until the bank fits, or returns nil if it cannot. Matches what EMXP's
    /// 2 MB conversions show: first the highest single rate at which every sample fits, then the
    /// smallest samples (stereo pairs together) go one rate up while there is room.
    static func lowerRates(_ bank: EmaxBank, capacity: Int, maxRate: Int, minRate: Int) -> EmaxBank? {
        chooseRates(bank, capacity: capacity, maxRate: maxRate, minRate: minRate).map { applying($0, to: bank) }
    }

    static func chooseRates(_ bank: EmaxBank, capacity: Int, maxRate: Int, minRate: Int) -> [Int]? {
        let n = bank.samples.count
        var rates = bank.samples.map { min($0.sampleRate, maxRate) }
        func words(_ i: Int, _ r: Int) -> Int {
            let s = bank.samples[i]
            return 42 + Int((Double(s.audio.count) * Double(r) / Double(max(s.sampleRate, 1))).rounded(.down))
        }
        let head = bank.sampleWords - bank.samples.reduce(0) { $0 + $1.lead.count + $1.audio.count + $1.tail.count }
        func total() -> Int { head + (0..<n).reduce(0) { $0 + words($1, rates[$1]) } }
        if total() <= capacity { return rates }
        // Phase 1: one ceiling rate for all.
        let ladder = steps.filter { $0 <= maxRate && $0 >= minRate }
        guard let ceiling = ladder.first(where: { u in
            head + (0..<n).reduce(0) { $0 + words($1, min(bank.samples[$1].sampleRate, maxRate, u)) } <= capacity
        }) else { return nil }
        rates = (0..<n).map { min(bank.samples[$0].sampleRate, maxRate, ceiling) }
        // Phase 2: smallest units one rate up (EMXP skips 20000 here).
        if let up = upSteps.last(where: { $0 > ceiling && $0 <= maxRate }) {
            for unit in units(bank).sorted(by: { a, b in
                let la = a.reduce(0) { $0 + bank.samples[$1].audio.count }, lb = b.reduce(0) { $0 + bank.samples[$1].audio.count }
                return la != lb ? la < lb : a[0] < b[0]
            }) {
                let old = unit.map { rates[$0] }
                for i in unit { rates[i] = min(bank.samples[i].sampleRate, up) }
                if total() > capacity { for (k, i) in unit.enumerated() { rates[i] = old[k] } }
            }
        }
        guard total() <= capacity else { return nil }
        return rates
    }

    static let upSteps = [44100, 41667, 31250, 27778, 22050, 15625, 10000]

    /// Samples that must keep the same rate: stereo pairs (primary and secondary voice of a
    /// stereo zone playing samples of equal length), otherwise single samples.
    static func units(_ bank: EmaxBank) -> [[Int]] {
        var partner = [Int: Int]()
        for p in bank.presets {
            for z in p.zones where z.flags & 0x10 != 0 {
                guard let a = z.primary, let b = z.secondary, p.voices.indices.contains(a), p.voices.indices.contains(b) else { continue }
                let sa = p.voices[a].sampleIndex, sb = p.voices[b].sampleIndex
                guard sa != sb, bank.samples.indices.contains(sa), bank.samples.indices.contains(sb),
                      bank.samples[sa].audio.count == bank.samples[sb].audio.count,
                      partner[sa] == nil, partner[sb] == nil else { continue }
                partner[sa] = sb; partner[sb] = sa
            }
        }
        var seen = Set<Int>(), out: [[Int]] = []
        for i in bank.samples.indices where !seen.contains(i) {
            let u = partner[i].map { [i, $0] } ?? [i]
            u.forEach { seen.insert($0) }
            out.append(u)
        }
        return out
    }

    static func applying(_ rates: [Int], to bank: EmaxBank) -> EmaxBank {
        var out = bank
        for i in out.samples.indices where rates[i] != bank.samples[i].sampleRate {
            let s = bank.samples[i]
            let ratio = Double(rates[i]) / Double(s.sampleRate)
            var audio = Resampler.resample(s.audio, ratio: ratio)
            func scale(_ x: Int) -> Int { min(audio.count, Int((Double(x) * ratio).rounded())) }
            let sus = EmaxBank.Loop(start: scale(s.sustainLoop.start), end: scale(s.sustainLoop.end))
            let rel = EmaxBank.Loop(start: scale(s.releaseLoop.start), end: scale(s.releaseLoop.end))
            if audio.count < max(sus.end, rel.end) + 4 { audio += Array(repeating: 0, count: max(sus.end, rel.end) + 4 - audio.count) }
            let code = EmaxBank.rates.firstIndex(of: rates[i]) ?? s.rateCode
            out.samples[i] = EmaxBank.Sample(id: s.id, rateCode: code, flags: (s.flags & ~0xF00) | UInt32(code << 8),
                                             audio: audio, sustainLoop: sus, releaseLoop: rel)
        }
        return out
    }
}
