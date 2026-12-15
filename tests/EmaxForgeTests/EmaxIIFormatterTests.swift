import XCTest
import CryptoKit
@testable import EmaxForge

/// Byte-exact tests for EmaxIIFormatter against reference images made by EMXP v3.11.05
/// ("Create new (blank) EMAX-II Hard Disk Image"). Same vectors as the Python harness test
/// agent-harness/cli_anything/emaxforge/tests/test_emax2_format.py.
/// Each vector: (MB, EMXP preset?, EMXP image size, first 16 hex of SHA-256 of sectors 0..<dataStart).
final class EmaxIIFormatterTests: XCTestCase {

    static let vectors: [(Int, Bool, Int, String)] = [
        (1, false, 995328, "d54144db51783db6"),
        (2, false, 2043904, "3d57f4697924371a"),
        (3, false, 3092480, "6d95f21b90f5a950"),
        (4, false, 4141056, "9a77b711dab86d2f"),
        (5, false, 5189632, "0436232c49b3b7b7"),
        (10, false, 10436608, "c94dc3c8eb435660"),
        (32, false, 33515520, "ac7e3b7f88d8d096"),
        (50, false, 52400128, "2fa4a74500d9c5ea"),
        (64, false, 67088384, "36df61a3f55697b5"),
        (96, false, 100659200, "4cba3970bb9b3c7a"),
        (112, false, 117381120, "b1fdfe16371999a7"),
        (113, false, 118398976, "1311835e14c7f634"),
        (114, false, 119447552, "d3117a927da0e8c1"),
        (115, false, 120496128, "1488d0033d38bcc7"),
        (116, false, 121544704, "df3f1e2878bfdfe7"),
        (120, false, 125741056, "6daf9eb7f3692f31"),
        (128, false, 134131712, "0fd58ee38de1f4ce"),
        (129, false, 135180288, "e9a1434298c7df33"),
        (150, false, 157206528, "d4fe89ab9f1c8973"),
        (160, false, 167694336, "e7c3b8c0d9dedcb9"),
        (161, false, 168744960, "2f20e8ca3f392455"),
        (165, false, 172939264, "a385b5d9d82b59ff"),
        (166, false, 173987840, "f8c1a2c4e5fb356e"),
        (167, false, 175036416, "278a73eb998d8dfc"),
        (168, false, 176084992, "a5c8b6667ee58dbf"),
        (169, false, 177135616, "bc12ad03c6f35162"),
        (170, false, 178192384, "dc99abcd9e06a88d"),
        (180, false, 188680192, "8c11fd38a01e16c9"),
        (200, false, 209657856, "885ff2bb862034e6"),
        (210, false, 220145664, "cf73d0f9214ebc1a"),
        (220, false, 230633472, "f181d44ce970ad5d"),
        (225, false, 235716608, "9a5ae1cb508d2c4e"),
        (230, false, 240959488, "0ec23f262ac0e258"),
        (235, false, 246204416, "78366ef740cd53ca"),
        (239, false, 250398720, "48a4bb4f1a1c0fb6"),
        (250, false, 261935104, "0df946493cebd9a3"),
        (300, false, 314370048, "60f42878057153d1"),
        (320, false, 335343616, "b117a4218a63afcb"),
        (322, false, 337442816, "1425723a9f04aa69"),
        (324, false, 339539968, "b003f10ec6291d30"),
        (326, false, 341637120, "ae6fa8a94b174339"),
        (328, false, 343734272, "aa7a758908c2e4a4"),
        (330, false, 345839616, "e4202408108937cd"),
        (400, false, 419250176, "f236f1582d8f17e5"),
        (482, false, 504948736, "2c34d806a78e173c"),
        (489, false, 512288768, "c049fd2213f6a7fb"),
        (490, false, 513345536, "21588dee577a9f9a"),
        (491, false, 514394112, "b24ebc20c999f549"),
        (500, false, 523833344, "7bb45bb04f8dc1c6"),
        (640, false, 670642176, "5fe4040e5d55f6b7"),
        (649, false, 680081408, "8332da5d35e04f4a"),
        (650, false, 681138176, "e58b211313519bee"),
        (651, false, 682186752, "0683da4bc4818473"),
        (800, false, 838434816, "a428d6a0d8859bbc"),
        (809, false, 847872000, "0d7548a38cac6056"),
        (810, false, 848928768, "162f52b5cadd5001"),
        (811, false, 849977344, "8e22a2907d71314a"),
        (971, false, 1017204736, "be4edcb65af52bc0"),
        (985, false, 1031884800, "1a0a902db23a04c2"),
        (1000, false, 1047613440, "0d5062edf6f133ac"),
        (1024, false, 1072781312, "abfea1eb4c56ae97"),
        (96, true, 100528128, "26ce1680cb7d2ca5"),
        (239, true, 250398720, "819216f846e18580"),
        (481, true, 503900160, "32e1de087b39d551"),
        (633, true, 663302144, "ca6f7b9e44247bc2"),
        (962, true, 1007765504, "88291c410a6a04f3"),
    ]

