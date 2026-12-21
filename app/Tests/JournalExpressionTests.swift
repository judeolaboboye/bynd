import Foundation
import SwiftData
import XCTest
@testable import Bynd

final class JournalExpressionTests: XCTestCase {

    // MARK: - Formatter & Style Tests

    func testCueFormatterRendersAllStylesAtCleanBoundaries() {
        let segments = [
            JournalTranscriptSegment(start: 0, end: 10, text: "I honestly thought the launch was going to fall apart. Then right before noon it worked."),
            JournalTranscriptSegment(start: 10, end: 20, text: "That whole week felt heavy, I am just glad it is over."),
        ]
        let cues = [
            JournalAudioCue(time: 5.0, kind: .laugh, confidence: 0.85),
            JournalAudioCue(time: 18.0, kind: .sigh, confidence: 0.72),
        ]

        let natural = JournalCueFormatter.render(segments: segments, cues: cues, style: .natural)
        XCTAssertTrue(natural.contains("(laughs)"), "Expected (laughs) in: \(natural)")
        XCTAssertTrue(natural.contains("(sighs)"), "Expected (sighs) in: \(natural)")
        // Must not split any word in half (every cue must have spaces or boundaries around it).
        XCTAssertFalse(natural.contains("apart(laughs)"))
        XCTAssertTrue(natural.contains("apart. (laughs)"))

        let novel = JournalCueFormatter.render(segments: segments, cues: cues, style: .novel)
        XCTAssertTrue(novel.contains("(he laughed)"))
        XCTAssertTrue(novel.contains("(he sighed)"))

        let brackets = JournalCueFormatter.render(segments: segments, cues: cues, style: .brackets)
        XCTAssertTrue(brackets.contains("[laughs]"))
        XCTAssertTrue(brackets.contains("[sighs]"))
    }

    func testCueFilterPrioritizesPhysicalEventsAndEnforcesCooldowns() {
        let raw = [
            JournalAudioCue(time: 5.0, kind: .laugh, confidence: 0.8),
            JournalAudioCue(time: 6.2, kind: .animated, confidence: 0.9), // within ±4s of laugh -> suppressed
            JournalAudioCue(time: 9.0, kind: .laugh, confidence: 0.7),    // within 10s same-kind cooldown -> suppressed
            JournalAudioCue(time: 20.0, kind: .voiceDrops, confidence: 0.8),
            JournalAudioCue(time: 26.0, kind: .reflective, confidence: 0.7), // within 18s prosodic cooldown -> suppressed
            JournalAudioCue(time: 45.0, kind: .sigh, confidence: 0.75),
        ]
        let filtered = JournalCueFormatter.filter(raw, duration: 60)
        XCTAssertEqual(filtered.map(\.kind), [.laugh, .voiceDrops, .sigh])
    }

    // MARK: - Synthetic Acoustic Prosody Tests

