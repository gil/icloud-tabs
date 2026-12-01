// Lists Safari iCloud Tabs from a private, read-only copy of CloudTabs.db.
// Safety: the real database is never opened, only copied. Nothing touches Safari's tabs or windows.
// The only action on Safari is launching it hidden for --refresh and quitting that same hidden instance afterwards.
import AppKit
import Foundation
import SQLite3

let safariDataDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: "Library/Containers/com.apple.Safari/Data/Library/Safari")
let safariBundleIdentifier = "com.apple.Safari"
let databaseFileName = "CloudTabs.db"
let databaseFileSuffixes = ["", "-wal", "-shm"]
let refreshTimeoutSeconds = 30
let settlePolls = 3
let disclaimedEnvironmentKey = "ICLOUD_TABS_DISCLAIMED"
let fullDiskAccessSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"

// Private libsystem API, also used by Chromium and LLDB. Makes the child its own "responsible process",
// so macOS checks this binary's Full Disk Access instead of the terminal's.
@_silgen_name("responsibility_spawnattrs_setdisclaim")
func responsibility_spawnattrs_setdisclaim(_ attributes: UnsafeMutablePointer<posix_spawnattr_t?>, _ disclaim: Int32) -> Int32

enum OutputFormat: String {
    case tsv, urls, json
}

struct Options {
    var refresh = false
    var keepSafari = false
    var format = OutputFormat.tsv
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func usage() -> String {
    """
    Usage: icloud-tabs [--refresh [--keep-safari]] [--format tsv|urls|json] [--json]
      --refresh      if Safari is not running, launch it hidden so it pulls fresh tabs, read, then quit it
      --keep-safari  with --refresh, leave the Safari it launched running
      --format       tsv (device, title, url) is the default; urls prints only URLs; json prints an array of tabs
      --json         same as --format json
    """
}

func parseOptions(_ arguments: [String]) -> Options? {
    var options = Options()
    var remaining = arguments[...]
    while let argument = remaining.popFirst() {
        switch argument {
        case "--json":
            options.format = .json
        case "--refresh":
            options.refresh = true
        case "--keep-safari":
            options.keepSafari = true
        case "--format":
            guard let value = remaining.popFirst(), let format = OutputFormat(rawValue: value) else { return nil }
            options.format = format
        default:
            return nil
        }
    }
    return options
}

func relaunchAsOwnResponsibleProcess() -> Never {
    var attributes: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    guard responsibility_spawnattrs_setdisclaim(&attributes, 1) == 0 else {
        printError("Could not detach from the terminal's permissions.")
        exit(1)
    }

    guard let executablePath = Bundle.main.executablePath else {
        printError("Could not find this program's own path.")
        exit(1)
    }
    var environment = ProcessInfo.processInfo.environment
    environment[disclaimedEnvironmentKey] = "1"

    let argv = CommandLine.arguments.map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        argv.forEach { free($0) }
        envp.forEach { free($0) }
    }

    var childPid = pid_t()
    let spawnResult = posix_spawn(&childPid, executablePath, nil, &attributes, argv, envp)
    guard spawnResult == 0 else {
        printError("Could not start: \(String(cString: strerror(spawnResult)))")
        exit(1)
    }

    var status: Int32 = 0
    while waitpid(childPid, &status, 0) == -1 && errno == EINTR {}
    let signal = status & 0x7f
    exit(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
}

@discardableResult
func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return (-1, "")
    }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: output, as: UTF8.self))
}

func runningSafari() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: safariBundleIdentifier).first
}

// Quits only the instance this tool launched, and only while it is still hidden in the background.
// If the user brought it forward in the meantime, it is theirs now and stays open.
func quitSafariIfStillOurs(launchedPid: pid_t) {
    // A fresh instance, because a command-line tool has no run loop to keep NSRunningApplication's properties current.
    guard let safari = NSRunningApplication(processIdentifier: launchedPid),
          safari.bundleIdentifier == safariBundleIdentifier else { return }
    guard safari.isHidden && !safari.isActive else {
        printError("Leaving Safari open because it is in use.")
        return
    }
    safari.terminate()
}

