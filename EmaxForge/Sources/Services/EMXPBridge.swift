import Foundation
import Darwin

/// Runs EMXP (emxpn.exe) under Whisky's Wine in a pseudo-terminal and drives its text menus
/// to convert SoundFont2 files into EMAX II banks (.EB2). EMXP's conversion is the one that
/// is known to produce banks the EMAX II loads; EmaxForge then imports the .EB2 files.
///
/// EMXP has no command-line interface, so this sends the same keystrokes a person would:
/// main menu 4 (SoundFont2) → A (all) → C (convert) → 2 (EMAX-II) → 1 (bank files)
/// → 1 + Return (batch) → U (use current folder), then waits for the report.
/// EMXP works in its default folder, <EMXP folder>/Images, which must hold no other
/// .SF2 or .EB2 files while EmaxForge uses it.
enum EMXPBridge {

    enum BridgeError: Error, LocalizedError {
        case emxpNotFound
        case wineNotFound
        case bottleNotFound
        case workFolderBusy([String])
        case wrongFolder(String)
        case timeout(String)
        case launchFailed
        case noOutput

        var errorDescription: String? {
            switch self {
            case .emxpNotFound:
                return "EMXP (emxpn.exe) hittades inte. Lägg EMXP-mappen i Hämtade filer (t.ex. ~/Downloads/EMXP_v3_11_5)."
            case .wineNotFound:
                return "Whisky/Wine hittades inte. Installera Whisky (getwhisky.app)."
            case .bottleNotFound:
                return "Ingen Whisky-flaska hittades för EMXP."
            case .workFolderBusy(let files):
                return "EMXP:s Images-mapp innehåller andra SF2/EB2-filer: \(files.prefix(5).joined(separator: ", ")). Flytta dem och försök igen."
            case .wrongFolder(let f):
                return "EMXP arbetar i fel mapp (\(f)). Välj mappen Images i EMXP:s SoundFont2-meny och försök igen."
            case .timeout(let step):
                return "EMXP svarade inte (\(step))."
            case .launchFailed:
                return "Kunde inte starta EMXP."
            case .noOutput:
                return "EMXP skapade inga banker."
            }
        }
    }

    struct Setup {
        let emxpExe: URL
        let wine: URL
        let prefix: URL
        var workFolder: URL { emxpExe.deletingLastPathComponent().appendingPathComponent("Images") }
    }

    // MARK: - Locate EMXP, Wine and the Whisky bottle

