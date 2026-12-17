import SwiftUI

/// What is inside an EMAX II bank: presets, their key areas and voices, and the samples,
/// decoded with EmaxBank (the same information EMXP's "Show Presets/Samples/Bank Details" gives).
struct BankContentsView: View {
    let bank: EmaxBank
    @State private var expanded: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bankens innehåll").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                row("Banknamn", bank.name)
                row("Presets", "\(bank.usedPresets.count)")
                row("Sampel", "\(bank.samples.count)")
                row("Röster", "\(bank.usedPresets.reduce(0) { $0 + $1.voices.count })")
                row("Sekvenser", "\(bank.sequenceCount)")
                row("Sampelminne", ByteCountFormatter.string(fromByteCount: Int64(bank.sampleWords * 2), countStyle: .memory))
            }
            .font(.callout)

            ForEach(bank.usedPresets) { p in
                DisclosureGroup(isExpanded: Binding(
                    get: { expanded.contains(p.id) },
                    set: { if $0 { expanded.insert(p.id) } else { expanded.remove(p.id) } })) {
                    presetDetail(p)
                } label: {
                    HStack {
                        Text(String(format: "P%02d", p.id)).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                        Text(p.name).font(.callout.weight(.medium))
                        Spacer()
                        Text("\(p.voices.count) röster").font(.caption).foregroundStyle(.secondary)
                        if let r = p.keyRange {
                            Text("\(EmaxBank.keyName(r.lowerBound))–\(EmaxBank.keyName(r.upperBound))")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    /// Key areas of a preset: each run of keys that map to the same zone.
    private func keyAreas(_ p: EmaxBank.Preset) -> [(lo: Int, hi: Int, zone: EmaxBank.Zone)] {
        var out: [(Int, Int, EmaxBank.Zone)] = []
        var k = 0
        while k < p.keyMap.count {
            let z = Int(p.keyMap[k]); var e = k
            while e + 1 < p.keyMap.count, p.keyMap[e + 1] == p.keyMap[k] { e += 1 }
            if z < p.zones.count, p.zones[z].primary != nil || p.zones[z].secondary != nil { out.append((k, e, p.zones[z])) }
            k = e + 1
        }
        return out
    }

    @ViewBuilder
    private func presetDetail(_ p: EmaxBank.Preset) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let wheel = ["av", "tonhöjd", "filter", "volym", "vibrato", "filtervibrato", "tremolo", "attack", "panorering", "crossfade"]
            Text("Pitch wheel ±\(p.parameter(61) ?? 0) halvtoner · velocitykurva \(p.parameter(64) ?? 0) · vänster hjul: \(wheel[safe: p.parameter(24) ?? 0] ?? "?") · höger hjul: \(wheel[safe: p.parameter(25) ?? 0] ?? "?") · arpeggiator \((p.parameter(51) ?? 0) == 1 ? "på" : "av")")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(keyAreas(p).enumerated()), id: \.offset) { _, area in
                ForEach([area.zone.primary, area.zone.secondary].compactMap { $0 }, id: \.self) { vi in
                    if vi < p.voices.count { voiceRow(p.voices[vi], lo: area.lo, hi: area.hi, secondary: vi == area.zone.secondary) }
                }
            }
        }
        .padding(.leading, 8)
    }

    private func voiceRow(_ v: EmaxBank.Voice, lo: Int, hi: Int, secondary: Bool) -> some View {
        let s = bank.samples.indices.contains(v.sampleIndex) ? bank.samples[v.sampleIndex] : nil
        return HStack(spacing: 10) {
            Text(lo == hi ? EmaxBank.keyName(lo) : "\(EmaxBank.keyName(lo))–\(EmaxBank.keyName(hi))")
                .frame(width: 80, alignment: .leading)
            Text(secondary ? "sek" : "prim").foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
            Text("grundton \(EmaxBank.keyName(v.originalKey))").frame(width: 110, alignment: .leading)
            Text(s.map { String(format: "S%03d %d Hz%@", $0.id, $0.sampleRate, $0.sustainLoopOn ? " loop" : "") } ?? "–")
                .frame(width: 150, alignment: .leading)
            Text("filter \(v.parameter(31) ?? 0) Q \(v.parameter(32) ?? 0)")
            Text("A\(v.parameter(0) ?? 0) D\(v.parameter(2) ?? 0) S\(v.parameter(3) ?? 0) R\(v.parameter(4) ?? 0)")
            if !v.name.isEmpty && v.name != "VOICE" { Text(v.name).foregroundStyle(.secondary) }
        }
        .font(.caption.monospaced())
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