func countOccurrences(of needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

// A fetch that finds nothing new writes nothing to the database, so Safari's log is the only reliable "done" signal.
func waitForSafariSync(since startedAt: String) -> Bool {
    var previousState = ""
    var stablePolls = 0
    for _ in 0..<refreshTimeoutSeconds {
        sleep(1)
        let log = run("/usr/bin/log", [
            "show", "--start", startedAt, "--style", "compact",
            "--predicate", "process == \"Safari\" AND category == \"CloudTabs\"",
        ]).output
        let fetches = countOccurrences(of: "Fetching data from CloudKit", in: log)
        let completions = countOccurrences(of: "devices and close requests were updated from CloudKit", in: log)
        let state = "\(fetches)/\(completions)"
        stablePolls = completions > 0 && fetches == completions && state == previousState ? stablePolls + 1 : 0
        previousState = state
        if stablePolls >= settlePolls { return true }
    }
    return false
}

func launchHiddenSafari() -> pid_t? {
    // -g: don't bring to front, -j: launch hidden. Neither closes or changes tabs.
    run("/usr/bin/open", ["-g", "-j", "-a", "Safari"])
    return runningSafari()?.processIdentifier
}

struct CloudTab: Encodable {
    let device: String
    let title: String
    let url: String
}

func readCloudTabs(from databaseURL: URL) throws -> [CloudTab] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        defer { sqlite3_close(database) }
        throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
    }
    defer { sqlite3_close(database) }

    let query = """
        SELECT COALESCE(d.device_name, t.device_uuid), COALESCE(t.title, ''), t.url
        FROM cloud_tabs t
        LEFT JOIN cloud_tab_devices d ON d.device_uuid = t.device_uuid
        ORDER BY d.device_name, t.position
        """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
        throw NSError(domain: "sqlite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
    }
    defer { sqlite3_finalize(statement) }

    func column(_ index: Int32) -> String {
        sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
    }
    var tabs: [CloudTab] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        tabs.append(CloudTab(device: column(0), title: column(1), url: column(2)))
    }
    return tabs
}

func singleLine(_ text: String) -> String {
    text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
}

func main() -> Int32 {
    guard let options = parseOptions(Array(CommandLine.arguments.dropFirst())) else {
        printError(usage())
        return 1
    }

    guard (try? FileManager.default.contentsOfDirectory(atPath: safariDataDirectory.path)) != nil else {
        printError("No access to \(safariDataDirectory.path).")
        printError("Give Full Disk Access to \(Bundle.main.executablePath ?? "this program") in System Settings > Privacy & Security.")
        let isInteractive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        if isInteractive {
            printError("Opening Full Disk Access settings. Turn on icloud-tabs, then run it again.")
            run("/usr/bin/open", [fullDiskAccessSettingsURL])
        }
        return 1
    }

    var launchedSafariPid: pid_t?
    defer {
        if let launchedSafariPid, !options.keepSafari { quitSafariIfStillOurs(launchedPid: launchedSafariPid) }
    }
    if options.refresh {
        if runningSafari() != nil {
            printError("Safari is already running and syncs on its own. Skipping refresh.")
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let startedAt = formatter.string(from: Date())
            launchedSafariPid = launchHiddenSafari()
            if !waitForSafariSync(since: startedAt) {
                printError("Note: Safari did not finish an iCloud fetch within \(refreshTimeoutSeconds)s. Showing the last synced tabs.")
            }
        }
    }

    let copyDirectory = FileManager.default.temporaryDirectory.appending(path: "icloud-tabs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: copyDirectory) }

    let tabs: [CloudTab]
    do {
        try FileManager.default.createDirectory(at: copyDirectory, withIntermediateDirectories: false)
        for suffix in databaseFileSuffixes {
            let source = safariDataDirectory.appending(path: databaseFileName + suffix)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: copyDirectory.appending(path: databaseFileName + suffix))
            }
        }
        tabs = try readCloudTabs(from: copyDirectory.appending(path: databaseFileName))
    } catch {
        printError("Could not read iCloud Tabs: \(error.localizedDescription)")
        return 1
    }

    switch options.format {
    case .tsv:
        tabs.forEach { print("\(singleLine($0.device))\t\(singleLine($0.title))\t\($0.url)") }
    case .urls:
        tabs.forEach { print($0.url) }
    case .json:
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let json = try? encoder.encode(tabs) else {
            printError("Could not encode tabs as JSON.")
            return 1
        }
        print(String(decoding: json, as: UTF8.self))
    }
    return 0
}

if CommandLine.arguments.dropFirst().contains(where: { $0 == "-h" || $0 == "--help" }) {
    print(usage())
    exit(0)
}
if ProcessInfo.processInfo.environment[disclaimedEnvironmentKey] != "1" {
    relaunchAsOwnResponsibleProcess()
}
exit(main())