    static func locate() throws -> Setup {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var exe: URL?
        for base in [home.appendingPathComponent("Downloads"), home.appendingPathComponent("Applications"),
                     home, URL(fileURLWithPath: "/Applications")] {
            guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { continue }
            for dir in items.sorted(by: { $0.lastPathComponent > $1.lastPathComponent })
            where dir.lastPathComponent.uppercased().hasPrefix("EMXP") {
                let cand = dir.appendingPathComponent("emxpn.exe")
                if fm.fileExists(atPath: cand.path) { exe = cand; break }
            }
            if exe != nil { break }
        }
        guard let emxp = exe else { throw BridgeError.emxpNotFound }

        let wine = home.appendingPathComponent("Library/Application Support/com.isaacmarovitz.Whisky/Libraries/Wine/bin/wine64")
        guard fm.isExecutableFile(atPath: wine.path) else { throw BridgeError.wineNotFound }

        let bottles = home.appendingPathComponent("Library/Containers/com.isaacmarovitz.Whisky/Bottles")
        let all = ((try? fm.contentsOfDirectory(at: bottles, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("drive_c").path) }
        // Prefer a bottle whose metadata mentions EMXP.
        let preferred = all.first { url in
            let meta = (try? String(contentsOf: url.appendingPathComponent("Metadata.plist"), encoding: .utf8)) ?? ""
            return meta.localizedCaseInsensitiveContains("emxp")
        }
        guard let prefix = preferred ?? all.first else { throw BridgeError.bottleNotFound }
        return Setup(emxpExe: emxp, wine: wine, prefix: prefix)
    }

    static var isAvailable: Bool { (try? locate()) != nil }

    // MARK: - Convert

    /// Convert SoundFont2 files to .EB2 bank files with EMXP.
    /// Returns the .EB2 files, copied into a new temporary folder (caller may delete it).
    static func convertSoundFonts(_ sf2URLs: [URL], progress: @escaping (String) -> Void = { _ in }) throws -> [URL] {
        let setup = try locate()
        let fm = FileManager.default
        let work = setup.workFolder
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let busy = ((try? fm.contentsOfDirectory(atPath: work.path)) ?? [])
            .filter { ["sf2", "eb2"].contains(($0 as NSString).pathExtension.lowercased()) }
        guard busy.isEmpty else { throw BridgeError.workFolderBusy(busy) }

        // EMXP shows DOS-style names; give each input a short, unique, safe name.
        var copied: [URL] = []
        defer { for u in copied { try? fm.removeItem(at: u) } }
        for (i, src) in sf2URLs.enumerated() {
            let base = src.deletingPathExtension().lastPathComponent
                .uppercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
            let name = String(base.prefix(20)) + (sf2URLs.count > 1 ? "_\(i)" : "")
            let dst = work.appendingPathComponent(name).appendingPathExtension("SF2")
            try fm.copyItem(at: src, to: dst)
            copied.append(dst)
        }

        progress("Startar EMXP…")
        let session = try PTYSession(setup: setup)
        defer { session.terminate() }

        try session.waitFor("MAIN MENU", timeout: 60, step: "start")
        try session.send("4")
        try session.waitFor("SOUNDFONT2 FILE OVERVIEW", timeout: 60, step: "SoundFont2-menyn")
        let folder = session.text(after: "CURRENT FOLDER =").prefix(120)
        if !folder.uppercased().contains("\\IMAGES\\") { throw BridgeError.wrongFolder(String(folder)) }
        Thread.sleep(forTimeInterval: 1.0)
        session.mark()
        try session.send("a")
        Thread.sleep(forTimeInterval: 1.0)
        try session.send("c")
        try session.waitFor("SELECT TARGET SAMPLER FORMAT", timeout: 30, step: "välj sampler")
        try session.send("2")
        try session.waitFor("FILE/DISK TYPE", timeout: 30, step: "välj filtyp")
        try session.send("1")
        try session.waitFor("Pleaseenteryourchoice", timeout: 30, step: "batch-läge")
        // Option 1 (BATCH) is the default selection on this screen; Return accepts it.
        Thread.sleep(forTimeInterval: 0.5)
        try session.send("\r")
        try session.waitFor("SELECT TARGET FOLDER", timeout: 30, step: "målmapp")
        progress("EMXP konverterar \(sf2URLs.count) fil(er)…")
        try session.send("u")
        try session.waitFor("REPORT", timeout: 600, step: "konvertering")
        Thread.sleep(forTimeInterval: 1.0)

        // Move the results out of EMXP's folder.
        let out = fm.temporaryDirectory.appendingPathComponent("emxp-" + UUID().uuidString)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        var results: [URL] = []
        for name in (try fm.contentsOfDirectory(atPath: work.path)).sorted()
        where (name as NSString).pathExtension.lowercased() == "eb2" {
            let dst = out.appendingPathComponent(name)
            try fm.moveItem(at: work.appendingPathComponent(name), to: dst)
            results.append(dst)
        }
        guard !results.isEmpty else { throw BridgeError.noOutput }
        return results
    }

    /// Convert SoundFont2 files with EMXP and import the banks into an HD image.
    /// Bank names come from the bank itself (offset 0x1AC), as EMXP set them.
    static func convertAndImport(sf2URLs: [URL], into imageURL: URL,
                                 progress: @escaping (String) -> Void = { _ in }) throws -> [BankImporter.ImportResult] {
        let banks = try convertSoundFonts(sf2URLs, progress: progress)
        defer { if let dir = banks.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: dir) } }
        var results: [BankImporter.ImportResult] = []
        for url in banks {
            progress("Lägger in \(url.deletingPathExtension().lastPathComponent)…")
            let name = bankName(of: url)
            results.append(try BankImporter.importBank(eb2URL: url, into: imageURL, allowDuplicate: true, bankName: name))
        }
        return results
    }

    static func bankName(of eb2: URL) -> String? {
        guard let d = try? Data(contentsOf: eb2), d.count >= 0x1B8 else { return nil }
        let s = String(decoding: d[0x1AC..<0x1B8], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }

    // MARK: - Pseudo-terminal session

    final class PTYSession {
        private var fd: Int32 = -1
        private var pid: pid_t = 0
        private var raw: [UInt8] = []
        private var markOffset = 0

        init(setup: Setup) throws {
            var ws = winsize(ws_row: 25, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
            var master: Int32 = -1
            let wine = setup.wine.path, exe = setup.emxpExe.lastPathComponent
            let cwd = setup.emxpExe.deletingLastPathComponent().path
            var env = ProcessInfo.processInfo.environment
            env["WINEPREFIX"] = setup.prefix.path
            env["WINEDEBUG"] = "-all"
            env["TERM"] = "xterm"
            let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
            let argv = [strdup(wine), strdup(exe), nil]
            let child = forkpty(&master, nil, nil, &ws)
            if child < 0 { throw BridgeError.launchFailed }
            if child == 0 {
                chdir(cwd)
                execve(wine, argv, envp)
                _exit(127)
            }
            for p in argv { free(p) }
            for p in envp { free(p) }
            fd = master
            pid = child
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }

        private func pump() {
            var tmp = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(fd, &tmp, tmp.count)
                if n <= 0 { break }
                raw.append(contentsOf: tmp[0..<n])
            }
        }

        /// EMXP's screen output with escape sequences and all whitespace removed
        /// (conhost positions the cursor before many single characters).
        static func clean(_ bytes: ArraySlice<UInt8>) -> String {
            var out = String.UnicodeScalarView()
            var i = bytes.startIndex
            while i < bytes.endIndex {
                let c = bytes[i]
                if c == 0x1B {
                    i += 1
                    if i < bytes.endIndex, bytes[i] == UInt8(ascii: "[") {
                        i += 1
                        while i < bytes.endIndex, !(bytes[i] >= 0x40 && bytes[i] <= 0x7E) { i += 1 }
                    } else if i < bytes.endIndex, bytes[i] == UInt8(ascii: "]") {
                        while i < bytes.endIndex, bytes[i] != 0x07 { i += 1 }
                    }
                    i += 1
                    continue
                }
                if c > 0x20 && c < 0x7F { out.append(Unicode.Scalar(c)) }
                i += 1
            }
            return String(out)
        }

        /// conhost only redraws characters that changed on screen, so a heading can come
        /// through with letters missing ("AUTOMAICALLY"). Accept a run of screen text that
        /// follows the needle in order, skipping at most two needle letters at a time,
        /// and covers at least 3/4 of it.
        static func fuzzyContains(_ hay: String, _ needle: String) -> Bool {
            if hay.contains(needle) { return true }
            let h = Array(hay), n = Array(needle)
            guard n.count > 3 else { return false }
            for start in h.indices where h[start] == n[0] || (n.count > 1 && h[start] == n[1]) {
                var j = 0, k = start, matched = 0
                while k < h.count, j < n.count {
                    guard let p = (j..<min(j + 3, n.count)).first(where: { n[$0] == h[k] }) else { break }
                    matched += 1; j = p + 1; k += 1
                }
                if j >= n.count - 1, matched * 4 >= n.count * 3 { return true }
            }
            return false
        }

        private static func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }

        func mark() { pump(); markOffset = raw.count }

        func send(_ s: String) throws {
            mark()
            let bytes = Array(s.utf8)
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
        }

        func waitFor(_ needle: String, timeout: TimeInterval, step: String) throws {
            let want = PTYSession.squash(needle)
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                pump()
                if PTYSession.fuzzyContains(PTYSession.clean(raw[markOffset...]), want) { return }
                if waitpid(pid, nil, WNOHANG) == pid { break }
                Thread.sleep(forTimeInterval: 0.3)
            }
            if let path = ProcessInfo.processInfo.environment["EMXP_DEBUG"] {
                try? PTYSession.clean(raw[...]).write(toFile: path, atomically: true, encoding: .utf8)
            }
            throw BridgeError.timeout(step)
        }

        /// Text (squashed) following the last occurrence of `needle`.
        func text(after needle: String) -> Substring {
            pump()
            let all = PTYSession.clean(raw[...])
            guard let r = all.range(of: PTYSession.squash(needle), options: .backwards) else { return "" }
            return all[r.upperBound...]
        }

        func terminate() {
            if pid > 0 { kill(pid, SIGTERM); Thread.sleep(forTimeInterval: 0.5); kill(pid, SIGKILL); waitpid(pid, nil, 0) }
            if fd >= 0 { close(fd) }
            pid = 0; fd = -1
        }
    }
}
