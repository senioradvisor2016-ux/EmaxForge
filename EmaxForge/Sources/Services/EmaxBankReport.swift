import Foundation

/// Text and CSV reports of an EMAX II bank (what EMXP's "bank details" reports list):
/// presets with their key areas and voices, and every sample with rate, length and loops.
enum EmaxBankReport {
    struct Row {
        var preset: EmaxBank.Preset
        var low: Int
        var high: Int
        var layer: String
        var voice: EmaxBank.Voice
    }

    static func rows(_ bank: EmaxBank) -> [Row] {
        var out: [Row] = []
        for p in bank.usedPresets {
            var k = 0
            while k < p.keyMap.count {
                let z = Int(p.keyMap[k]); var e = k
                while e + 1 < p.keyMap.count, p.keyMap[e + 1] == p.keyMap[k] { e += 1 }
                if z < p.zones.count {
                    let zone = p.zones[z]
                    for (layer, vi) in [("primär", zone.primary), ("sekundär", zone.secondary)] {
                        if let vi, p.voices.indices.contains(vi) { out.append(Row(preset: p, low: k, high: e, layer: layer, voice: p.voices[vi])) }
                    }
                }
                k = e + 1
            }
        }
        return out
    }

    static func loopText(_ s: EmaxBank.Sample) -> String {
        var parts: [String] = []
        if s.sustainLoopOn { parts.append("sustain \(s.sustainLoop.start)–\(s.sustainLoop.end)") }
        if s.releaseLoopOn { parts.append("release \(s.releaseLoop.start)–\(s.releaseLoop.end)") }
        return parts.isEmpty ? "ingen loop" : parts.joined(separator: ", ")
    }

    static func text(_ bank: EmaxBank, name: String) -> String {
        var t = "EMAX II-bank: \(name)\n"
        t += "Presets: \(bank.usedPresets.count)   Sampel: \(bank.samples.count)   Sekvenser: \(bank.sequenceCount)\n"
        t += "Sampelminne: \(bank.sampleWords * 2) byte (\(String(format: "%.2f", Double(bank.sampleWords * 2) / 1_048_576)) MB)\n\n"
        let all = rows(bank)
        for p in bank.usedPresets {
            t += String(format: "P%02d %@\n", p.id, p.name)
            for r in all where r.preset.id == p.id {
                let keys = r.low == r.high ? EmaxBank.keyName(r.low) : "\(EmaxBank.keyName(r.low))–\(EmaxBank.keyName(r.high))"
                let s = bank.samples.indices.contains(r.voice.sampleIndex) ? bank.samples[r.voice.sampleIndex] : nil
                t += "   \(keys.padding(toLength: 10, withPad: " ", startingAt: 0)) \(r.layer.padding(toLength: 9, withPad: " ", startingAt: 0)) "
                t += "grundton \(EmaxBank.keyName(r.voice.originalKey).padding(toLength: 4, withPad: " ", startingAt: 0)) "
                t += s.map { String(format: "sampel %03d", $0.id) } ?? "inget sampel"
                if !r.voice.name.isEmpty && r.voice.name != "VOICE" { t += "  \(r.voice.name)" }
                t += "\n"
            }
        }
        t += "\nSampel\n"
        for s in bank.samples {
            t += String(format: "%03d  %5d Hz  %8d punkter  %6.2f s  ", s.id, s.sampleRate, s.audio.count, s.duration) + loopText(s) + "\n"
        }
        return t
    }

    static func csv(_ bank: EmaxBank) -> String {
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var c = "preset_nr;preset;tangent_fran;tangent_till;lager;grundton;sampel;frekvens_hz;punkter;sekunder;loop;filter;resonans;attack;decay;sustain;release\n"
        for r in rows(bank) {
            let s = bank.samples.indices.contains(r.voice.sampleIndex) ? bank.samples[r.voice.sampleIndex] : nil
            let v = r.voice
            let fields: [String] = [
                String(r.preset.id), q(r.preset.name), EmaxBank.keyName(r.low), EmaxBank.keyName(r.high), r.layer,
                EmaxBank.keyName(v.originalKey), s.map { String($0.id) } ?? "", s.map { String($0.sampleRate) } ?? "",
                s.map { String($0.audio.count) } ?? "", s.map { String(format: "%.3f", $0.duration) } ?? "",
                q(s.map(loopText) ?? ""),
                String(v.parameter(31) ?? 0), String(v.parameter(32) ?? 0),
                String(v.parameter(0) ?? 0), String(v.parameter(2) ?? 0), String(v.parameter(3) ?? 0), String(v.parameter(4) ?? 0),
            ]
            c += fields.joined(separator: ";") + "\n"
        }
        return c
    }
}
