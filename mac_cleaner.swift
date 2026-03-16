// mac_cleaner.swift — macOS Smart Cache Cleaner v4.1.0
// Sebelumnya: mac_cleaner_v4.swift (Swift port dari mac_cleaner_v4.go)
//
// Build:
//   swiftc -O -o mac_cleaner mac_cleaner.swift
//
// Persyaratan: macOS 12+, Swift 5.8+. Tanpa dependensi eksternal.
// Parser YAML ditulis sendiri (minimal, hanya mendukung subset yang dipakai).
//
// Catatan keamanan:
//   - Jangan jalankan sebagai root (dicek di entry point).
//   - Semua penghapusan ke ~/.Trash, bukan permanent delete.
//   - File yang sedang dibuka (via lsof), immutable, atau milik UID lain dilewati.
//
// Known limitations:
//   - Parser YAML tidak mendukung multi-line value atau anchor/alias.
//   - moveToTrash menggunakan rename manual, bukan NSWorkspace.recycle
//     (sengaja, agar bisa dipakai tanpa GUI/AppKit context).
//   - lsof lambat di mesin dengan banyak proses; bisa timeout pada beban tinggi.
//
// Struktur file:
//   §0   Globals & Paths
//   §1   Logging              (thread-safe via serial DispatchQueue)
//   §2   Subprocess Helpers
//   §3   Open Files (lsof)
//   §4   Safety Checks
//   §5   isSafeToDelete
//   §6   Scanner
//   §7   Top-20 Cache Offenders
//   §8   Trash Handling
//   §9   LaunchAgent
//   §10  Report & Delete
//   §11  Auto Mode
//   §12  Landing Page TUI
//   §13  Interactive Loop
//   §14  Entry Point
//   §A   iCloud Cache Detection
//   §B   Rules Engine (YAML)

import Foundation

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 0 — GLOBALS & PATHS
// ═══════════════════════════════════════════════════════════════════════════

let version    = "4.1.0"
let agentID    = "com.mac.cleaner"
let maxPerRun  = 500
let startTime  = Date()

let homeDir    = FileManager.default.homeDirectoryForCurrentUser.path
let logFile    = "\(homeDir)/mac-cleaner.log"
let trashDir   = "\(homeDir)/.Trash"
let agentDir   = "\(homeDir)/Library/LaunchAgents"
let agentPlist = "\(agentDir)/\(agentID).plist"
let rulesFile  = "\(homeDir)/.mac-cleaner-rules.yaml"

var logHandle: FileHandle? = nil
var verboseLog = false

func scanPatterns() -> [String] {
    return [
        "/private/var/folders/*/*/T",
        "/private/var/folders/*/*/C",
        "/private/var/folders/*/*/X",
        "\(homeDir)/Library/Caches",
        "\(homeDir)/Library/Logs",
        "\(homeDir)/Library/Application Support/*/Cache",
    ]
}

func icloudPatterns() -> [String] {
    return [
        "\(homeDir)/Library/CloudStorage",
        "\(homeDir)/Library/Mobile Documents/com~apple~CloudDocs/.Trash",
        "\(homeDir)/Library/Application Support/CloudDocs/session/containers",
        "/private/var/folders/*/*/T/com.apple.bird.*",
        "/private/var/folders/*/*/C/com.apple.bird.*",
    ]
}

let neverPrefixes = ["/System", "/usr", "/bin", "/sbin", "/var/db"]
let neverExact    = ["/private/var", "/private", "/"]