    /// SHA-256 (16 hex) of EMXP's image with OS 2.14 (emax2_os.bin), sectors 0..<(dataStart + 504).
    static let osVectors: [Int: String] = [96: "41e9bb5cd4bd9772", 239: "8ab53053bcd13e89"]

    private func shortHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    func testMetadataMatchesEMXP() throws {
        for (mb, preset, size, digest) in Self.vectors {
            let lba = preset ? EmaxIIFormatter.presetLastLBA[mb]! : min(mb * 2048, 0x1F_FFFF)
            let g = EmaxIIFormatter.geometry(lastLBA: lba)
            XCTAssertEqual(g.imageBytes, size, "image size \(mb) MB preset=\(preset)")
            XCTAssertEqual(shortHash(EmaxIIFormatter.metadata(for: g)), digest, "metadata \(mb) MB preset=\(preset)")
        }
    }

    func testPresetsUseEMXPDeviceSizes() throws {
        XCTAssertEqual(try EmaxIIFormatter.lastLBA(forSizeMB: 96), 196_607)
        XCTAssertEqual(try EmaxIIFormatter.lastLBA(forSizeMB: 100), 204_800)
        XCTAssertEqual(try EmaxIIFormatter.lastLBA(forSizeMB: 1024), 0x1F_FFFF)
        XCTAssertThrowsError(try EmaxIIFormatter.lastLBA(forSizeMB: 1025))
        for (mb, bytes) in ImageCreator.diskSizes {
            XCTAssertEqual(EmaxIIFormatter.geometry(lastLBA: try EmaxIIFormatter.lastLBA(forSizeMB: mb)).imageBytes, bytes)
        }
    }

    func testCreatedImageIsMetadataThenZeros() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fmt_\(UUID().uuidString).ez2")
        defer { try? FileManager.default.removeItem(at: url) }
        let g = try EmaxIIFormatter.createImage(at: url, sizeMB: 5)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, g.imageBytes)
        let meta = EmaxIIFormatter.metadata(for: g)
        XCTAssertEqual(data.prefix(meta.count), meta)
        XCTAssertFalse(data.dropFirst(meta.count).contains { $0 != 0 })
    }

    private var osFileURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("EmaxForge/Resources/emax2_os.bin")
    }

    func testOSInstallMatchesEMXP() throws {
        guard let os = try? Data(contentsOf: osFileURL), os.count == EmaxIIFormatter.emxOSFileBytes else {
            throw XCTSkip("emax2_os.bin not available (Git LFS not pulled?)")
        }
        XCTAssertEqual(EmaxIIFormatter.emxOSVersion(os), "2.14")
        let osData = try EmaxIIFormatter.osData(fromEMX: os)
        for (mb, digest) in Self.osVectors {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("os_\(UUID().uuidString).ez2")
            defer { try? FileManager.default.removeItem(at: url) }
            let g = try EmaxIIFormatter.createImage(at: url, sizeMB: mb, osData: osData)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(shortHash(data.prefix((g.dataStart + 504) * 512)), digest, "OS image \(mb) MB")
            // Copying the OS back out of the image gives the same result
            let again = try EmaxIIFormatter.osData(fromImage: data)
            XCTAssertEqual(again.prefix(osData.count), osData)
        }
    }
}
