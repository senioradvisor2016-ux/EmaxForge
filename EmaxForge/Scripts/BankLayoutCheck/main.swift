import Foundation
// Checks bank import/export/copy/format against a hard disk written by an EMAX II.
// Usage: Scripts/BankLayoutCheck/run.sh <EMAX II disk with banks, e.g. HD00.hda> <OS .EMX file>
// The reference disk is copied into a temporary work folder and never modified.
let args = CommandLine.arguments
let w = URL(fileURLWithPath: args[3])
func u16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | Int(d[o+1]) << 8 }
var fails = 0
func check(_ c: Bool, _ m: String) { print(c ? "PASS" : "FAIL", m); if !c { fails += 1 } }

let hd00 = w.appendingPathComponent("ref.hda")
try FileManager.default.copyItem(at: URL(fileURLWithPath: args[1]), to: hd00)
let hdData = try Data(contentsOf: hd00)
// 1. Parse real disk
let fs = try EmaxIIParser.parseHDImage(at: hd00)
let banks = fs.banks.filter { $0.bankIndex != 0x7800 }
check(fs.clusterSize == 512*512, "HD00 cluster size \(fs.clusterSize)")
check(banks.count == 100, "HD00 has 100 banks (got \(banks.count))")
let cow = banks.first { $0.name == "Cow" }!
check(cow.sizeBytes == 258310, "Cow size \(cow.sizeBytes)")
// 2. Export Cow with BankExporter and BankManager, extract all
let cowEB2 = w.appendingPathComponent("Cow.EB2")
_ = try BankExporter.exportBank(bankName: "Cow", from: hd00, to: cowEB2)
let cowData = try Data(contentsOf: cowEB2)
let dataStart = 98*512, cs = 512*512
let realCow = hdData[(dataStart + (0x40-1)*cs)..<(dataStart + (0x40-1)*cs + 258310)]
check(cowData == EmaxIIDiskLayout.bankForFile(realCow) && cowData.first == 0xAD, "BankExporter Cow bytes match disk (EB2 starts 0xAD) (\(cowData.count))")
let cow2 = w.appendingPathComponent("Cow2.EB2")
try BankManager.exportBank(entry: cow, from: hd00, to: cow2, clusterSize: fs.clusterSize, clusterAreaStartSector: fs.clusterAreaStartSector)
check(try Data(contentsOf: cow2) == EmaxIIDiskLayout.bankForFile(realCow), "BankManager export Cow matches")
let all = try BankExtractor.extractAllBanks(from: hd00)
check(all.count == 100 && all.first { $0.name == "CONDEM GUIDE" }!.data.count == banks.first { $0.name == "CONDEM GUIDE" }!.sizeBytes, "BankExtractor all banks, exact sizes")
let raw = EmaxIIParser.readBankData(from: hd00, entry: cow, clusterSize: fs.clusterSize, clusterAreaStartSector: fs.clusterAreaStartSector)!
check(raw.prefix(258310) == realCow, "readBankData Cow")

