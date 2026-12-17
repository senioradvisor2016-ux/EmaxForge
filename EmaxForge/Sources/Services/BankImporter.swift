import Foundation

/// Import .EB2 bank files into EMAX II HD images
///
/// Verified disk layout (from working disk analysis, Mar 21 2026):
///   Header:  sector 0 (0x000), 512 bytes
///   FAT:     ALWAYS at 0x400 (sector 2), size = header[0x1C] sectors
///   BNT:     sector header[0x10]*512, 32-byte entries, max header[0x14] banks
///   Clusters: sector header[0x20]*512, size computed from (diskSectors-caSector)/totalClusters
///
/// BNT entry layout (32 bytes) — verified vs BANK_HANDLING_ANALYSIS.md + analyze_image.swift:
///   [0-15]:  name, ASCII space/null padded to 16 bytes
///   [16-17]: bankIndex (U16 LE; 0x7800=OS, (slotIndex-1)*256 for user banks)
///   [18-19]: startCluster (U16 LE, actual FAT cluster index — what the EMAX II reads!)
///   [20-21]: cluster count
///   [22-23]: sectors used in the last cluster
///   [24-25]: bytes used in the last sector (1...512)
///   [26-27]: flags = 0x0081 (ALWAYS for user banks)
///   [28-31]: zeros
///
/// Cluster offset: data_start + (cluster - 1) * clusterSize (clusters numbered from 1; see EmaxIIDiskLayout)
class BankImporter {

    enum ImportError: LocalizedError {
        case notEmaxImage
        case imageTooSmall
        case noFreeSpace(needed: Int, available: Int)
        case bankTooSmall
        case noFreeBNTSlot
        case duplicateBankName(String)
        case writeError(String)
        case unsupportedFormat(String)

        var errorDescription: String? {
            switch self {
            case .notEmaxImage:   return "Not a valid EMAX II image (missing EMX2 magic)"
            case .imageTooSmall:  return "Image file too small"
            case .noFreeSpace(let needed, let available):
                return "Not enough space: need \(needed) cluster(s), only \(available) free"
            case .bankTooSmall:   return "Bank file is too small to be valid"
            case .noFreeBNTSlot:  return "No free bank slot (BNT full)"
            case .duplicateBankName(let name): return "Bank '\(name)' already exists in this image (use allowDuplicate to override)"
            case .writeError(let msg): return "Write error: \(msg)"
            case .unsupportedFormat(let msg): return "Unsupported format: \(msg)"
            }
        }
    }

    struct ImportResult {
        let bankName: String
        let clustersUsed: Int
        let sizeBytes: Int
        let catalogIndex: Int
    }

    /// Parsed disk geometry from header
    private struct DiskGeometry {
        let clusterSize: Int
        let fatSectors: UInt32
        let bntStartSector: UInt32
        let maxBanks: Int
        let clusterAreaStartSector: UInt32
        let totalClusters: Int

        /// FAT is ALWAYS at 0x400 regardless of header field 0x0C
        var fatOffset: UInt64 { 0x400 }
        var fatSize: Int { Int(fatSectors) * 512 }
        var fatEntryCount: Int { fatSize / 2 }
        var bntOffset: UInt64 { UInt64(bntStartSector) * 512 }
        var clusterAreaOffset: UInt64 { UInt64(clusterAreaStartSector) * 512 }

        /// cluster → byte offset in image (clusters numbered from 1, cluster 1 = OS):
        ///   cluster 1 → ca_off, cluster n → ca_off + (n-1)*cs
        func clusterOffset(_ cluster: Int) -> UInt64 {
            UInt64(EmaxIIDiskLayout.clusterOffset(cluster, dataStart: Int(clusterAreaOffset), clusterBytes: clusterSize))
        }
    }