    /// Generates a voice-like harmonic tone (F0 + 2nd + 3rd harmonics) at 16 kHz.
    private func harmonicSpeech(duration: Double, f0: Double, amplitude: Float, sampleRate: Double = 16_000) -> [Float] {
        let count = Int(duration * sampleRate)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let s = sin(2 * .pi * f0 * t)
                + 0.5 * sin(2 * .pi * f0 * 2 * t)
                + 0.25 * sin(2 * .pi * f0 * 3 * t)
            out[i] = Float(s) * amplitude * 0.55
        }
        return out
    }

    func testSteadyVoiceProducesNoFalseProsodyCues() {
        let steady = harmonicSpeech(duration: 14.0, f0: 140, amplitude: 0.12)
        let cues = JournalExpressionEngine.analyzeProsody(samples: steady)
        XCTAssertTrue(cues.isEmpty, "Steady baseline speech should not emit cues, got: \(cues)")
    }

    func testProsodyDetectsPauseAndVoiceDropAndEmphaticSurge() {
        var audio: [Float] = []
        // 0..8s: normal baseline speech
        audio += harmonicSpeech(duration: 8.0, f0: 140, amplitude: 0.12)
        // 8..11s: 3.0s pause
        audio += [Float](repeating: 0, count: Int(3.0 * 16_000))
        // 11..19s: normal baseline speech
        audio += harmonicSpeech(duration: 8.0, f0: 140, amplitude: 0.12)
        // 19..24.5s: quiet voice drop (~-10 dB below baseline, still well above silence gate)
        audio += harmonicSpeech(duration: 5.5, f0: 135, amplitude: 0.035)
        // 24.5..32s: normal baseline speech
        audio += harmonicSpeech(duration: 7.5, f0: 140, amplitude: 0.12)
        // 32..37.5s: loud emphatic segment (~+7 dB above baseline)
        audio += harmonicSpeech(duration: 5.5, f0: 145, amplitude: 0.28)
        // 37.5..43s: normal baseline speech
        audio += harmonicSpeech(duration: 5.5, f0: 140, amplitude: 0.12)

        let cues = JournalExpressionEngine.analyzeProsody(samples: audio)
        let kinds = Set(cues.map(\.kind))
        XCTAssertTrue(kinds.contains(.longPause), "Expected .longPause in \(cues)")
        XCTAssertTrue(kinds.contains(.voiceDrops), "Expected .voiceDrops in \(cues)")
        XCTAssertTrue(kinds.contains(.emphatic), "Expected .emphatic in \(cues)")
    }

    // MARK: - M4A Streaming Writer + SoundAnalysis End-to-End + 12h Pruning

    func testAudioWriterAndFullEngineRunEndToEndOnM4A() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("bynd-journal-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        guard let writer = JournalAudioWriter(directory: tmpDir) else {
            return XCTFail("Failed to initialize JournalAudioWriter")
        }
        // Write 10 seconds of speech + a 3s pause in 1-second chunks.
        for _ in 0..<4 { writer.append(harmonicSpeech(duration: 1.0, f0: 140, amplitude: 0.12)) }
        writer.append([Float](repeating: 0, count: Int(3.0 * 16_000)))
        for _ in 0..<4 { writer.append(harmonicSpeech(duration: 1.0, f0: 140, amplitude: 0.12)) }

        let filename = await writer.finish()
        XCTAssertNotNil(filename)
        let url = tmpDir.appendingPathComponent(filename!)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let result = await JournalExpressionEngine.analyze(audioURL: url)
        XCTAssertGreaterThan(result.duration, 10.0)
        XCTAssertTrue(result.cues.contains { $0.kind == .longPause }, "Expected .longPause from full m4a analysis, got: \(result.cues)")
    }

    @MainActor
    func testPruneExpiredDeletesOnlyOver12HourAudio() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: MeetingNote.self, MeetingFolder.self, DictationEntry.self, configurations: config)
        let ctx = container.mainContext

        JournalAudioStore.prepare()
        let oldName = "test-expired-\(UUID().uuidString).m4a"
        let freshName = "test-fresh-\(UUID().uuidString).m4a"
        let oldURL = JournalAudioStore.folder.appendingPathComponent(oldName)
        let freshURL = JournalAudioStore.folder.appendingPathComponent(freshName)
        try Data([0, 1, 2, 3]).write(to: oldURL)
        try Data([0, 1, 2, 3]).write(to: freshURL)
        defer {
            try? FileManager.default.removeItem(at: oldURL)
            try? FileManager.default.removeItem(at: freshURL)
        }

        let now = Date()
        let expiredEntry = DictationEntry(text: "Old journal", destination: "journal")
        expiredEntry.audioFilename = oldName
        expiredEntry.audioExpiresAt = now.addingTimeInterval(-60) // expired 1 min ago

        let freshEntry = DictationEntry(text: "Fresh journal", destination: "journal")
        freshEntry.audioFilename = freshName
        freshEntry.audioExpiresAt = now.addingTimeInterval(6 * 3600) // 6h left

        ctx.insert(expiredEntry)
        ctx.insert(freshEntry)
        try ctx.save()

        JournalAudioStore.pruneExpired(in: ctx, now: now)

        XCTAssertEqual(expiredEntry.audioFilename, "")
        XCTAssertNil(expiredEntry.audioExpiresAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))

        XCTAssertEqual(freshEntry.audioFilename, freshName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshURL.path))
    }
}
