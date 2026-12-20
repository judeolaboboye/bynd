import XCTest
@testable import Bynd

final class GuideAndWriterTests: XCTestCase {
    func testAntigravityOutcomeSuccessAndAuthError() {
        let ok = #"{"conversation_id":"abc","status":"SUCCESS","response":"Done."}"#.data(using: .utf8)!
        if case .failure(let msg) = NoteWriters.outcome(.antigravity, status: 0, stdout: ok, stderr: "") {
            XCTFail("Expected success, got failure: \(msg)")
        }

        let authErr = #"{"status":"ERROR","response":"","error":"authentication required"}"#.data(using: .utf8)!
        if case .failure(let msg) = NoteWriters.outcome(.antigravity, status: 1, stdout: authErr, stderr: "") {
            XCTAssertTrue(msg.contains("agy login"), "Expected agy login hint, got: \(msg)")
        } else {
            XCTFail("Expected auth failure")
        }
    }

    func testGuideDecodeAntigravityWithBannerAndPoint() {
        let noisyStdout = """
        [info] loading workspace...
        {"conversation_id":"123","status":"SUCCESS","response":"Click the export button at the top right.\\nPOINT 1240 80 Export"}
        """.data(using: .utf8)!

        let res = GuideModel.decodeOutput(kind: .antigravity, status: 0, stdout: noisyStdout, stderr: "")
        switch res {
        case .success(let raw):
            let (text, point) = GuideModel.parse(raw)
            XCTAssertEqual(text, "Click the export button at the top right.")
            XCTAssertEqual(point, GuideModel.Point(x: 1240, y: 80, label: "Export"))
        case .failure(let e):
            XCTFail("Expected success, got error: \(e.message)")
        }
    }

    func testGuideDecodeGeminiSuccessAndError() {
        let ok = #"{"response":"Open System Settings and pick Wallpaper."}"#.data(using: .utf8)!
        if case .success(let text) = GuideModel.decodeOutput(kind: .gemini, status: 0, stdout: ok, stderr: "") {
            XCTAssertEqual(text, "Open System Settings and pick Wallpaper.")
        } else {
            XCTFail("Expected Gemini success")
        }

        let err = #"{"error":{"message":"Please login to Google first"}}"#.data(using: .utf8)!
        if case .failure(let e) = GuideModel.decodeOutput(kind: .gemini, status: 1, stdout: err, stderr: "") {
            XCTAssertTrue(e.message.contains("gemini"), "Expected gemini login hint, got: \(e.message)")
        } else {
            XCTFail("Expected Gemini error")
        }
    }

    func testGuideGeminiWritesReadOnlySettings() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bynd-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let args = GuideModel.cliArguments(kind: .gemini, prompt: "Where is Export?", cwd: tmp, hasScreen: true)
        XCTAssertTrue(args.contains("-o"))
        XCTAssertTrue(args.contains("json"))
        let settingsFile = tmp.appendingPathComponent(".gemini/settings.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsFile.path))
        let content = try String(contentsOf: settingsFile, encoding: .utf8)
        XCTAssertTrue(content.contains("run_shell_command"))
    }

    func testMultilineGeminiBannerJSONAndSearchPaths() {
        let multi = """
        YOLO mode is enabled. All tool calls will be automatically approved.
        {
          "session_id": "abc",
          "response": "Click Save at the top right."
        }
        """.data(using: .utf8)!
        if case .success(let text) = GuideModel.decodeOutput(kind: .gemini, status: 0, stdout: multi, stderr: "") {
            XCTAssertEqual(text, "Click Save at the top right.")
        } else {
            XCTFail("Expected multiline Gemini JSON to decode cleanly")
        }
        let paths = NoteWriters.cliSearchPaths()
        XCTAssertTrue(paths.first?.hasSuffix("/.gemini/bin") == true, "Expected ~/.gemini/bin first in search paths")
    }
}