    /// Parse disk geometry from header
    private static func parseGeometry(header: Data, fileSize: UInt64) throws -> DiskGeometry {
        guard header.count >= 40 else { throw ImportError.imageTooSmall }
        guard String(data: header[0..<4], encoding: .ascii) == "EMX2" else {
            throw ImportError.notEmaxImage
        }

        // Cluster size comes from the cluster shift at header byte 0x28. (Header 0x04 is the
        // number of usable sectors, not the cluster size.)
        let totalClusters = Int(header.readU32LE(at: 0x24))
        let clusterSize = EmaxIIDiskLayout.clusterBytes(header: header)
        _ = fileSize

        return DiskGeometry(
            clusterSize:            clusterSize,
            fatSectors:             header.readU32LE(at: 0x1C),
            bntStartSector:         header.readU32LE(at: 0x10),
            maxBanks:               EmaxIIDiskLayout.bankSlots(header: header) - 1,
            clusterAreaStartSector: header.readU32LE(at: 0x20),
            totalClusters:          totalClusters
        )
    }

    /// Import a single bank file (.EB2 or .raw) into an HD image
    static func importBank(eb2URL: URL, into imageURL: URL, allowDuplicate: Bool = false,
                           bankName nameOverride: String? = nil) throws -> ImportResult {

        // EB2 filename IS the bank name — EB2 data starts with EMAX-encoded bytes, not ASCII
        let bankData = EmaxIIDiskLayout.bankForDisk(try Data(contentsOf: eb2URL))
        guard bankData.count >= 512 else { throw ImportError.bankTooSmall }

        let bankName: String = {
            var name = nameOverride ?? eb2URL.deletingPathExtension().lastPathComponent
            // Truncate to 14 chars (EMAX II limit)
            if name.count > 14 { name = String(name.prefix(14)) }
            return name
        }()

        // Open image for update
        let handle = try FileHandle(forUpdating: imageURL)
        defer { handle.closeFile() }

        let fileSize = Int(handle.seekToEndOfFile())
        guard fileSize >= 0x2000 else { throw ImportError.imageTooSmall }

        // Parse header
        handle.seek(toFileOffset: 0)
        let headerData = handle.readData(ofLength: 512)
        let diskSize = try handle.seekToEnd()
        let geo = try parseGeometry(header: headerData, fileSize: diskSize)

        // Read FAT (always at 0x400)
        handle.seek(toFileOffset: geo.fatOffset)
        let fatData = handle.readData(ofLength: geo.fatSize)
        var fat = [UInt16]()
        fat.reserveCapacity(geo.fatEntryCount)
        for i in stride(from: 0, to: min(geo.fatSize, fatData.count), by: 2) {
            fat.append(fatData.readU16LE(at: i))
        }

        // --- Duplicate name check (before any allocation) ---
        // Read BNT early so we can reject duplicates without side effects.
        let bntTotalSizeEarly = Int(geo.clusterAreaStartSector - geo.bntStartSector) * 512
        handle.seek(toFileOffset: geo.bntOffset)
        let bntEarlyData = handle.readData(ofLength: bntTotalSizeEarly)
        let maxSlotsEarly = min(geo.maxBanks + 1, bntTotalSizeEarly / 32)
        for i in 1..<maxSlotsEarly {
            let start = i * 32, end = start + 32
            guard end <= bntEarlyData.count else { break }
            // Use subdata(in:) to get a properly re-indexed copy (Data slice indices are absolute).
            let entry = bntEarlyData.subdata(in: start..<end)
            guard !EmaxIIDiskLayout.isFreeSlot(entry) else { continue }
            let existingName = String(data: entry[0..<16], encoding: .ascii)?
                .trimmingCharacters(in: .init(charactersIn: "\0 ")) ?? ""
            if existingName == bankName && !allowDuplicate {
                throw ImportError.duplicateBankName(bankName)
            }
        }

        // Calculate clusters needed
        let clustersNeeded = (bankData.count + geo.clusterSize - 1) / geo.clusterSize

        // Determine used clusters by scanning FAT for non-free entries.
        // Free = 0x0000, Used = anything else (0x7FFF, 0x8080, 0x8000, or next cluster index).
        // Scan from index 0 — cluster 0 may be used (e.g. STEEL DRUMS on HD0.hda).
        // Clusters are numbered 1...totalClusters; FAT[0] is reserved. Prefer one contiguous
        // run (as EMXP and the EMAX II lay banks out); fall back to the first free clusters.
        let clusterRange = 1..<min(fat.count, geo.totalClusters + 1)
        var freeClusters = [Int]()
        var runStart = -1
        for i in clusterRange {
            if fat[i] == 0x0000 {
                if runStart < 0 { runStart = i }
                if i - runStart + 1 >= clustersNeeded {
                    freeClusters = Array(runStart...i)
                    break
                }
            } else {
                runStart = -1
            }
        }
        if freeClusters.isEmpty {
            for i in clusterRange where fat[i] == 0x0000 {
                freeClusters.append(i)
                if freeClusters.count >= clustersNeeded { break }
            }
        }

        guard freeClusters.count >= clustersNeeded else {
            let totalFree = (1..<min(fat.count, geo.totalClusters + 1))
                .filter { fat[$0] == 0x0000 }.count
            throw ImportError.noFreeSpace(needed: clustersNeeded, available: totalFree)
        }

        let allocated = Array(freeClusters.prefix(clustersNeeded))

        // Write bank data to clusters (cluster n → data_start + (n-1)*cs)
        for (i, cluster) in allocated.enumerated() {
            let dataStart = i * geo.clusterSize
            let dataEnd   = min(dataStart + geo.clusterSize, bankData.count)
            let chunk     = bankData[dataStart..<dataEnd]

            handle.seek(toFileOffset: geo.clusterOffset(cluster))
            handle.write(chunk)

            let remaining = geo.clusterSize - chunk.count
            if remaining > 0 {
                handle.write(Data(count: remaining))
            }
        }

        // Update FAT chain — use 0x7FFF as end-of-chain (EMAX II hardware standard).
        // All readers (EmaxIIFileSystem.traceChain, BankExtractor, DiskInspectorService) expect 0x7FFF.
        for i in 0..<allocated.count {
            let cluster = allocated[i]
            fat[cluster] = i < allocated.count - 1
                ? UInt16(allocated[i + 1])
                : 0x7FFF  // end-of-chain
        }

        // Write updated FAT at 0x400
        var newFatData = Data(count: geo.fatSize)
        for i in 0..<fat.count {
            newFatData.writeU16LE(fat[i], at: i * 2)
        }
        handle.seek(toFileOffset: geo.fatOffset)
        handle.write(newFatData)

        // --- Find free BNT slot (32-byte entries, slot 0 = OS, skip it) ---
        let bntTotalSize = Int(geo.clusterAreaStartSector - geo.bntStartSector) * 512
        handle.seek(toFileOffset: geo.bntOffset)
        let bntData = handle.readData(ofLength: bntTotalSize)

        let maxSlots = min(geo.maxBanks + 1, bntTotalSize / 32)  // +1 for OS
        var slotIndex = -1
        for i in 1..<maxSlots {
            let start = i * 32
            let end   = start + 32
            guard end <= bntData.count else { break }
            let entry = bntData[start..<end]
            if EmaxIIDiskLayout.isFreeSlot(entry) {
                slotIndex = i
                break
            }
        }
        guard slotIndex >= 0 else { throw ImportError.noFreeBNTSlot }

        // --- Build 32-byte BNT entry ---
        var bntEntry = Data(count: 32)

        // [0-13]: name, ASCII, space-padded to 14 chars
        // [14-15]: 0x00 0x00 (null padding, not part of name)
        let paddedName = bankName.padding(toLength: 14, withPad: " ", startingAt: 0)
        let nameData   = (paddedName + "\0\0").data(using: .ascii) ?? Data(count: 16)
        bntEntry.replaceSubrange(0..<16, with: nameData.prefix(16))

        // BNT entry layout (verified vs BANK_HANDLING_ANALYSIS.md and analyze_image.swift):
        //   +00..+0F  name, ASCII, space/null padded to 16 bytes
        //   +10..+11  bankIndex    (U16 LE: (slotIndex-1)*256 for user banks)
        //   +12..+13  startCluster (U16 LE: actual FAT cluster — what EMAX II hardware reads!)
        //   +14..+15  cluster count
        //   +16..+17  sectors used in the last cluster
        //   +18..+19  bytes used in the last sector
        //   +1A..+1B  flags = 0x0081 (active bank entry, ALWAYS)
        //   +1C..+1F  zeros

        // [16-17]: bankIndex — (slotIndex-1)*256 per EMAX II convention (slot 1→0x0000, slot 2→0x0100, ...)
        let userBankOrdinal = max(0, slotIndex - 1)  // 0-based: first user bank = 0
        bntEntry.writeU16LE(UInt16(userBankOrdinal * 256), at: 16)

        // [18-19]: startCluster (the actual FAT start cluster — EMAX II hardware reads this field)
        bntEntry.writeU16LE(UInt16(allocated[0]), at: 18)

        // [20-25]: bank length — cluster count, sectors used in the last cluster, bytes used
        // in the last sector. The EMAX II reads the bank by these; zeros give "EOF Error!".
        let len = EmaxIIDiskLayout.lengthFields(length: bankData.count, clusterBytes: geo.clusterSize)
        bntEntry.writeU16LE(UInt16(len.clusters), at: 20)
        bntEntry.writeU16LE(UInt16(len.lastSectors), at: 22)
        bntEntry.writeU16LE(UInt16(len.lastBytes), at: 24)

        // [26-27]: flags = 0x0081 (active entry, ALWAYS this value for user banks)
        bntEntry.writeU16LE(0x0081, at: 26)

        // [28-31]: zeros (already zeroed)

        // Write BNT entry
        let entryOffset = geo.bntOffset + UInt64(slotIndex * 32)
        handle.seek(toFileOffset: entryOffset)
        handle.write(bntEntry)

        handle.synchronizeFile()

        print("✅ Imported '\(bankName)': \(allocated.count) clusters (\(bankData.count) bytes) at BNT slot \(slotIndex), cluster \(allocated[0])")

        return ImportResult(
            bankName:     bankName,
            clustersUsed: allocated.count,
            sizeBytes:    bankData.count,
            catalogIndex: slotIndex
        )
    }

