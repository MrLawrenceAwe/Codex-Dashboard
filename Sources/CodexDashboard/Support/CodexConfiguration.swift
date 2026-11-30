import AppKit
import Foundation

enum CodexConfiguration {
    static let bundleIdentifier = "com.openai.codex"
    static let codexApplicationURL = URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
    static let codexExecutableURL = codexApplicationURL
        .appendingPathComponent("Contents/Resources/codex-cli/bin/codex")
    static let devToolsAddress = "127.0.0.1"
    // Reuse the port of an already-running Codex renderer so restarting only the
    // dashboard does not orphan its connection. New Codex launches still receive
    // a random high port because DevTools does not authenticate loopback clients.
    private static let devToolsPortStorage = DevToolsPortStorage(
        port: runningCodexDevToolsPort() ?? randomDevToolsPort()
    )

    static var devToolsPort: Int {
        devToolsPortStorage.port
    }

    static var launchArguments: [String] {
        debugArguments(port: devToolsPort)
    }

    static func debugArguments(port: Int) -> [String] {
        ["--remote-debugging-address=\(devToolsAddress)",
         "--remote-debugging-port=\(port)",
         "--remote-allow-origins=http://localhost"]
    }

    // A port that worked for a prior Codex process is not necessarily free once
    // that process has exited. Rotate it for each launch; the runtime retries a
    // failed renderer startup once with another port.
    static func selectFreshDevToolsPortForLaunch() {
        devToolsPortStorage.selectFreshPort(using: randomDevToolsPort)
    }

    static let codexDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex", isDirectory: true)

    private static let applicationSupportDirectory = dashboardSupportDirectory()

    static func dashboardSupportDirectory(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport.appendingPathComponent("Codex Dashboard", isDirectory: true)
    }

    static func promptLibraryURL(fileManager: FileManager = .default) -> URL {
        dashboardSupportDirectory(fileManager: fileManager).appendingPathComponent("prompt-library.json")
    }

    static let reviewLoopURL = applicationSupportDirectory.appendingPathComponent("review-loop.json")

    static let stateDatabaseURL = codexDirectory.appendingPathComponent("state_5.sqlite")
    static let globalStateDatabaseURL = globalStateDatabaseURL(in: codexDirectory)
    static func globalStateDatabaseURL(in codexHome: URL) -> URL {
        codexHome.appendingPathComponent(".codex-global-state.sqlite")
    }

    static let authenticationURL = codexDirectory.appendingPathComponent("auth.json")
    static let accountMetadataURL = applicationSupportDirectory.appendingPathComponent("accounts.json")
    static let accountUsageCacheURL = applicationSupportDirectory
        .appendingPathComponent("account-usage.json")

    static var installedVersion: String? {
        guard let bundle = Bundle(url: codexApplicationURL) else { return nil }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static func devToolsPort(inProcessArguments arguments: String) -> Int? {
        let prefix = "--remote-debugging-port="
        return arguments.split(whereSeparator: { $0.isWhitespace })
            .first(where: { $0.hasPrefix(prefix) })
            .flatMap { Int($0.dropFirst(prefix.count)) }
            .flatMap { (1...65_535).contains($0) ? $0 : nil }
    }

    static func randomDevToolsPort(excluding: Int? = nil) -> Int {
        var port: Int
        repeat {
            port = Int.random(in: 49_152...65_535)
        } while port == excluding
        return port
    }

    // Explicit desktop profiles are separate account instances. Never restart,
    // foreground, or adopt their renderer as the main Dashboard connection.
    static func isMainApplicationArguments(_ arguments: String) -> Bool {
        !arguments.contains("--user-data-dir")
    }

    static func processArguments(for identifier: pid_t) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-ww", "-p", String(identifier), "-o", "args="]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func isMainApplication(_ application: NSRunningApplication) -> Bool {
        guard let arguments = processArguments(for: application.processIdentifier) else { return false }
        return isMainApplicationArguments(arguments)
    }

    private static func runningCodexDevToolsPort() -> Int? {
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        ).sorted { ($0.launchDate ?? .distantPast) > ($1.launchDate ?? .distantPast) }
        for application in applications {
            guard let arguments = processArguments(for: application.processIdentifier),
                  isMainApplicationArguments(arguments),
                  let port = devToolsPort(inProcessArguments: arguments)
            else { continue }
            return port
        }
        return nil
    }
}

final class DevToolsPortStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var selectedPort: Int

    init(port: Int) {
        selectedPort = port
    }

    var port: Int {
        lock.withLock { selectedPort }
    }

    func selectFreshPort(using generator: (Int?) -> Int) {
        lock.withLock {
            selectedPort = generator(selectedPort)
        }
    }
}
