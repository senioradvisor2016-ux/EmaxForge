import Foundation

// Helper extension for debug logging
extension String {
    func appendToFile(atPath path: String) {
        let data = Data(self.utf8)
        if FileManager.default.fileExists(atPath: path) {
            if let fileHandle = FileHandle(forWritingAtPath: path) {
                fileHandle.seekToEndOfFile()
                fileHandle.write(data)
                fileHandle.closeFile()
            }
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}

/// Creates EMAX II HD images from scratch, byte-identical to EMXP (see EmaxIIFormatter).
/// No template files are needed: any size from 1 to 1024 MB can be created.
class ImageCreator {
    
    enum CreatorError: LocalizedError {
        case osFileNotFound
        case osFileTooLarge
        case invalidSize
        case unsupportedSize
        case writeError(String)
        
        var errorDescription: String? {
            switch self {
            case .osFileNotFound: return "EMAX II OS file not found"
            case .osFileTooLarge: return "OS file too large for the reserved OS area"
            case .invalidSize: return "Invalid image size"
            case .unsupportedSize: return "Unsupported size. Use 1-1024 MB (presets: 96, 239, 481, 633, 962 MB)."
            case .writeError(let msg): return "Write error: \(msg)"
            }
        }
    }
    
    /// Exact image sizes (bytes) EMXP v3.11.05 produces for its preset sizes.
    static let diskSizes: [Int: Int] = [
        96: 100_528_128,
        239: 250_398_720,
        481: 503_900_160,
        633: 663_302_144,
        962: 1_007_765_504
    ]
    
    /// Bundled EMAX-II OS (EMXP .EMX OS file, rev 2.14).
    static func bundledOSFileURL() -> URL? {
        ResourceLocator.resourceURL("emax2_os.bin")
    }
    
    /// Create a bootable EMAX II HD image: format like EMXP, then install the OS at cluster 1.
    ///
    /// - Parameters:
    ///   - sizeMB: 96/239/481/633/962 (EMXP presets) or any size 1-1024 MB
    ///   - osFileURL: an EMXP .EMX OS file or an EMAX II disk image with an OS.
    ///                nil uses the bundled OS (emax2_os.bin).
    static func createBootableImage(
        at destinationURL: URL,
        sizeMB: Int,
        osFileURL: URL? = nil
    ) throws {
        guard EmaxIIFormatter.sizeRangeMB.contains(sizeMB) else {
            throw CreatorError.unsupportedSize
        }
        guard let osURL = osFileURL ?? bundledOSFileURL(),
              FileManager.default.fileExists(atPath: osURL.path) else {
            throw CreatorError.osFileNotFound
        }
        let osData = try EmaxIIFormatter.loadOSData(from: osURL)
        guard osData.count <= EmaxIIFormatter.osReservedSectors * EmaxIIFormatter.sectorSize else {
            throw CreatorError.osFileTooLarge
        }
        let g = try EmaxIIFormatter.createImage(at: destinationURL, sizeMB: sizeMB, osData: osData)
        print("✅ Created bootable image \(destinationURL.lastPathComponent): \(sizeMB) MB, " +
              "\(g.clusters) clusters of \(g.clusterBytes / 1024) KB, OS from \(osURL.lastPathComponent)")
    }
    
    /// Create a blank EMAX II HD image (no OS), identical to EMXP's "leave OS blank".
    /// Used for data disks (HD20, HD30, etc.) in multi-image setups.
    static func createBlankImage(at destinationURL: URL, sizeMB: Int) throws {
        guard EmaxIIFormatter.sizeRangeMB.contains(sizeMB) else {
            throw CreatorError.unsupportedSize
        }
        try EmaxIIFormatter.createImage(at: destinationURL, sizeMB: sizeMB)
        
        let verify = DiskVerifier.verify(imageURL: destinationURL)
        if !verify.passed {
            print("⚠️ Post-create verification FAILED for \(destinationURL.lastPathComponent):")
            for check in verify.checks where !check.passed {
                print("  ❌ \(check.name): \(check.detail)")
            }
        }
        print("✅ Created blank data disk: \(destinationURL.lastPathComponent) (\(sizeMB) MB) [\(verify.summary)]")
    }
}