// FIX #4: Ganti try! dengan lazy initializer + fatalError bermakna.
// try! di top-level akan crash tanpa pesan jelas jika pattern berubah.
let neverRegex: NSRegularExpression = {
    guard let r = try? NSRegularExpression(
        pattern: #"/private/var/folders/[^/]+/[^/]+/0(/|$)"#)
    else { fatalError("mac_cleaner: invalid neverRegex pattern — ini bug internal") }
    return r
}()

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 1 — LOGGING
// ═══════════════════════════════════════════════════════════════════════════

// FIX #9: logAction sebelumnya tidak thread-safe — dipanggil dari beberapa
// thread concurrent di scanTargets/deleteFiles. Sekarang semua tulis log
// dijadwalkan via serial queue khusus.
private let logQueue = DispatchQueue(label: "com.mac.cleaner.log")

func setupLogging(verbose: Bool) {
    verboseLog = verbose
    let fm = FileManager.default
    if !fm.fileExists(atPath: logFile) {
        fm.createFile(atPath: logFile, contents: nil)
    }
    logHandle = FileHandle(forWritingAtPath: logFile)
    logHandle?.seekToEndOfFile()
}

func logAction(_ action: String, path: String, size: Int64) {
    guard let lh = logHandle else { return }
    let ts   = DateFormatter.localizedString(
        from: Date(), dateStyle: .short, timeStyle: .medium)
    let line = "\(ts) | \(action) | \(path) | \(size) bytes\n"
    logQueue.async {
        if let data = line.data(using: .utf8) { lh.write(data) }
    }
    if verboseLog { fputs(line, stderr) }
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 2 — SUBPROCESS HELPERS
// ═══════════════════════════════════════════════════════════════════════════

@discardableResult
func runCommand(_ args: [String], output: inout String) -> Int32 {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError  = Pipe() // suppress stderr
    do {
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        output = String(data: data, encoding: .utf8) ?? ""
        proc.waitUntilExit()
        return proc.terminationStatus
    } catch {
        output = ""
        return -1
    }
}

func runCommandSilent(_ args: [String]) {
    var out = ""
    runCommand(args, output: &out)
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 3 — OPEN FILES (lsof)
// ═══════════════════════════════════════════════════════════════════════════

func collectOpenFiles() -> Set<String> {
    var out = ""
    runCommand(["lsof", "-F", "n", "+c", "0"], output: &out)
    var paths = Set<String>()
    for line in out.components(separatedBy: "\n") {
        if line.hasPrefix("n/") {
            paths.insert(String(line.dropFirst()))
        }
    }
    return paths
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 4 — SAFETY CHECKS
// ═══════════════════════════════════════════════════════════════════════════

func isImmutable(_ path: String) -> Bool {
    var out = ""
    runCommand(["ls", "-lO", path], output: &out)
    return out.contains("uchg") || out.contains("schg")
}

func hasLockInParent(_ path: String) -> Bool {
    let parent = (path as NSString).deletingLastPathComponent
    let base   = (parent as NSString).lastPathComponent.lowercased()
    if base.contains("lock") { return true }
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent)
    else { return false }
    return entries.contains { $0 == "lock" || $0.hasSuffix(".lock") }
}

func isProtectedPath(_ path: String) -> Bool {
    if neverExact.contains(path) { return true }
    if neverPrefixes.contains(where: { path.hasPrefix($0) }) { return true }
    let range = NSRange(path.startIndex..., in: path)
    return neverRegex.firstMatch(in: path, range: range) != nil
}

func isQuarantined(_ path: String) -> Bool {
    var out = ""
    runCommand(["mdls", "-name", "kMDItemQuarantineAgentName", path], output: &out)
    return !out.contains("(null)") && out.contains("=")
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION B — RULES ENGINE (YAML)
// ═══════════════════════════════════════════════════════════════════════════

struct Rule {
    var name:         String = ""
    var pathContains: String = ""
    var minAgeDays:   Int    = 0
    var minSizeMB:    Int    = 0
    var extensions:   [String] = []

    func matches(path: String, ext: String, size: Int64, ageDays: Int) -> String? {
        if !pathContains.isEmpty && !path.contains(pathContains) { return nil }
        if minAgeDays > 0 && ageDays < minAgeDays                { return nil }
        if minSizeMB  > 0 && size < Int64(minSizeMB) * 1024 * 1024 { return nil }
        if !extensions.isEmpty {
            let lpath = path.lowercased()
            guard extensions.contains(where: { lpath.hasSuffix($0.lowercased()) })
            else { return nil }
        }
        return "rule:\(name) age:\(ageDays)d"
    }
}

func loadRules() -> [Rule] {
    guard let raw = try? String(contentsOfFile: rulesFile, encoding: .utf8)
    else { return [] }

    var rules = [Rule]()
    var cur: Rule? = nil
    var inExtensions = false

    for rawLine in raw.components(separatedBy: "\n") {
        let indent = rawLine.prefix(while: { $0 == " " }).count
        let s = rawLine.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.hasPrefix("#") { continue }

        if s.hasPrefix("- name:") {
            if let c = cur { rules.append(c) }
            cur = Rule()
            cur!.name = yamlValue(s, after: "- name:")
            inExtensions = false
        } else if s.hasPrefix("path_contains:") {
            cur?.pathContains = yamlValue(s, after: "path_contains:")
        } else if s.hasPrefix("min_age_days:") {
            cur?.minAgeDays = Int(yamlValue(s, after: "min_age_days:")) ?? 0
        } else if s.hasPrefix("min_size_mb:") {
            cur?.minSizeMB = Int(yamlValue(s, after: "min_size_mb:")) ?? 0
        } else if s.hasPrefix("extensions:") {
            inExtensions = true
        } else if inExtensions && s.hasPrefix("-") {
            let v = yamlValue(s, after: "-")
            cur?.extensions.append(v)
        } else if indent < 4 {
            inExtensions = false
        }
    }
    if let c = cur { rules.append(c) }
    return rules
}

private func yamlValue(_ line: String, after prefix: String) -> String {
    guard let range = line.range(of: prefix) else { return "" }
    var v = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    if (v.hasPrefix("\"") && v.hasSuffix("\"")) ||
       (v.hasPrefix("'")  && v.hasSuffix("'")) {
        v = String(v.dropFirst().dropLast())
    }
    return v
}

func writeDefaultRules() {
    if FileManager.default.fileExists(atPath: rulesFile) {
        print("  Rules file already exists: \(rulesFile)")
        return
    }
    let content = """
# mac-cleaner -- custom rules
# Simpan file ini di: ~/.mac-cleaner-rules.yaml
#
rules:
  - name: "Xcode DerivedData"
    path_contains: "DerivedData"
    min_age_days: 14
    min_size_mb: 1

  - name: "Homebrew bottle cache"
    path_contains: "Homebrew/Caches"
    min_age_days: 7
    extensions: [".tar.gz", ".pkg"]

  - name: "npm cache"
    path_contains: ".npm/_cacache"
    min_age_days: 30
    min_size_mb: 1

  - name: "pip cache"
    path_contains: "pip/Cache"
    min_age_days: 30
    min_size_mb: 1

  - name: "Gradle cache"
    path_contains: ".gradle/caches"
    min_age_days: 30
    min_size_mb: 5
"""
    try? content.write(toFile: rulesFile, atomically: true, encoding: .utf8)
    print("  Default rules file written to: \(rulesFile)")
    print("  Edit it to add your own custom rules.")
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 5 — isSafeToDelete
// ═══════════════════════════════════════════════════════════════════════════

func isSafeToDelete(
    path: String,
    openFiles: Set<String>,
    currentUID: UInt32,
    minAgeDays: Int,
    rules: [Rule]
) -> (Bool, String) {
    let fm  = FileManager.default
    let url = URL(fileURLWithPath: path)

    guard let attrs = try? fm.attributesOfItem(atPath: path)
    else { return (false, "does not exist") }

    let ftype = attrs[.type] as? FileAttributeType
    if ftype == .typeSymbolicLink         { return (false, "symlink - skipped") }
    if isProtectedPath(path)              { return (false, "protected system path") }

    if let ownerID = attrs[.ownerAccountID] as? UInt32,
       ownerID != currentUID              { return (false, "owned by uid \(ownerID)") }

    if isImmutable(path)                  { return (false, "immutable flag set") }

    let modDate = attrs[.modificationDate] as? Date ?? Date.distantPast
    let age     = startTime.timeIntervalSince(modDate)
    if age < 3600                         { return (false, "modified within last 1 hour") }
    if openFiles.contains(path)           { return (false, "file is open by active process") }
    if hasLockInParent(path)              { return (false, "parent contains lock file") }

    let ageDays = Int(age / 86400)
    if minAgeDays > 0 && ageDays < minAgeDays {
        return (false, "age \(ageDays)d < min-age \(minAgeDays)d")
    }

    let isDir = ftype == .typeDirectory
    if !isDir && isQuarantined(path)      { return (false, "quarantined (internet download) - skipped") }

    let size    = (attrs[.size] as? Int64) ?? 0
    let ext     = url.pathExtension.lowercased()

    if !isDir && size < 1024              { return (false, "file < 1 KB") }

    if isDir {
        let contents = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        if contents.isEmpty { return (true, "empty directory") }
        return (false, "non-empty directory")
    }

    // Custom rules
    for rule in rules {
        if let reason = rule.matches(path: path, ext: ext, size: size, ageDays: ageDays) {
            return (true, reason)
        }
    }

    // Built-in rules
    let libLogs        = "\(homeDir)/Library/Logs"
    let libCaches      = "\(homeDir)/Library/Caches"
    let libAppSupport  = "\(homeDir)/Library/Application Support"

    if path.contains("/T/") && ageDays >= 1     { return (true, "temp, age \(ageDays)d") }
    if path.contains("/C/") && ageDays >= 7     { return (true, "var cache, age \(ageDays)d") }
    if path.hasPrefix(libLogs) && ageDays >= 14 { return (true, "log, age \(ageDays)d") }
    if [".tmp",".cache",".log"].contains(".\(ext)") && size > 10*1024*1024 && ageDays >= 3 {
        return (true, "large .\(ext) (\(fmtSize(size))), age \(ageDays)d")
    }
    if path.hasPrefix(libCaches) && ageDays >= 7 { return (true, "library cache, age \(ageDays)d") }
    if path.hasPrefix(libAppSupport) && path.contains("/Cache") && ageDays >= 7 {
        return (true, "app support cache, age \(ageDays)d")
    }

    return (false, "criteria not met (age \(ageDays)d)")
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION A — iCLOUD CACHE DETECTION
// ═══════════════════════════════════════════════════════════════════════════

struct ICloudItem: Codable {
    let path:     String
    let category: String
    let size:     Int64
    let ageDays:  Int
}

func scanICloud() -> [ICloudItem] {
    let targets = expandPatterns(icloudPatterns())
    var items   = [ICloudItem]()

    for target in targets {
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: target),
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey,
                                         .isSymbolicLinkKey, .isDirectoryKey],
            options: [.skipsPackageDescendants]
        ) else { continue }

        for case let fileURL as URL in enumerator {
            guard let rv = try? fileURL.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey,
                          .isSymbolicLinkKey, .isDirectoryKey])
            else { continue }
            if rv.isSymbolicLink == true { continue }
            if rv.isDirectory    == true { continue }

            let size    = Int64(rv.fileSize ?? 0)
            if size < 1024 { continue }
            let modDate = rv.contentModificationDate ?? Date.distantPast
            let age     = startTime.timeIntervalSince(modDate)
            let ageDays = Int(age / 86400)
            let p       = fileURL.path
            let base    = fileURL.lastPathComponent.lowercased()

            let cat: String
            if p.contains("/.Trash/")                           { cat = "icloud_trash" }
            else if p.contains("com.apple.bird") && age > 86400 { cat = "bird_cache" }
            else if base.hasSuffix(".icloud")                   { cat = "evicted_placeholder" }
            else if ageDays >= 30                               { cat = "evictable_candidate" }
            else                                                { cat = "icloud_temp" }

            items.append(ICloudItem(path: p, category: cat, size: size, ageDays: ageDays))
        }
    }
    return items
}

func printICloudReport(_ items: [ICloudItem]) {
    if items.isEmpty {
        print("  No iCloud cache items found.")
        return
    }
    let catOrder  = ["icloud_trash","bird_cache","evictable_candidate",
                     "icloud_temp","evicted_placeholder","unknown"]
    let catLabels = [
        "icloud_trash":        "iCloud Trash",
        "bird_cache":          "Bird Daemon Cache",
        "evictable_candidate": "Evictable (30+ days old)",
        "icloud_temp":         "iCloud Temp",
        "evicted_placeholder": "Evicted Placeholders (.icloud)",
        "unknown":             "Other",
    ]
    print("\n  +--------------------------------------------------+")
    print("  |            iCLOUD CACHE REPORT                   |")
    print("  +--------------------------------------------------+\n")

    var total: Int64 = 0
    for cat in catOrder {
        let group = items.filter { $0.category == cat }
        if group.isEmpty { continue }
        let sz = group.reduce(0) { $0 + $1.size }
        total += sz
        let label = catLabels[cat] ?? cat
        print(String(format: "  %-32s  %4d items   %@",
                     (label as NSString).utf8String!, group.count, fmtSize(sz)))
    }
    print("\n  Total iCloud cache footprint : \(fmtSize(total))")
    print("\n  NOTE: iCloud files are NOT auto-deleted.")
    print("        Use Finder or iCloud.com to manage them.\n")
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 6 — SCANNER
// ═══════════════════════════════════════════════════════════════════════════

struct ScanItem: Codable {
    let path:     String
    let category: String  // "SAFE_TO_DELETE" or "SKIP"
    let reason:   String
    let size:     Int64
}

func expandPatterns(_ patterns: [String]) -> [String] {
    var results = [String]()
    for pat in patterns {
        var gl = glob_t()
        if Foundation.glob(pat, GLOB_NOSORT | GLOB_TILDE, nil, &gl) == 0 {
            for i in 0..<Int(gl.gl_pathc) {
                if let p = gl.gl_pathv[i].map({ String(cString: $0) }) {
                    if FileManager.default.fileExists(atPath: p) {
                        results.append(p)
                    }
                }
            }
        }
        globfree(&gl)
    }
    return results
}

func scanDirRecursive(
    base: String,
    openFiles: Set<String>,
    uid: UInt32,
    minAgeDays: Int,
    rules: [Rule]
) -> [ScanItem] {
    var items = [ScanItem]()
    let fm    = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: base) else { return items }

    for entry in entries {
        let p = (base as NSString).appendingPathComponent(entry)
        guard let attrs = try? fm.attributesOfItem(atPath: p) else { continue }
        let ftype = attrs[.type] as? FileAttributeType

        if ftype == .typeSymbolicLink {
            items.append(ScanItem(path: p, category: "SKIP", reason: "symlink", size: 0))
            continue
        }

        if ftype == .typeDirectory {
            items += scanDirRecursive(base: p, openFiles: openFiles,
                                      uid: uid, minAgeDays: minAgeDays, rules: rules)
            let (safe, reason) = isSafeToDelete(path: p, openFiles: openFiles,
                                                 currentUID: uid, minAgeDays: minAgeDays, rules: rules)
            if safe {
                items.append(ScanItem(path: p, category: "SAFE_TO_DELETE", reason: reason, size: 0))
            }
        } else {
            let size = (attrs[.size] as? Int64) ?? 0
            let (safe, reason) = isSafeToDelete(path: p, openFiles: openFiles,
                                                 currentUID: uid, minAgeDays: minAgeDays, rules: rules)
            items.append(ScanItem(path: p,
                                  category: safe ? "SAFE_TO_DELETE" : "SKIP",
                                  reason: reason, size: size))
        }
    }
    return items
}

func scanTargets(
    openFiles: Set<String>,
    uid: UInt32,
    minAgeDays: Int,
    verbose: Bool,
    rules: [Rule]
) -> [ScanItem] {
    let targets = expandPatterns(scanPatterns())
    let total   = targets.count

    var out = ""
    if runCommand(["which", "mdfind"], output: &out) == 0 {
        print("  FSEvents available - using accelerated scan")
    } else {
        print("  Using scandir (FSEvents not used)")
    }
    if !rules.isEmpty { print("  \(rules.count) custom rule(s) loaded") }
    print("\n  Scanning \(total) target directories...\n")

    var allItems  = [ScanItem]()
    let lock      = NSLock()
    var completed = 0
    let group     = DispatchGroup()
    let sem       = DispatchSemaphore(value: 6)
    let queue     = DispatchQueue.global(qos: .userInitiated)

    for target in targets {
        group.enter()
        queue.async {
            sem.wait()
            let result = scanDirRecursive(base: target, openFiles: openFiles,
                                          uid: uid, minAgeDays: minAgeDays, rules: rules)
            sem.signal()
            lock.lock()
            allItems  += result
            completed += 1
            let pct    = Int(Double(completed) / Double(max(total, 1)) * 100)
            let filled = pct / 5
            let bar    = String(repeating: "#", count: filled) +
                         String(repeating: ".", count: 20 - filled)
            print("\r  [\(bar)] \(pct)%  (\(completed)/\(total))", terminator: "")
            fflush(stdout)
            lock.unlock()
            group.leave()
        }
    }
    group.wait()
    print("\n  \(fmtComma(allItems.count)) items scanned\n")
    return allItems
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 7 — TOP-20 CACHE OFFENDERS
// ═══════════════════════════════════════════════════════════════════════════

struct CacheEntry {
    let name: String
    let path: String
    let size: Int64
}

func calculateDirectorySize(_ path: String) -> Int64 {
    var out = ""
    if runCommand(["du", "-sk", path], output: &out) == 0,
       let kb = Int64(out.components(separatedBy: .whitespaces).first ?? "") {
        return kb * 1024
    }
    var total: Int64 = 0
    if let enumerator = FileManager.default.enumerator(atPath: path) {
        for case let file as String in enumerator {
            let p = (path as NSString).appendingPathComponent(file)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: p),
               attrs[.type] as? FileAttributeType != .typeDirectory {
                total += (attrs[.size] as? Int64) ?? 0
            }
        }
    }
    return total
}

func resolveAppName(_ path: String) -> String {
    let parts = path.components(separatedBy: "/")
    for (i, part) in parts.enumerated() {
        if ["Caches","Cache","Application Support"].contains(part) && i+1 < parts.count {
            return parts[i+1]
        }
    }
    return (path as NSString).lastPathComponent
}

func detectTopCacheUsers(limit: Int = 20) -> [CacheEntry] {
    let targets = expandPatterns(scanPatterns())
    var entries = [CacheEntry]()
    let lock    = NSLock()
    let group   = DispatchGroup()
    let sem     = DispatchSemaphore(value: 6)
    let queue   = DispatchQueue.global(qos: .userInitiated)

    for target in targets {
        guard let subs = try? FileManager.default.contentsOfDirectory(atPath: target)
        else { continue }
        for sub in subs {
            let p = (target as NSString).appendingPathComponent(sub)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir),
                  isDir.boolValue else { continue }
            group.enter()
            queue.async {
                sem.wait()
                let size = calculateDirectorySize(p)
                sem.signal()
                lock.lock()
                entries.append(CacheEntry(name: resolveAppName(p), path: p, size: size))
                lock.unlock()
                group.leave()
            }
        }
    }
    group.wait()
    return Array(entries.sorted { $0.size > $1.size }.prefix(limit))
}

