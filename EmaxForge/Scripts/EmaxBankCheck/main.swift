import Foundation

// EmaxBankCheck: verifies EmaxBank / EmaxBankBuilder against EMXP's own output.
//   roundtrip <dir>            parse + re-serialize every .EB2 under dir; must be identical
//   wavs <banks dir> <wav dir> compare our WAV export with EMXP's (<bank>_S<n>.WAV)
//   build <ref.EB2> <wav...>   build a bank like EMXP's basic WAV conversion; must be identical
let args = CommandLine.arguments
var failures = 0
func fail(_ s: String) { print("FAIL", s); failures += 1 }

switch args.count > 1 ? args[1] : "" {
case "roundtrip":
    let en = FileManager.default.enumerator(atPath: args[2])!
    var n = 0
    while let f = en.nextObject() as? String {
        guard f.uppercased().hasSuffix(".EB2") else { continue }
        let url = URL(fileURLWithPath: args[2]).appendingPathComponent(f)
        let d = try Data(contentsOf: url)
        do {
            let b = try EmaxBank(data: d)
            let out = try b.serialized()
            if out != d {
                let diffs = zip(out, d).enumerated().filter { $0.element.0 != $0.element.1 }.map { String($0.offset, radix: 16) }
                fail("roundtrip \(f): \(out.count) vs \(d.count) bytes, \(diffs.count) diffs \(diffs.prefix(6))")
            }
        } catch { fail("parse \(f): \(error)") }
        n += 1
    }
    print("roundtrip: \(n) banks")
case "wavs":
    let fm = FileManager.default
    var n = 0
    for f in try fm.contentsOfDirectory(atPath: args[2]).sorted() where f.uppercased().hasSuffix(".EB2") {
        let b = try EmaxBank(url: URL(fileURLWithPath: args[2]).appendingPathComponent(f))
        let base = (f as NSString).deletingPathExtension
        let width = b.samples.count >= 10 ? 2 : 1
        for s in b.samples {
            let w = URL(fileURLWithPath: args[3]).appendingPathComponent(base + "_S" + String(format: "%0\(width)d", s.id) + ".WAV")
            guard let ref = try? Data(contentsOf: w) else { fail("missing \(w.lastPathComponent)"); continue }
            if EmaxBank.wavData(for: s) != ref { fail("wav \(w.lastPathComponent)") }
            n += 1
        }
    }
    print("wavs: \(n) samples compared")
case "build":
    let ref = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    let bank = try EmaxBankBuilder.build(wavURLs: args[3...].map { URL(fileURLWithPath: $0) })
    let out = try bank.serialized()
    if out != ref {
        let diffs = zip(out, ref).enumerated().filter { $0.element.0 != $0.element.1 }.map { $0.offset }
        fail("build \(args[2]): \(out.count) vs \(ref.count) bytes, first diffs \(diffs.prefix(8).map { String($0, radix: 16) })")
    } else { print("build \((args[2] as NSString).lastPathComponent): identical to EMXP") }
case "stats":
    for path in args[2...] {
        guard let b = try? EmaxBank(data: Data(contentsOf: URL(fileURLWithPath: path))) else { print(path, "unreadable"); continue }
        let rates = Dictionary(grouping: b.samples, by: { $0.sampleRate }).mapValues { $0.count }.sorted { $0.key > $1.key }
        let size = (try? Data(contentsOf: URL(fileURLWithPath: path)).count) ?? 0
        print((path as NSString).lastPathComponent, "file", size, "words", b.sampleWords, "presets", b.usedPresets.map { $0.name }.joined(separator: "|"),
              "samples", b.samples.count, "rates", rates.map { "\($0.key):\($0.value)" }.joined(separator: ","))
    }
case "fit":
    let src = try EmaxBank(data: Data(contentsOf: URL(fileURLWithPath: args[2])))
    let mb = args.count > 3 ? Int(args[3]) ?? 2 : 2
    let result = EmaxBankFitter.fit(src, megabytes: mb, minRate: args.count > 5 ? Int(args[5]) ?? 15625 : 15625)
    if !result.skipped.isEmpty { print("skipped", result.skipped.joined(separator: "|")) }
    for (i, b) in result.banks.enumerated() {
        let data = try b.serialized()
        let back = try EmaxBank(data: data)
        let rates = Dictionary(grouping: back.samples, by: { $0.sampleRate }).mapValues { $0.count }.sorted { $0.key > $1.key }
        print("bank \(i + 1): words \(back.sampleWords) cap \(EmaxBankFitter.capacityWords(megabytes: mb)) presets \(back.usedPresets.count) samples \(back.samples.count) rates \(rates.map { "\($0.key):\($0.value)" }.joined(separator: ","))")
        if back.sampleWords > EmaxBankFitter.capacityWords(megabytes: mb) { fail("too big") }
        if args.count > 4, args[4] != "-" { try data.write(to: URL(fileURLWithPath: args[4] + "_\(i + 1).EB2")) }
    }
case "report":
    let b = try EmaxBank(data: Data(contentsOf: URL(fileURLWithPath: args[2])))
    print(EmaxBankReport.text(b, name: (args[2] as NSString).lastPathComponent))
    print(EmaxBankReport.csv(b))
case "dump":
    let b = try EmaxBank(data: Data(contentsOf: URL(fileURLWithPath: args[2])))
    print("samples", b.samples.count, b.samples.map { "\($0.id):\($0.audio.count)@\($0.sampleRate)" }.joined(separator: " "))
    for p in b.usedPresets {
        print("P\(p.id) '\(p.name)' zones \(p.zones.count) voices \(p.voices.count) params \(p.params.map { String(format: "%02x", $0) }.joined())")
        print("  keymap", p.keyMap.map(String.init).joined(separator: ","))
        print("  zones", p.zones.map { "\($0.flags)/\($0.primary.map(String.init) ?? "-")/\($0.secondary.map(String.init) ?? "-")" }.joined(separator: " "))
        print("  voices", p.voices.map { "k\($0.originalKey)s\($0.sampleIndex)" }.joined(separator: " "))
        if !p.extra.isEmpty { print("  extra", p.extra.count) }
    }
case "selftest":
    // Fixtures: WAVs made for the test and the banks EMXP 3.11.5 built from them (basic
    // WAV-to-Sampler conversion, batch, EMAX-II bank file), 2026-12-17.
    let dir = URL(fileURLWithPath: args.count > 2 ? args[2] : "Tests/Fixtures/emxp")
    let w = { (names: [String]) in names.map { dir.appendingPathComponent("wav/" + $0 + ".wav") } }
    let sets: [(String, [URL])] = [
        ("A_RAMP", w(["A_RAMP"])),
        ("ABC", w(["A_RAMP", "B_NOISE", "C_SINE"])),
        ("DGI", w(["D", "E", "G", "I"])),
        ("S3", w(["R0_10000", "R1_15625", "R2_20000", "R3_22050", "R4_27778", "R5_31250", "R6_41667",
                  "R7_44100", "R8_39063", "S1", "S2", "S3", "S4", "U"]))]
    for (ref, wavs) in sets {
        let refData = try Data(contentsOf: dir.appendingPathComponent("banks/\(ref).EB2"))
        let out = try EmaxBankBuilder.build(wavURLs: wavs).serialized()
        if out != refData { fail("build \(ref) differs from EMXP") } else { print("build \(ref): identical to EMXP") }
        // Read the bank back: every sample's audio must equal its source WAV channel.
        let bank = try EmaxBank(data: refData)
        let sources = try wavs.map { try WAVFile(url: $0) }.flatMap { $0.channels }
        for s in bank.samples {
            let a = Array(s.audio.prefix { _ in true })
            if !sources.contains(where: { src in a.starts(with: src) && a.dropFirst(src.count).allSatisfy { $0 == 0 } }) {
                fail("sample \(s.id) of \(ref) does not match any source WAV")
            }
            let wav = try WAVFile(data: EmaxBank.wavData(for: s), name: "x")
            if wav.channels[0] != s.audio || wav.sampleRate != s.sampleRate { fail("wav export \(ref) \(s.id)") }
        }
    }
    // Rates the EMAX lacks are resampled; 48 kHz → 44.1 kHz keeps the length ratio.
    let h = try EmaxBankBuilder.build(wavURLs: w(["H"]))
    if h.samples[0].sampleRate != 44100 || h.samples[0].audio.count != 1378 { fail("resample H") } else { print("resample 48k: ok") }
default:
    print("usage: selftest [fixtures] | roundtrip <dir> | wavs <banks> <wavs> | build <ref.EB2> <wav...>")
}
exit(failures == 0 ? 0 : 1)