// 3. New 239 MB image (same geometry as HD00) with OS, import Cow + CONDEM GUIDE, compare to HD00 bytes
let osURL = URL(fileURLWithPath: args[2])
for mb in [96, 239, 962] {
    let img = w.appendingPathComponent("new\(mb).img")
    let g = try EmaxIIFormatter.createImage(at: img, sizeMB: mb, osData: try EmaxIIFormatter.loadOSData(from: osURL))
    let condem = w.appendingPathComponent("CONDEM GUIDE.EB2")
    if !FileManager.default.fileExists(atPath: condem.path) { _ = try BankExporter.exportBank(bankName: "CONDEM GUIDE", from: hd00, to: condem) }
    let r1 = try BankImporter.importBank(eb2URL: cowEB2, into: img)
    let r2 = try BankImporter.importBank(eb2URL: condem, into: img)
    let d = try Data(contentsOf: img)
    let bnt = g.bntStart * 512
    for (slot, src) in [(1, cowEB2), (2, condem)] {
        let e = d.subdata(in: (bnt + slot*32)..<(bnt + slot*32 + 32))
        let start = u16(e, 18), cnt = u16(e, 20), ls = u16(e, 22), lb = u16(e, 24)
        let len = (cnt-1)*g.clusterBytes + (ls-1)*512 + lb
        let srcData = try Data(contentsOf: src)
        let off = g.dataStart*512 + (start-1)*g.clusterBytes
        check(len == srcData.count && d[off..<(off+len)] == EmaxIIDiskLayout.bankForDisk(srcData) && d[off] == 0xAC && e[26] == 0x81 && u16(e,16) == (slot-1)*256,
              "\(mb)MB slot \(slot): start \(start) count \(cnt) last \(ls)/\(lb), data at right offset")
        // FAT chain length
        let fat = 1024; var c = start, n = 1
        while u16(d, fat + 2*c) != 0x7FFF { c = u16(d, fat + 2*c); n += 1 }
        check(n == cnt, "\(mb)MB slot \(slot) FAT chain \(n) == \(cnt)")
    }
    check(r1.clustersUsed >= 1 && r2.clustersUsed >= 1, "\(mb)MB import results")
    // OS intact
    let osIn = try EmaxIIFormatter.loadOSData(from: osURL); check((try EmaxIIFormatter.osData(fromImage: d)).prefix(osIn.count) == osIn, "\(mb)MB OS intact after import")
    check(DiskVerifier.verify(imageURL: img).passed, "\(mb)MB DiskVerifier passes: \(DiskVerifier.verify(imageURL: img).checks.filter{!$0.passed}.map{$0.name})")
    check(BootDiskValidator.validate(imageURL: img).checks.allSatisfy { $0.passed }, "\(mb)MB BootDiskValidator: \(BootDiskValidator.validate(imageURL: img).checks.filter{!$0.passed}.map{$0.name})")
    // round trip through parser
    let fs2 = try EmaxIIParser.parseHDImage(at: img)
    check(fs2.banks.map { $0.name } == ["EMAX2 Software", "Cow", "CONDEM GUIDE"], "\(mb)MB parsed names \(fs2.banks.map{$0.name})")
}
// 239: same cluster numbers as an EMAX would choose? compare entry layout with HD00 style
// 4. copyBank keeps name
let img = w.appendingPathComponent("new239.img")
try BankManager.copyBank(entry: banks.first { $0.name == "Syrupano" }!, sourceImageURL: hd00, destinationImageURL: img, clusterSize: fs.clusterSize, clusterAreaStartSector: fs.clusterAreaStartSector)
let fs3 = try EmaxIIParser.parseHDImage(at: img)
check(fs3.banks.last!.name == "Syrupano", "copyBank keeps name: \(fs3.banks.last!.name)")
check(fs3.banks.last!.sizeBytes == banks.first { $0.name == "Syrupano" }!.sizeBytes, "copyBank keeps exact size")
// 5. formatImage keeps OS, result equals fresh image
try DiskFormatter.formatImage(at: img, options: .init(keepOS: true, quickFormat: false))
let fresh = w.appendingPathComponent("fresh239.img")
try EmaxIIFormatter.createImage(at: fresh, sizeMB: 239, osData: try EmaxIIFormatter.loadOSData(from: osURL))
check(try Data(contentsOf: img) == Data(contentsOf: fresh), "formatImage(full, keepOS) == fresh EMXP image")
// format a copy of HD00 (quick)
let hdcopy = w.appendingPathComponent("HD00copy.hda"); try FileManager.default.copyItem(at: hd00, to: hdcopy)
try DiskFormatter.formatImage(at: hdcopy)
let fs4 = try EmaxIIParser.parseHDImage(at: hdcopy)
check(fs4.banks.map{$0.name} == ["EMAX2 Software"], "formatImage on HD00 copy leaves only OS")
print(fails == 0 ? "ALL PASS" : "\(fails) FAILED"); exit(fails == 0 ? 0 : 1)