    /// Import multiple .EB2 files
    static func importBanks(
        eb2URLs: [URL],
        into imageURL: URL,
        allowDuplicates: Bool = false
    ) -> (results: [ImportResult], errors: [(URL, Error)]) {
        var results = [ImportResult]()
        var errors  = [(URL, Error)]()

        for url in eb2URLs {
            do {
                let result = try importBank(eb2URL: url, into: imageURL, allowDuplicate: allowDuplicates)
                results.append(result)
            } catch {
                errors.append((url, error))
            }
        }

        return (results, errors)
    }

    /// Free-space info for an image
    static func freeSpaceInfo(imageURL: URL) -> (freeClusters: Int, clusterSize: Int, freeBytes: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: imageURL) else { return nil }
        defer { handle.closeFile() }

        handle.seek(toFileOffset: 0)
        let header = handle.readData(ofLength: 512)
        guard let fileSize = try? handle.seekToEnd() else { return nil }
        guard let geo = try? parseGeometry(header: header, fileSize: fileSize) else { return nil }

        handle.seek(toFileOffset: geo.fatOffset)
        let fatData = handle.readData(ofLength: geo.fatSize)

        var fatArr = [UInt16]()
        for i in stride(from: 0, to: min(geo.fatSize, fatData.count), by: 2) {
            fatArr.append(fatData.readU16LE(at: i))
        }

        var freeCount = 0
        for i in 1..<min(fatArr.count, geo.totalClusters + 1) {
            if fatArr[i] == 0x0000 { freeCount += 1 }
        }

        return (freeCount, geo.clusterSize, freeCount * geo.clusterSize)
    }
}

// MARK: - Data helpers

private extension Data {
    func readU16LE(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return withUnsafeBytes { $0.baseAddress!.advanced(by: offset).loadUnaligned(as: UInt16.self) }
    }

    func readU32LE(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return withUnsafeBytes { $0.baseAddress!.advanced(by: offset).loadUnaligned(as: UInt32.self) }
    }

    mutating func writeU16LE(_ value: UInt16, at offset: Int) {
        self[offset]     = UInt8(value & 0xFF)
        self[offset + 1] = UInt8(value >> 8)
    }
}
