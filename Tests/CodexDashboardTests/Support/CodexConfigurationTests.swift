import XCTest

@testable import CodexDashboard

final class CodexConfigurationTests: XCTestCase {
    func testProcessArgumentsPreserveProfilePathsAndExcludeEnvironment() throws {
        let profile = AccountWindowProfile(accountID: UUID(), profilesDirectory: URL(fileURLWithPath: "/tmp/Test Profiles"))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "read line", "test"] + profile.arguments + ["--remote-debugging-port=61234"]
        child.environment = ["UNRELATED": "environment-marker"]
        let input = Pipe()
        child.standardInput = input
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        let arguments = try XCTUnwrap(CodexConfiguration.processArguments(for: child.processIdentifier))
        XCTAssertTrue(profile.matches(processArguments: arguments))
        XCTAssertEqual(CodexConfiguration.devToolsPort(inProcessArguments: arguments), 61234)
        XCTAssertFalse(arguments.contains("environment-marker"))
    }

    func testCodexLaunchConfiguration() {
        XCTAssertEqual(
            CodexConfiguration.codexApplicationURL.path,
            "/Applications/ChatGPT.app"
        )
        XCTAssertEqual(
            CodexConfiguration.codexExecutableURL.path,
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        )
        XCTAssertTrue((49_152...65_535).contains(CodexConfiguration.devToolsPort))
        XCTAssertEqual(
            CodexConfiguration.launchArguments,
            [
                "--remote-debugging-address=127.0.0.1",
                "--remote-debugging-port=\(CodexConfiguration.devToolsPort)",
                "--remote-allow-origins=http://localhost",
            ]
        )
    }

    func testReadsDevToolsPortFromRunningCodexArguments() {
        XCTAssertEqual(
            CodexConfiguration.devToolsPort(inProcessArguments:
                "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT "
                    + "--remote-debugging-address=127.0.0.1 "
                    + "--remote-debugging-port=61234"
            ),
            61_234
        )
        XCTAssertNil(CodexConfiguration.devToolsPort(inProcessArguments:
            "ChatGPT --remote-debugging-port=70000"
        ))
    }
}
