import Foundation
import NSpaceTestSupport
import Testing

/// The rule of pod-lint-swift.sh that keeps a path on a server from becoming a path on this Mac
@Suite struct LocationLintTests {
    private func lint(_ line: String) throws -> (passed: Bool, output: String) {
        let root = try FaultFixture.tempDir("nspace-locationlint")
        defer { FaultFixture.remove(root) }
        try FaultFixture.write(Data((line + "\n").utf8), to: root.appendingPathComponent("Sources/NSpaceApp/A.swift"))
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [repo.appendingPathComponent("scripts/pod-lint-swift.sh").path, root.path]
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus == 0, output)
    }

    @Test(arguments: [
        "let url = URL(fileURLWithPath: remote.displayPath)",
        "let url = URL(filePath: location.remote?.displayPath ?? \"\")",
        "let url = folder.appendingPathComponent(location.displayName)",
        "let url = folder.appending(path: name.display)",
        "FileManager.default.fileExists(atPath: \"/\" + remote.overlapKey)",
        "open(item.location.localURL!)",
    ])
    func aPathFromDisplayTextIsRefused(line: String) throws {
        let result = try lint(line)
        #expect(!result.passed && result.output.contains("[Locations]"), "\(line)")
    }

    @Test(arguments: [
        "title = location.displayName ?? remote.displayPath",
        "let name = FileManager.default.displayName(atPath: app.path)",
        "let copy = folder.appendingPathComponent(name.value)",
        "    // never URL(fileURLWithPath: remote.displayPath)",
        "guard let url = item.location.localURL else { return }",
    ])
    func otherUsesPass(line: String) throws {
        let result = try lint(line)
        #expect(result.passed, "\(line): \(result.output)")
    }
}
