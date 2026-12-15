import Foundation

/// Finds EmaxForge's resource files (boot templates, header/banktable .bin files)
/// and the repository's helper scripts without relying on a hardcoded home folder.
///
/// Search order:
/// 1. `EMAXFORGE_RESOURCES` / `EMAXFORGE_ROOT` environment variables (explicit override)
/// 2. The app bundle (`Contents/Resources`, also `Contents/Resources/Resources`)
/// 3. The source tree this file was compiled from (works for `swift build` / `swift run`
///    from any checkout location)
/// 4. The legacy `~/clawd/EmaxForge` checkout, kept for backward compatibility
enum ResourceLocator {

    /// `<repo>/EmaxForge/Resources`, derived from this file's compile-time path:
    /// `<repo>/EmaxForge/Sources/Utilities/ResourceLocator.swift`
    private static let sourceResourcesDir: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Utilities
        .deletingLastPathComponent()   // Sources
        .deletingLastPathComponent()   // EmaxForge
        .appendingPathComponent("Resources")

    /// Repository root (the folder that holds the cli-*.swift scripts).
    private static let sourceRepoRoot: URL = sourceResourcesDir
        .deletingLastPathComponent()   // EmaxForge
        .deletingLastPathComponent()   // <repo>

    private static let legacyRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("clawd/EmaxForge")

    /// Directories that may contain the contents of `EmaxForge/Resources`, best first.
    static var resourceDirectories: [URL] {
        var dirs: [URL] = []
        let env = ProcessInfo.processInfo.environment
        if let override = env["EMAXFORGE_RESOURCES"], !override.isEmpty {
            dirs.append(URL(fileURLWithPath: override))
        }
        if let root = env["EMAXFORGE_ROOT"], !root.isEmpty {
            dirs.append(URL(fileURLWithPath: root).appendingPathComponent("EmaxForge/Resources"))
        }
        if let bundleResources = Bundle.main.resourceURL {
            dirs.append(bundleResources)
            dirs.append(bundleResources.appendingPathComponent("Resources"))
        }
        dirs.append(sourceResourcesDir)
        dirs.append(legacyRoot.appendingPathComponent("EmaxForge/Resources"))
        return dirs
    }

    /// Directories that may contain the repository's helper scripts, best first.
    static var scriptDirectories: [URL] {
        var dirs: [URL] = []
        if let root = ProcessInfo.processInfo.environment["EMAXFORGE_ROOT"], !root.isEmpty {
            dirs.append(URL(fileURLWithPath: root))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        dirs.append(cwd)
        dirs.append(cwd.deletingLastPathComponent())
        if let bundleResources = Bundle.main.resourceURL {
            dirs.append(bundleResources)
        }
        dirs.append(sourceRepoRoot)
        dirs.append(legacyRoot)
        return dirs
    }

    /// Returns the first existing, non-empty file at `relativePath` inside a resource directory.
    /// Zero-byte placeholders are skipped so a real copy further down the list can be used.
    static func resourceURL(_ relativePath: String) -> URL? {
        firstNonEmptyFile(relativePath, in: resourceDirectories)
    }

    /// Returns the first existing helper script with the given file name.
    static func scriptURL(_ fileName: String) -> URL? {
        firstNonEmptyFile(fileName, in: scriptDirectories)
    }

    /// Human-readable list of where `relativePath` was searched, for error messages.
    static func searchedLocations(for relativePath: String) -> String {
        resourceDirectories
            .map { "  " + $0.appendingPathComponent(relativePath).path }
            .joined(separator: "\n")
    }

    private static func firstNonEmptyFile(_ relativePath: String, in dirs: [URL]) -> URL? {
        let fm = FileManager.default
        for dir in dirs {
            let candidate = dir.appendingPathComponent(relativePath)
            guard fm.fileExists(atPath: candidate.path) else { continue }
            let size = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? Int) ?? 0
            if size > 0 {
                return candidate
            }
        }
        return nil
    }
}