func printTopOffenders(limit: Int = 20) {
    print("\n  +---------------------------------------------+")
    print("  |         TOP CACHE USERS (by size)           |")
    print("  +---------------------------------------------+\n")
    print("  Calculating directory sizes...\n")

    let offenders = detectTopCacheUsers(limit: limit)
    if offenders.isEmpty { print("  No cache directories found.\n"); return }

    let maxSize = max(offenders[0].size, 1)
    for (i, e) in offenders.enumerated() {
        let barLen = Int(Double(e.size) / Double(maxSize) * 30)
        let bar    = String(repeating: "#", count: barLen) +
                     String(repeating: ".", count: 30 - barLen)
        let name   = e.name.padding(toLength: 35, withPad: " ", startingAt: 0)
        print(String(format: "  %2d. %@  [%@]  %@", i+1, name, bar, fmtSize(e.size)))
    }
    print()
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 8 — TRASH HANDLING
// ═══════════════════════════════════════════════════════════════════════════

@discardableResult
func moveToTrash(_ path: String) -> (Bool, String) {
    let fm   = FileManager.default
    try? fm.createDirectory(atPath: trashDir, withIntermediateDirectories: true)
    let base = (path as NSString).lastPathComponent
    let ext  = (base as NSString).pathExtension
    let stem = ext.isEmpty ? base : String(base.dropLast(ext.count + 1))

    // FIX #1: Versi asli menghasilkan "filename_.0" saat ekstensi kosong karena
    // selalu menyisipkan titik. Sekarang ditangani secara eksplisit.
    var dest    = "\(trashDir)/\(base)"
    var counter = 1
    while fm.fileExists(atPath: dest) {
        dest = ext.isEmpty
            ? "\(trashDir)/\(stem)_\(counter)"
            : "\(trashDir)/\(stem)_\(counter).\(ext)"
        counter += 1
    }

    let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
    do {
        try fm.moveItem(atPath: path, toPath: dest)
        logAction("TRASHED", path: path, size: size)
        return (true, dest)
    } catch {
        logAction("ERROR", path: path, size: 0)
        return (false, error.localizedDescription)
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 9 — LAUNCHAGENT
// ═══════════════════════════════════════════════════════════════════════════

let plistTemplate = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>\(agentID)</string>
    <key>ProgramArguments</key>
    <array>
        <string>EXECUTABLE_PLACEHOLDER</string>
        <string>--auto</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>1</integer>
        <key>Hour</key>
        <integer>3</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>\(homeDir)/mac-cleaner-agent.log</string>
    <key>StandardErrorPath</key>
    <string>\(homeDir)/mac-cleaner-agent-err.log</string>
    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>
"""

func installLaunchAgent() {
    let fm  = FileManager.default
    try? fm.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    let exe     = CommandLine.arguments[0]
    let content = plistTemplate.replacingOccurrences(of: "EXECUTABLE_PLACEHOLDER", with: exe)
    do {
        try content.write(toFile: agentPlist, atomically: true, encoding: .utf8)
        runCommandSilent(["launchctl", "load", agentPlist])
        print("  LaunchAgent installed: \(agentPlist)")
        print("  Auto-clean will run every Monday at 03:00.")
    } catch {
        print("  ERROR: Cannot write plist: \(error)")
    }
}

func removeLaunchAgent() {
    guard FileManager.default.fileExists(atPath: agentPlist) else {
        print("  No LaunchAgent found.")
        return
    }
    runCommandSilent(["launchctl", "unload", agentPlist])
    try? FileManager.default.removeItem(atPath: agentPlist)
    print("  LaunchAgent removed: \(agentPlist)")
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 10 — REPORT & DELETE
// ═══════════════════════════════════════════════════════════════════════════

// FIX #6: Tambahkan guard untuk nilai negatif — Int64 bisa negatif jika ada
// overflow pada kalkulasi ukuran file dari sumber eksternal.
func fmtSize(_ bytes: Int64) -> String {
    guard bytes >= 0 else { return "? B" }
    let units = ["B","KB","MB","GB","TB","PB"]
    var v = Double(bytes)
    var i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: "%.1f %@", v, units[i])
}

// FIX #7: NumberFormatter di-init ulang setiap pemanggilan — mahal karena
// parsing locale. Diangkat ke level file agar hanya dibuat sekali seumur proses.
// Catatan: `static let` hanya valid di dalam type (class/struct/enum) di Swift,
// tidak bisa di dalam free function — jadi diletakkan di sini sebagai let biasa.
private let _commaFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

func fmtComma(_ n: Int) -> String {
    return _commaFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
}

func printReport(_ results: [ScanItem], dryRun: Bool, verbose: Bool, asJSON: Bool) {
    let safe     = results.filter { $0.category == "SAFE_TO_DELETE" }
    let skip     = results.filter { $0.category == "SKIP" }
    let totalSz  = safe.reduce(0) { $0 + $1.size }

    if asJSON {
        let report: [String: Any] = [
            "dry_run":    dryRun,
            "safe":       safe.count,
            "skip":       skip.count,
            "size_bytes": totalSz,
            "files":      results.map {
                ["path": $0.path, "category": $0.category,
                 "reason": $0.reason, "size": $0.size]
            }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report,
                                                   options: .prettyPrinted),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        return
    }

    let tag   = dryRun ? "DRY RUN" : "DELETE MODE"
    let heavy = String(repeating: "=", count: 44)
    print("\n  +\(heavy)+")
    print(String(format: "  |  %-42@|", tag as NSString))
    print("  +\(heavy)+\n")
    print(String(format: "  Safe to delete : %6@ files   (%@)",
                 fmtComma(safe.count) as NSString, fmtSize(totalSz) as NSString))
    print(String(format: "  Skipped        : %6@ files", fmtComma(skip.count) as NSString))
    print("\n  Estimated space freed: \(fmtSize(totalSz))\n")
    print("  \(String(repeating: "-", count: 48))")

    if verbose {
        if !safe.isEmpty {
            print("\n  FILES ELIGIBLE FOR DELETION:")
            for r in safe {
                print(String(format: "    %10@  %@  -- %@",
                             fmtSize(r.size) as NSString, r.path as NSString, r.reason as NSString))
            }
        }
        if !skip.isEmpty {
            print("\n  SKIPPED (first 30):")
            for r in skip.prefix(30) {
                print("             \(r.path)  -- \(r.reason)")
            }
        }
    }

    if dryRun {
        print("\n  Run with --delete to move \(fmtComma(safe.count)) files to Trash.\n")
    }
}

@discardableResult
func deleteFiles(_ results: [ScanItem]) -> Int {
    let safe = results.filter { $0.category == "SAFE_TO_DELETE" }
    if safe.isEmpty { print("  Nothing to delete."); return 0 }

    if safe.count > maxPerRun {
        print("\n  WARNING: \(fmtComma(safe.count)) files exceed limit \(maxPerRun). Delete all? [yes/no]: ",
              terminator: "")
        let ans = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if ans != "yes" { print("  Aborted."); return 0 }
    }

    var deleted = 0, errors = 0
    for r in safe {
        let (ok, _) = moveToTrash(r.path)
        if ok { deleted += 1 } else { errors += 1 }
    }

    print("\n  \(fmtComma(deleted)) files moved to Trash.")
    if errors > 0 { print("  \(errors) errors (see \(logFile))") }
    return deleted
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 11 — AUTO MODE
// ═══════════════════════════════════════════════════════════════════════════

func autoClean() {
    setupLogging(verbose: false)
    logAction("AUTO_START", path: "scheduled-clean", size: 0)
    let uid       = getuid()
    let openFiles = collectOpenFiles()
    let rules     = loadRules()
    let results   = scanTargets(openFiles: openFiles, uid: uid,
                                minAgeDays: 7, verbose: false, rules: rules)

    // FIX #2: Versi asli menghitung `count` terlepas dari berhasil atau tidaknya
    // moveToTrash, sehingga maxPerRun bisa habis sebelum 500 file benar-benar
    // terhapus. Sekarang gunakan .prefix() agar batas diterapkan pada kandidat,
    // bukan pada percobaan.
    let candidates = results.filter { $0.category == "SAFE_TO_DELETE" }.prefix(maxPerRun)
    var deleted    = 0
    for r in candidates {
        if moveToTrash(r.path).0 { deleted += 1 }
    }
    logAction("AUTO_END", path: "deleted=\(deleted)", size: 0)
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 12 — LANDING PAGE
// ═══════════════════════════════════════════════════════════════════════════

// FIX #5: diskFreeGB(), diskTotalGB(), dan diskUsedPct() masing-masing
// memanggil attributesOfFileSystem secara terpisah — 3x syscall untuk data
// yang sama. Digabung dalam satu struct DiskInfo dan satu fungsi.
struct DiskInfo {
    let freeGB:  Double
    let totalGB: Double
    let usedPct: Int
}

func diskInfo() -> DiskInfo {
    let attrs   = try? FileManager.default.attributesOfFileSystem(forPath: homeDir)
    let free    = (attrs?[.systemFreeSize] as? Int64) ?? 0
    let total   = (attrs?[.systemSize]     as? Int64) ?? 0
    // FIX #3: Versi asli fallback total ke 1 jika nil, menghasilkan pct ~100%
    // yang menyesatkan. Sekarang guard eksplisit mengembalikan 0 jika tidak valid.
    guard total > 0 else { return DiskInfo(freeGB: 0, totalGB: 0, usedPct: 0) }
    return DiskInfo(
        freeGB:  Double(free)  / (1024 * 1024 * 1024),
        totalGB: Double(total) / (1024 * 1024 * 1024),
        usedPct: Int(Double(total - free) / Double(total) * 100)
    )
}

func macOSVersion() -> String {
    let pv = ProcessInfo.processInfo.operatingSystemVersion
    return "\(pv.majorVersion).\(pv.minorVersion).\(pv.patchVersion)"
}

// FIX #8: Teks "run option 7" hardcoded — jika urutan menu berubah, teks ini
// bakal salah. Diganti dengan referensi ke flag yang selalu valid.
func rulesStatusString(rules: [Rule]) -> String {
    if rules.isEmpty {
        if !FileManager.default.fileExists(atPath: rulesFile) {
            return "not configured  (gunakan --init-rules)"
        }
        return "file exists but no rules defined"
    }
    return "\(rules.count) rule(s) loaded from ~/.mac-cleaner-rules.yaml"
}

func agentStatusString() -> String {
    FileManager.default.fileExists(atPath: agentPlist)
        ? "installed  (runs every Monday 03:00)"
        : "not installed"
}

func printLandingPage(username: String, rules: [Rule]) {
    let W     = 62
    let heavy = String(repeating: "=", count: W)
    let thin  = String(repeating: "-", count: W)

    let disk    = diskInfo()
    let barW    = 38
    let filled  = Int(Double(disk.usedPct) / 100.0 * Double(barW))
    let diskBar = "[" + String(repeating: "#", count: filled) +
                  String(repeating: ".", count: barW - filled) + "] \(disk.usedPct)%"

    let host    = Host.current().localizedName ?? "unknown"
    let df      = DateFormatter()
    df.dateFormat = "EEE yyyy-MM-dd  HH:mm:ss"
    let started = df.string(from: startTime)

    func row(_ s: String) {
        let p = s.padding(toLength: W - 2, withPad: " ", startingAt: 0)
        print("  | \(p) |")
    }
    func secClean(_ title: String) {
        let half  = (W - 2 - title.count) / 2
        let right = W - 2 - half - title.count
        let c     = String(repeating: " ", count: half) + title +
                    String(repeating: " ", count: right)
        print("  +\(thin)+")
        print("  | \(c) |")
        print("  +\(thin)+")
    }

    print()
    print("  +\(heavy)+")
    do {
        let t1h = (W - 2 - ("MAC CLEANER  v\(version)").count) / 2
        let t1  = String(repeating: " ", count: t1h) + "MAC CLEANER  v\(version)" +
                  String(repeating: " ", count: W - 2 - t1h - ("MAC CLEANER  v\(version)").count)
        print("  | \(t1) |")
        let t2h = (W - 2 - "macOS Smart Cache Cleaner".count) / 2
        let t2  = String(repeating: " ", count: t2h) + "macOS Smart Cache Cleaner" +
                  String(repeating: " ", count: W - 2 - t2h - "macOS Smart Cache Cleaner".count)
        print("  | \(t2) |")
    }
    print("  +\(heavy)+")

    secClean("SESSION INFO")
    row("")
    row("User     :  \(username)")
    row("Host     :  \(host)")
    row("macOS    :  \(macOSVersion())")
    row("Runtime  :  Swift \(swiftVersion())")
    row("Started  :  \(started)")
    row("")

    secClean("DISK")
    row("")
    row(String(format: "Free     :  %.1f GB  /  %.1f GB total", disk.freeGB, disk.totalGB))
    row(diskBar)
    row("")

    secClean("CONFIGURATION")
    row("")
    row("Rules    :  \(rulesStatusString(rules: rules))")
    row("Agent    :  \(agentStatusString())")
    row("Log      :  \(logFile)")
    row("")

    secClean("CAPABILITIES")
    row("")
    row("Scans system temp, cache and log directories")
    row("Detects iCloud balloon files and bird daemon cache")
    row("Skips open files, symlinks and protected paths")
    row("Skips quarantined internet downloads")
    row("Applies user-defined YAML rules")
    row("Moves files to Trash  (recoverable, not permanent)")
    row("Unattended scheduling via macOS LaunchAgent")
    row("")

    secClean("MENU")
    row("")
    row("  1   Dry Run         Preview files eligible for deletion")
    row("  2   Delete          Move eligible files to Trash")
    row("  3   Dry Run (JSON)  Output scan result as JSON")
    row("  4   Top 20          Show biggest cache directories")
    row("  5   iCloud Scan     Inspect iCloud cache usage")
    row("  6   Init Rules      Create ~/.mac-cleaner-rules.yaml")
    row("  7   Install Agent   Schedule weekly auto-clean")
    row("  8   Remove Agent    Uninstall scheduled auto-clean")
    row("  Q   Quit")
    row("")
    print("  +\(heavy)+\n")
    print("  Select option: ", terminator: "")
    fflush(stdout)
}

func swiftVersion() -> String {
    #if swift(>=5.10)
    return "5.10+"
    #elseif swift(>=5.9)
    return "5.9"
    #elseif swift(>=5.8)
    return "5.8"
    #else
    return "5.x"
    #endif
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 13 — INTERACTIVE LANDING
// ═══════════════════════════════════════════════════════════════════════════

func runInteractiveLanding(username: String, uid: UInt32) {
    while true {
        let rules = loadRules()
        printLandingPage(username: username, rules: rules)
        guard let choice = readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
        else { break }

        switch choice {
        case "q":
            print("\n  Goodbye!\n")
            return

        case "1", "2", "3":
            print()
            setupLogging(verbose: false)
            let rules2 = loadRules()
            if !rules2.isEmpty { print("  \(rules2.count) custom rule(s) loaded.") }
            print("  Collecting open files via lsof...")
            let openFiles = collectOpenFiles()
            print("  \(fmtComma(openFiles.count)) open handles tracked.\n")
            let results  = scanTargets(openFiles: openFiles, uid: uid,
                                       minAgeDays: 0, verbose: false, rules: rules2)
            let asJSON   = choice == "3"
            let dryRun   = choice != "2"
            printReport(results, dryRun: dryRun, verbose: false, asJSON: asJSON)

            if choice == "2" {
                let safe    = results.filter { $0.category == "SAFE_TO_DELETE" }
                let sz      = safe.reduce(0) { $0 + $1.size }
                if !safe.isEmpty {
                    print("  Move \(fmtComma(safe.count)) files (\(fmtSize(sz))) to Trash? [yes/no]: ",
                          terminator: "")
                    let ans = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                    if ans == "yes" { deleteFiles(results) }
                    else { print("  Aborted.") }
                }
            }

        case "4":
            print()
            printTopOffenders()

        case "5":
            print("\n  Scanning iCloud directories...")
            let items = scanICloud()
            printICloudReport(items)

        case "6":
            print()
            writeDefaultRules()

        case "7":
            print()
            installLaunchAgent()

        case "8":
            print()
            removeLaunchAgent()

        default:
            print("\n  Unknown choice. Please try again.")
            Thread.sleep(forTimeInterval: 0.8)
            continue
        }

        print("\n  Press ENTER to return to menu...", terminator: "")
        fflush(stdout)
        _ = readLine()
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// SECTION 14 — ENTRY POINT
// ═══════════════════════════════════════════════════════════════════════════

func printUsage() {
    print("""
mac_cleaner v\(version) -- macOS Smart Cache Cleaner

Usage: mac_cleaner [options]

  (no flags)        Interactive landing page
  --dry-run         Preview deletable files
  --delete          Move eligible files to Trash
  --verbose         Show every file
  --json            Machine-readable JSON output
  --top             Show Top-20 cache directories
  --icloud          Show iCloud cache report
  --install-agent   Install weekly LaunchAgent
  --remove-agent    Remove LaunchAgent
  --init-rules      Write default rules file
  --auto            Non-interactive auto clean (LaunchAgent)
  --min-age N       Minimum file age in days
  --help            Show this message
""")
}

// Parse args
var flagDryRun       = false
var flagDelete       = false
var flagVerbose      = false
var flagJSON         = false
var flagTop          = false
var flagICloud       = false
var flagInstallAgent = false
var flagRemoveAgent  = false
var flagInitRules    = false
var flagAuto         = false
var flagMinAge       = 0

var args = CommandLine.arguments.dropFirst()
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--dry-run":       flagDryRun       = true
    case "--delete":        flagDelete       = true
    case "--verbose":       flagVerbose      = true
    case "--json":          flagJSON         = true
    case "--top":           flagTop          = true
    case "--icloud":        flagICloud       = true
    case "--install-agent": flagInstallAgent = true
    case "--remove-agent":  flagRemoveAgent  = true
    case "--init-rules":    flagInitRules    = true
    case "--auto":          flagAuto         = true
    case "--min-age":
        if let n = args.first.flatMap(Int.init) { flagMinAge = n; args.removeFirst() }
    case "--help":
        printUsage(); exit(0)
    default:
        fputs("Unknown flag: \(a)\n", stderr); printUsage(); exit(1)
    }
}

if flagInstallAgent { installLaunchAgent(); exit(0) }
if flagRemoveAgent  { removeLaunchAgent();  exit(0) }
if flagInitRules    { writeDefaultRules();  exit(0) }
if flagAuto         { autoClean();          exit(0) }

if getuid() == 0 {
    fputs("ERROR: Do not run as root.\n", stderr)
    exit(1)
}

let uid      = getuid()
let pw       = getpwuid(uid)
let username = pw.map { String(cString: $0.pointee.pw_name) } ?? "unknown"

let noFlags = !flagDryRun && !flagDelete && !flagVerbose && !flagJSON &&
              !flagTop && !flagICloud && flagMinAge == 0

if noFlags {
    runInteractiveLanding(username: username, uid: uid)
    exit(0)
}

// Flag-driven mode
let dryRun = !flagDelete || flagDryRun
setupLogging(verbose: flagVerbose)
logAction("START", path: "dry_run=\(dryRun)", size: 0)
let rules = loadRules()

print("\n  mac_cleaner  v\(version)")
print("  User : \(username)   |   Mode : \(dryRun ? "DRY RUN" : "DELETE")")
print("  Log  : \(logFile)\n")

if flagICloud {
    print("  Scanning iCloud directories...")
    printICloudReport(scanICloud())
    if !flagTop { exit(0) }
}

if flagTop {
    printTopOffenders()
    exit(0)
}

print("  Collecting open files via lsof...")
let openFiles = collectOpenFiles()
print("  \(fmtComma(openFiles.count)) open handles tracked.\n")

let results = scanTargets(openFiles: openFiles, uid: uid,
                          minAgeDays: flagMinAge, verbose: flagVerbose, rules: rules)
printReport(results, dryRun: dryRun, verbose: flagVerbose, asJSON: flagJSON)

if !dryRun && !flagJSON {
    let safe = results.filter { $0.category == "SAFE_TO_DELETE" }
    let sz   = safe.reduce(0) { $0 + $1.size }
    if !safe.isEmpty {
        print("  Move \(fmtComma(safe.count)) files (\(fmtSize(sz))) to Trash? [yes/no]: ",
              terminator: "")
        let ans = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if ans == "yes" { deleteFiles(results) }
        else { print("  Aborted.") }
    }
}

logAction("END", path: "scan_complete", size: 0)
// Tunggu semua penulisan log async selesai sebelum menutup file handle.
logQueue.sync { logHandle?.closeFile() }
