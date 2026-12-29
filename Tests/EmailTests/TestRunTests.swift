import XCTest

/// Running the tests must not get in the way of whoever is using this Mac: no windows on screen, no repeat runs on the same code.
final class TestRunTests: XCTestCase {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Even see-through windows froze the Mac. Lay a window out with layoutSubtreeIfNeeded() instead; focus and keys still work.
    func testNoTestPutsAWindowOnScreen() throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: repo.appendingPathComponent("Tests"), includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "TestRunTests.swift" }
        XCTAssertGreaterThan(files.count, 20, "found the tests")
        for f in files {
            let code = try String(contentsOf: f, encoding: .utf8)
            for call in ["orderFront", "OrderFront", "orderBack", "showWindow(nil", ".activate("] {
                XCTAssertFalse(code.contains(call), "\(f.lastPathComponent) puts a window on screen with \(call)")
            }
        }
    }

    /// scripts/test.sh in a throwaway repo with a stand-in `swift` that only counts how often the tests ran.
    func testSameCodeIsTestedOnceAndChangedOrFailingCodeAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("keymail-testrun-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let work = dir.appendingPathComponent("repo"), bin = dir.appendingPathComponent("bin")
        for d in [work.appendingPathComponent("scripts"), bin] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try FileManager.default.copyItem(at: repo.appendingPathComponent("scripts/test.sh"), to: work.appendingPathComponent("scripts/test.sh"))
        try """
        #!/bin/sh
        [ "$1" = test ] || { echo fake; exit 0; }
        echo run >> "\(dir.path)/runs"
        [ ! -f "\(dir.path)/edit" ] || echo edited >> code.txt
        [ ! -f "\(dir.path)/fail" ]
        """.write(to: bin.appendingPathComponent("swift"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("swift").path)

        // The pre-push hook sets GIT_DIR and friends; left in, these commands would act on the real repo.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["PATH"] = bin.path + ":/usr/bin:/bin"
        @discardableResult func sh(_ cmd: String) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-fc", cmd]
            p.currentDirectoryURL = work; p.environment = env
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit(); return p.terminationStatus
        }
        func runs() -> Int { ((try? String(contentsOf: dir.appendingPathComponent("runs"), encoding: .utf8)) ?? "").split(separator: "\n").count }
        let test = "./scripts/test.sh"

        XCTAssertEqual(try sh("git init -q && echo one > code.txt"), 0)
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 1, "new code is tested")
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 1, "the same code isn't tested twice")
        try sh("git add -A && git -c user.name=t -c user.email=t@example.com commit -qm one")
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 1, "committing doesn't change the code")
        XCTAssertEqual(try sh(test + " --force"), 0); XCTAssertEqual(runs(), 2, "--force always runs")

        try sh("echo two > code.txt; touch ../fail")
        XCTAssertNotEqual(try sh(test), 0); XCTAssertEqual(runs(), 3, "an edit is tested, and a failure is reported")
        XCTAssertNotEqual(try sh(test), 0); XCTAssertEqual(runs(), 4, "a failure is never remembered as a pass")
        try sh("rm ../fail; echo new > untracked.txt")
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 5, "a new file counts as a change")

        try sh("echo three > code.txt; touch ../edit")
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 6)
        try sh("rm ../edit")
        XCTAssertEqual(try sh(test), 0); XCTAssertEqual(runs(), 7, "files edited during a run still need testing")
    }
}
