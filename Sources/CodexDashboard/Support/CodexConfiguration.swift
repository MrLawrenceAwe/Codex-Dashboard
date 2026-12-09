import AppKit
import Darwin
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
        devToolsPort(in: arguments.split(whereSeparator: \.isWhitespace))
    }

    private static func devToolsPort<Argument: StringProtocol>(in arguments: some Sequence<Argument>) -> Int? {
        let prefix = "--remote-debugging-port="
        return arguments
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
    static func isMainApplicationArguments(_ arguments: [String]) -> Bool {
        !arguments.dropFirst().contains { $0 == "--user-data-dir" || $0.hasPrefix("--user-data-dir=") }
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
        guard let arguments = processArgumentVector(for: application.processIdentifier) else { return false }
        return isMainApplicationArguments(arguments)
    }

    private static func processArgumentVector(for identifier: pid_t) -> [String]? {
        // Read argv directly to keep process discovery fast on the main actor.
        // The buffer also contains environment data past argv.
        var query = [CTL_KERN, KERN_PROCARGS2, identifier]
        var size = 0
        guard sysctl(&query, UInt32(query.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return nil }
        var buffer = Data(count: size)
        let result = buffer.withUnsafeMutableBytes {
            sysctl(&query, UInt32(query.count), $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, size > MemoryLayout<Int32>.size, size <= buffer.count else { return nil }

        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // argc is followed by the executable path and NUL padding before argv.
        guard count > 0,
              let pathEnd = buffer[MemoryLayout<Int32>.size..<size].firstIndex(of: 0),
              var start = buffer[(pathEnd + 1)..<size].firstIndex(where: { $0 != 0 }),
              count <= size - start else { return nil }
        var arguments: [String] = []
        for _ in 0..<count {
            guard let end = buffer[start..<size].firstIndex(of: 0) else { return nil }
            arguments.append(String(decoding: buffer[start..<end], as: UTF8.self))
            start = end + 1
        }
        return arguments
    }

    private static func runningCodexDevToolsPort() -> Int? {
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        ).sorted { ($0.launchDate ?? .distantPast) > ($1.launchDate ?? .distantPast) }
        for application in applications {
            guard let arguments = processArgumentVector(for: application.processIdentifier),
                  isMainApplicationArguments(arguments),
                  let port = devToolsPort(in: arguments.dropFirst())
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
