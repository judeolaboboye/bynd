import Accelerate
import AVFoundation
import Foundation
import SoundAnalysis
import SwiftUI

// MARK: - Data Types

/// One timestamped slice of a journal transcript, captured as DictationService commits chunks.
struct JournalTranscriptSegment: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// Purely acoustic vocal events and prosodic tone shifts detected from the audio waveform.
enum JournalCueKind: String, Codable, CaseIterable, Sendable {
    // Physical vocal events (Apple SoundAnalysis Neural Engine)
    case laugh
    case chuckle
    case gasp
    case sigh
    case tearful
    case whisper
    case raisedVoice
    case cough

    // Prosodic / vocal-tone shifts (speaker-normalized acoustic features)
    case longPause
    case voiceDrops
    case emphatic
    case animated
    case concerned
    case reflective

    var isPhysicalEvent: Bool {
        switch self {
        case .laugh, .chuckle, .gasp, .sigh, .tearful, .whisper, .raisedVoice, .cough: true
        case .longPause, .voiceDrops, .emphatic, .animated, .concerned, .reflective: false
        }
    }

    func label(style: JournalCueStyle) -> String {
        switch style {
        case .natural:
            switch self {
            case .laugh: "(laughs)"
            case .chuckle: "(chuckles)"
            case .gasp: "(gasps)"
            case .sigh: "(sighs)"
            case .tearful: "(voice breaks)"
            case .whisper: "(whispers)"
            case .raisedVoice: "(raises voice)"
            case .cough: "(coughs)"
            case .longPause: "(pauses)"
            case .voiceDrops: "(voice drops)"
            case .emphatic: "(emphatically)"
            case .animated: "(sounds animated)"
            case .concerned: "(sounds concerned)"
            case .reflective: "(sounds reflective)"
            }
        case .novel:
            switch self {
            case .laugh: "(he laughed)"
            case .chuckle: "(he chuckled)"
            case .gasp: "(he gasped)"
            case .sigh: "(he sighed)"
            case .tearful: "(his voice cracked)"
            case .whisper: "(he whispered)"
            case .raisedVoice: "(his voice rose)"
            case .cough: "(he coughed)"
            case .longPause: "(he paused)"
            case .voiceDrops: "(his voice dropped)"
            case .emphatic: "(emphatically)"
            case .animated: "(sounding animated)"
            case .concerned: "(sounding concerned)"
            case .reflective: "(sounding reflective)"
            }
        case .brackets:
            switch self {
            case .laugh: "[laughs]"
            case .chuckle: "[chuckles]"
            case .gasp: "[gasps]"
            case .sigh: "[sighs]"
            case .tearful: "[cries]"
            case .whisper: "[whispers]"
            case .raisedVoice: "[shouts]"
            case .cough: "[coughs]"
            case .longPause: "[pauses]"
            case .voiceDrops: "[quietly]"
            case .emphatic: "[emphatic]"
            case .animated: "[excited]"
            case .concerned: "[concerned]"
            case .reflective: "[reflective]"
            }
        }
    }
}

/// How inline voice cues are rendered in Journal entries.
enum JournalCueStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case natural
    case novel
    case brackets

    var id: String { rawValue }

    var title: String {
        switch self {
        case .natural: "Natural"
        case .novel: "Novel"
        case .brackets: "Brackets"
        }
    }

    var example: String {
        switch self {
        case .natural: "(laughs), (sighs), (sounds concerned)"
        case .novel: "(he laughed), (he sighed), (sounding concerned)"
        case .brackets: "[laughs], [sighs], [concerned]"
        }
    }
}

/// One detected acoustic cue at a specific timestamp in a journal recording.
struct JournalAudioCue: Codable, Hashable, Sendable {
    var time: Double
    var kind: JournalCueKind
    var confidence: Double
}

/// Persisted on `DictationEntry.cuesData` so style switching and toggling cues on/off
/// work instantaneously even after the 12-hour audio file has been deleted.
struct JournalExpressionPayload: Codable, Hashable, Sendable {
    var segments: [JournalTranscriptSegment]
    var cues: [JournalAudioCue]
}

// MARK: - Formatting & Alignment

enum JournalCueFormatter {

    /// Deduplicates, prioritizes physical vocal events over prosodic cues, and applies
    /// cooldowns so the transcript reads naturally instead of feeling cluttered.
    static func filter(_ rawCues: [JournalAudioCue], duration: Double) -> [JournalAudioCue] {
        guard !rawCues.isEmpty else { return [] }

        // Sort by timestamp, preferring physical events and higher confidence on ties.
        let sorted = rawCues.sorted { a, b in
            if abs(a.time - b.time) < 0.05 {
                if a.kind.isPhysicalEvent != b.kind.isPhysicalEvent { return a.kind.isPhysicalEvent }
                return a.confidence > b.confidence
            }
            return a.time < b.time
        }

        // First pass: keep strong physical events with per-kind & global spacing.
        var kept: [JournalAudioCue] = []
        var lastOfKind: [JournalCueKind: Double] = [:]
        var lastAnyTime: Double = -100
        var lastProsodicTime: Double = -100

        // Priority pass: physical events first so they win over nearby prosodic cues.
        let physical = sorted.filter { $0.kind.isPhysicalEvent }
        for cue in physical {
            let sameGap = cue.time - (lastOfKind[cue.kind] ?? -100)
            let anyGap = cue.time - lastAnyTime
            guard sameGap >= 10.0, anyGap >= 4.0 else { continue }
            kept.append(cue)
            lastOfKind[cue.kind] = cue.time
            lastAnyTime = cue.time
        }

        // Second pass: prosodic cues only where no physical cue sits within ±4s, with a wider cooldown.
        let prosodic = sorted.filter { !$0.kind.isPhysicalEvent }
        for cue in prosodic {
            let nearPhysical = kept.contains { abs($0.time - cue.time) < 4.0 }
            if nearPhysical { continue }
            let sameGap = cue.time - (lastOfKind[cue.kind] ?? -100)
            let prosodicGap = cue.time - lastProsodicTime
            guard sameGap >= 24.0, prosodicGap >= 18.0 else { continue }
            kept.append(cue)
            lastOfKind[cue.kind] = cue.time
            lastProsodicTime = cue.time
        }

        kept.sort { $0.time < $1.time }

        // Density cap: at most ~1 cue per 15 seconds (min 2 cues for short takes).
        let maxCues = max(2, Int(ceil(max(duration, 1) / 15.0)))
        if kept.count > maxCues {
            // Keep all physical events first, then highest-confidence prosodic cues up to cap.
            let phys = kept.filter { $0.kind.isPhysicalEvent }
            let pros = kept.filter { !$0.kind.isPhysicalEvent }.sorted { $0.confidence > $1.confidence }
            let merged = (phys + pros.prefix(max(0, maxCues - phys.count))).sorted { $0.time < $1.time }
            return Array(merged.prefix(maxCues))
        }
        return kept
    }

    /// Inserts cues inline into the transcript at clean sentence/clause/word boundaries.
    static func render(segments: [JournalTranscriptSegment], cues: [JournalAudioCue], style: JournalCueStyle) -> String {
        let nonEmpty = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return "" }
        guard !cues.isEmpty else { return nonEmpty.map(\.text).joined(separator: " ") }

        // Assign each cue to the segment whose time range contains it (or the nearest segment).
        var cuesBySeg: [Int: [JournalAudioCue]] = [:]
        for cue in cues {
            let idx = segmentIndex(for: cue.time, in: nonEmpty)
            cuesBySeg[idx, default: []].append(cue)
        }

        var parts: [String] = []
        for (i, seg) in nonEmpty.enumerated() {
            let segText = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let segCues = cuesBySeg[i], !segCues.isEmpty else {
                parts.append(segText)
                continue
            }
            parts.append(insert(segCues, into: segText, start: seg.start, end: seg.end, style: style))
        }
        return parts.joined(separator: " ")
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds a styled `AttributedString` where inline voice cues appear in muted italics,
    /// like subtle novel/script directions.
    static func attributedString(for text: String, style: JournalCueStyle) -> AttributedString {
        var result = AttributedString(text)
        let labels = Set(JournalCueKind.allCases.map { $0.label(style: style) })
        let ns = text as NSString
        let pattern = style == .brackets ? #"\[[^\[\]]+\]"# : #"\([^\(\)]+\)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return result }
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            let token = ns.substring(with: m.range)
            guard labels.contains(token), let swiftRange = Range(m.range, in: text),
                  let attrRange = Range(swiftRange, in: result) else { continue }
            result[attrRange].foregroundColor = DF.muted
            result[attrRange].font = Font.system(size: 14.5, weight: .regular, design: .serif).italic()
        }
        return result
    }

    private static func segmentIndex(for time: Double, in segments: [JournalTranscriptSegment]) -> Int {
        if let exact = segments.firstIndex(where: { time >= $0.start && time <= $0.end }) {
            return exact
        }
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, s) in segments.enumerated() {
            let d = time < s.start ? (s.start - time) : (time - s.end)
            if d < bestDist { bestDist = d; bestIdx = i }
        }
        return bestIdx
    }

    private static func insert(_ cues: [JournalAudioCue], into text: String, start: Double, end: Double, style: JournalCueStyle) -> String {
        let span = max(0.5, end - start)
        let chars = Array(text)
        let n = chars.count
        guard n > 0 else { return text }

        // Map each cue to a safe insertion offset (0...n) snapped to sentence, clause, or word boundary.
        var insertions: [(offset: Int, label: String)] = []
        for cue in cues.sorted(by: { $0.time < $1.time }) {
            let frac = min(1.0, max(0.0, (cue.time - start) / span))
            let rawPos = Int(round(frac * Double(n)))
            let snapped = snapBoundary(near: rawPos, in: chars)
            insertions.append((snapped, cue.kind.label(style: style)))
        }

        // Insert from right to left so earlier offsets remain valid.
        var out = text
        var usedOffsets: Set<Int> = []
        for item in insertions.reversed() {
            // Avoid stacking two cues at the exact same spot.
            guard !usedOffsets.contains(item.offset) else { continue }
            usedOffsets.insert(item.offset)
            let idx = out.index(out.startIndex, offsetBy: min(item.offset, out.count))
            let prefixNeedsSpace = idx > out.startIndex && !out[out.index(before: idx)].isWhitespace
            let suffixNeedsSpace = idx < out.endIndex && !out[idx].isWhitespace
            let piece = (prefixNeedsSpace ? " " : "") + item.label + (suffixNeedsSpace ? " " : "")
            out.insert(contentsOf: piece, at: idx)
        }
        return out
    }

    /// Snaps a character offset to the nearest sentence end (`.!?`), then clause (`,;`), then whitespace,
    /// so an inline cue never splits a word in half.
    private static func snapBoundary(near pos: Int, in chars: [Character]) -> Int {
        let n = chars.count
        if pos <= 2 { return 0 }
        if pos >= n - 2 { return n }

        let sentenceWindow = min(36, max(12, n / 3))
        if let sent = nearestAfterPunctuation([".", "!", "?"], near: pos, window: sentenceWindow, in: chars) {
            return sent
        }
        let clauseWindow = min(20, max(8, n / 4))
        if let clause = nearestAfterPunctuation([",", ";", "—"], near: pos, window: clauseWindow, in: chars) {
            return clause
        }
        // Fallback: nearest space boundary.
        var best = pos
        var bestDist = Int.max
        for i in max(0, pos - 24)...min(n - 1, pos + 24) where chars[i].isWhitespace {
            let d = abs(i - pos)
            if d < bestDist { bestDist = d; best = i + 1 }
        }
        return min(n, best)
    }

    private static func nearestAfterPunctuation(_ punct: Set<Character>, near pos: Int, window: Int, in chars: [Character]) -> Int? {
        let lo = max(0, pos - window)
        let hi = min(chars.count - 1, pos + window)
        var best: Int?
        var bestDist = Int.max
        for i in lo...hi where punct.contains(chars[i]) {
            let after = i + 1
            // Skip mid-number dots like "3.5".
            if chars[i] == ".", after < chars.count, chars[after].isNumber { continue }
            let d = abs(after - pos)
            if d < bestDist { bestDist = d; best = after }
        }
        return best
    }
}

// MARK: - On-Device Acoustic Analyzer (SoundAnalysis + Speaker-Normalized Prosody)

/// 100% on-device, low-memory acoustic emotion & vocal-event analyzer.
///
/// Runs two lightweight passes over the saved `.m4a` file:
/// 1. Apple `SoundAnalysis` (built-in macOS Neural Engine classifier, 0 MB download) for laughs,
///    chuckles, gasps, sighs, crying, whispering, shouts, coughs.
/// 2. Streaming speaker-normalized prosody analyzer (`Accelerate`/vDSP, <5 MB peak RAM even for
///    15-minute journals) for voice drops, pauses, animated bursts, concerned tension, and
///    quiet/reflective tone.
enum JournalExpressionEngine {

    struct Result: Sendable {
        var cues: [JournalAudioCue]
        var duration: Double
    }

    /// Analyze a saved `.m4a` journal recording off the main thread.
    static func analyze(audioURL: URL) async -> Result {
        async let soundEvents = runSoundAnalysis(url: audioURL)
        async let prosody = runProsodyAnalysis(url: audioURL)

        let events = await soundEvents
        let (prosodicCues, duration) = await prosody
        let filtered = JournalCueFormatter.filter(events + prosodicCues, duration: duration)
        return Result(cues: filtered, duration: duration)
    }

    // MARK: Pass A — Apple SoundAnalysis

    private static let soundMap: [String: (kind: JournalCueKind, threshold: Double)] = [
        "laughter": (.laugh, 0.42),
        "belly_laugh": (.laugh, 0.38),
        "chuckle_chortle": (.chuckle, 0.40),
        "snicker": (.chuckle, 0.42),
        "gasp": (.gasp, 0.38),
        "sigh": (.sigh, 0.36),
        "crying_sobbing": (.tearful, 0.48),
        "whispering": (.whisper, 0.48),
        "shout": (.raisedVoice, 0.50),
        "yell": (.raisedVoice, 0.50),
        "cough": (.cough, 0.55),
    ]

    private static func runSoundAnalysis(url: URL) async -> [JournalAudioCue] {
        await Task.detached(priority: .utility) {
            do {
                let analyzer = try SNAudioFileAnalyzer(url: url)
                let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 600)
                request.overlapFactor = 0.5
                let collector = SoundResultCollector(mapping: soundMap)
                try analyzer.add(request, withObserver: collector)
                analyzer.analyze()
                return collector.cues
            } catch {
                DFLog.log("journal", "SoundAnalysis skipped: \(error.localizedDescription)")
                return []
            }
        }.value
    }

    // MARK: Pass B — Speaker-Normalized Prosody Analyzer (Streaming, <5 MB RAM)

    struct FrameFeature: Sendable {
        var time: Double
        var rmsDB: Float
        var f0Hz: Float        // 0 if unvoiced
        var highFreqRatio: Float
        var isSpeech: Bool
    }

    /// Streams the audio file in 30-second chunks so RAM stays tiny even for 15+ minute journals.
    private static func runProsodyAnalysis(url: URL) async -> ([JournalAudioCue], Double) {
        await Task.detached(priority: .utility) {
            guard let file = try? AVAudioFile(forReading: url) else { return ([], 0) }
            let sr = file.processingFormat.sampleRate
            guard sr > 0 else { return ([], 0) }
            let totalDuration = Double(file.length) / sr

            // Read in 30-second chunks (mono Float32).
            let chunkFrames = AVAudioFrameCount(sr * 30.0)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else {
                return ([], totalDuration)
            }

            var frames: [FrameFeature] = []
            frames.reserveCapacity(Int(totalDuration * 50) + 64)
            var timeOffset: Double = 0

            while file.framePosition < file.length {
                buffer.frameLength = 0
                do { try file.read(into: buffer) } catch { break }
                guard buffer.frameLength > 0 else { break }
                let mono = AudioSamples.mono16k(buffer, sourceRate: sr)
                let chunkFeatures = extractFrames(from: mono, sampleRate: AudioSamples.targetRate, startTime: timeOffset)
                frames.append(contentsOf: chunkFeatures)
                timeOffset += Double(buffer.frameLength) / sr
            }

            let cues = detectProsodicCues(from: frames, duration: totalDuration)
            return (cues, totalDuration)
        }.value
    }

    /// Exposed for unit testing with synthetic waveforms.
    static func analyzeProsody(samples: [Float], sampleRate: Double = AudioSamples.targetRate) -> [JournalAudioCue] {
        let duration = Double(samples.count) / max(sampleRate, 1)
        let frames = extractFrames(from: samples, sampleRate: sampleRate, startTime: 0)
        return detectProsodicCues(from: frames, duration: duration)
    }

    /// Extracts 40 ms frames (40 ms hop) of energy, pitch (F0), and high-frequency spectral tilt
    /// using hardware-accelerated Accelerate/vDSP SIMD operations (~50x faster than scalar loops).
    private static func extractFrames(from samples: [Float], sampleRate: Double, startTime: Double) -> [FrameFeature] {
        let winSize = Int(sampleRate * 0.040) // 640 samples at 16 kHz
        let hopSize = Int(sampleRate * 0.040) // 640 samples (25 Hz) — plenty for vocal prosody
        guard samples.count >= winSize else { return [] }

        let minLag = max(1, Int(sampleRate / 420.0)) // ~38 samples (420 Hz max human speech F0)
        let maxLag = min(winSize / 2, Int(sampleRate / 75.0)) // ~213 samples (75 Hz min human speech F0)
        let corrLen = vDSP_Length(winSize - maxLag)
        let diffLen = vDSP_Length(winSize - 1)

        var out: [FrameFeature] = []
        out.reserveCapacity((samples.count - winSize) / hopSize + 1)

        // Reusable scratch buffers (zero per-frame allocations).
        var centered = [Float](repeating: 0, count: winSize)
        var diff = [Float](repeating: 0, count: winSize - 1)

        var idx = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let rawBase = ptr.baseAddress else { return }
            while idx + winSize <= samples.count {
                let framePtr = rawBase + idx
                let t = startTime + (Double(idx) + Double(winSize) * 0.5) / sampleRate

                var rms: Float = 0
                vDSP_rmsqv(framePtr, 1, &rms, vDSP_Length(winSize))
                let rmsDB = 20 * log10f(max(rms, 1e-6))
                let isSpeech = rmsDB > -42.0

                var f0: Float = 0
                var hfRatio: Float = 0

                if isSpeech {
                    // High-frequency energy ratio via vDSP first-difference energy.
                    var totalEnergy: Float = 0
                    vDSP_dotpr(framePtr, 1, framePtr, 1, &totalEnergy, vDSP_Length(winSize))
                    vDSP_vsub(framePtr, 1, framePtr + 1, 1, &diff, 1, diffLen)
                    var diffEnergy: Float = 0
                    vDSP_dotpr(diff, 1, diff, 1, &diffEnergy, diffLen)
                    hfRatio = totalEnergy > 1e-9 ? (diffEnergy / totalEnergy) : 0

                    // Mean-remove into scratch buffer and run SIMD autocorrelation for F0.
                    var mean: Float = 0
                    vDSP_meanv(framePtr, 1, &mean, vDSP_Length(winSize))
                    var negMean = -mean
                    vDSP_vsadd(framePtr, 1, &negMean, &centered, 1, vDSP_Length(winSize))

                    var r0: Float = 0
                    vDSP_dotpr(centered, 1, centered, 1, &r0, corrLen)
                    if r0 > 1e-7 {
                        var bestLag = 0
                        var bestCorr: Float = 0
                        centered.withUnsafeBufferPointer { cPtr in
                            guard let cBase = cPtr.baseAddress else { return }
                            for lag in stride(from: minLag, through: maxLag, by: 2) {
                                var sum: Float = 0
                                vDSP_dotpr(cBase, 1, cBase + lag, 1, &sum, corrLen)
                                let norm = sum / r0
                                if norm > bestCorr { bestCorr = norm; bestLag = lag }
                            }
                            if bestLag > minLag, bestLag < maxLag {
                                for lag in [bestLag - 1, bestLag + 1] {
                                    var sum: Float = 0
                                    vDSP_dotpr(cBase, 1, cBase + lag, 1, &sum, corrLen)
                                    let norm = sum / r0
                                    if norm > bestCorr { bestCorr = norm; bestLag = lag }
                                }
                            }
                        }
                        if bestCorr >= 0.42, bestLag > 0 {
                            f0 = Float(sampleRate) / Float(bestLag)
                        }
                    }
                }

                out.append(FrameFeature(time: t, rmsDB: rmsDB, f0Hz: f0, highFreqRatio: hfRatio, isSpeech: isSpeech))
                idx += hopSize
            }
        }
        return out
    }

    /// Detects prosodic shifts strictly relative to the speaker's own baseline in this recording.
    private static func detectProsodicCues(from frames: [FrameFeature], duration: Double) -> [JournalAudioCue] {
        guard frames.count >= 25, duration >= 3.0 else { return [] }

        let speechFrames = frames.filter(\.isSpeech)
        guard speechFrames.count >= 12 else { return [] }

        // Speaker baseline calibration (median & IQR so outliers don't skew the baseline).
        let baseDB = median(speechFrames.map(\.rmsDB))
        let voicedF0 = speechFrames.map(\.f0Hz).filter { $0 > 0 }
        let baseF0 = voicedF0.count >= 8 ? median(voicedF0) : 0
        let f0IQR = voicedF0.count >= 8 ? max(12.0, iqr(voicedF0)) : 20.0
        let baseHF = median(speechFrames.map(\.highFreqRatio))

        var cues: [JournalAudioCue] = []

        // 1. Detect genuine mid-entry pauses (silence >= 2.4s surrounded by speech).
        let firstSpeechIdx = frames.firstIndex(where: \.isSpeech) ?? 0
        let lastSpeechIdx = frames.lastIndex(where: \.isSpeech) ?? (frames.count - 1)
        var silenceStart: Double?
        for i in firstSpeechIdx...lastSpeechIdx {
            let f = frames[i]
            if !f.isSpeech {
                if silenceStart == nil { silenceStart = f.time }
            } else if let s = silenceStart {
                let gap = f.time - s
                if gap >= 2.4 {
                    let conf = min(0.95, 0.55 + (gap - 2.4) * 0.12)
                    cues.append(JournalAudioCue(time: s + gap * 0.5, kind: .longPause, confidence: conf))
                }
                silenceStart = nil
            }
        }

        // 2. Evaluate 4.5-second windows (2.25s hop) for vocal-tone shifts relative to baseline.
        // Only run prosodic shift detection if the entry is long enough to establish a real baseline (>= 8s).
        guard duration >= 8.0 else { return cues }

        let hopSeconds = 2.25
        let winSeconds = 4.5
        var t = 1.5
        while t + winSeconds <= duration - 0.5 {
            let win = frames.filter { $0.time >= t && $0.time < t + winSeconds }
            let winSpeech = win.filter(\.isSpeech)
            let speechRatio = Float(winSpeech.count) / Float(max(win.count, 1))

            // Need at least 1.4s of actual speech in the window (35 frames at 25 Hz) to judge vocal tone.
            if winSpeech.count >= 35, speechRatio >= 0.30 {
                let winDB = median(winSpeech.map(\.rmsDB))
                let deltaDB = winDB - baseDB
                let winF0s = winSpeech.map(\.f0Hz).filter { $0 > 0 }
                let winF0 = winF0s.count >= 6 ? median(winF0s) : baseF0
                let winF0Spread = winF0s.count >= 6 ? iqr(winF0s) : 0
                let f0Z = baseF0 > 0 ? (winF0 - baseF0) / f0IQR : 0
                let winHF = median(winSpeech.map(\.highFreqRatio))
                let hfRatio = baseHF > 0.01 ? (winHF / baseHF) : 1.0
                let midTime = t + winSeconds * 0.5

                // Count internal micro-hesitations (0.32s–2.0s pauses inside this spoken window).
                let hesitations = countMicroPauses(in: win)

                if deltaDB <= -6.5 {
                    cues.append(JournalAudioCue(time: midTime, kind: .voiceDrops, confidence: min(0.92, Double(-deltaDB / 10.0))))
                } else if deltaDB >= 5.2 && f0Z < 1.1 {
                    cues.append(JournalAudioCue(time: midTime, kind: .emphatic, confidence: min(0.92, Double(deltaDB / 9.0))))
                } else if f0Z >= 1.25 && deltaDB >= 2.2 && winF0Spread >= f0IQR * 0.9 {
                    cues.append(JournalAudioCue(time: midTime, kind: .animated, confidence: min(0.90, Double(0.55 + f0Z * 0.15))))
                } else if hfRatio >= 1.28 && hesitations >= 2 && deltaDB <= 1.5 {
                    cues.append(JournalAudioCue(time: midTime, kind: .concerned, confidence: min(0.85, Double(0.5 + (hfRatio - 1.2) * 0.5))))
                } else if deltaDB <= -3.2 && f0Z <= -0.75 && winF0Spread <= f0IQR * 0.75 && speechRatio <= 0.72 {
                    cues.append(JournalAudioCue(time: midTime, kind: .reflective, confidence: 0.68))
                }
            }
            t += hopSeconds
        }

        return cues
    }

    private static func countMicroPauses(in frames: [FrameFeature]) -> Int {
        var count = 0
        var silenceFrames = 0
        var seenSpeech = false
        for f in frames {
            if f.isSpeech {
                if seenSpeech, silenceFrames >= 8, silenceFrames <= 50 { count += 1 }
                silenceFrames = 0
                seenSpeech = true
            } else if seenSpeech {
                silenceFrames += 1
            }
        }
        return count
    }

    private static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let mid = s.count / 2
        return s.count % 2 == 0 ? (s[mid - 1] + s[mid]) * 0.5 : s[mid]
    }

    private static func iqr(_ values: [Float]) -> Float {
        guard values.count >= 4 else { return 0 }
        let s = values.sorted()
        let q1 = s[s.count / 4]
        let q3 = s[(s.count * 3) / 4]
        return max(0, q3 - q1)
    }
}

/// Collects timestamped detections from `SNAudioFileAnalyzer`.
private final class SoundResultCollector: NSObject, SNResultsObserving {
    private let mapping: [String: (kind: JournalCueKind, threshold: Double)]
    private(set) var cues: [JournalAudioCue] = []

    init(mapping: [String: (kind: JournalCueKind, threshold: Double)]) {
        self.mapping = mapping
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let start = r.timeRange.start.seconds
        let dur = r.timeRange.duration.seconds
        let midTime = start + max(0, dur * 0.5)

        // Pick the single strongest mapped vocal event in this window.
        var best: JournalAudioCue?
        for c in r.classifications {
            guard let spec = mapping[c.identifier], c.confidence >= spec.threshold else { continue }
            if best == nil || c.confidence > best!.confidence {
                best = JournalAudioCue(time: midTime, kind: spec.kind, confidence: c.confidence)
            }
        }
        if let best { cues.append(best) }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        DFLog.log("journal", "SoundAnalysis error: \(error.localizedDescription)")
    }
}

// MARK: - Background Coordinator (Serial, Low-Memory)

import SwiftData

/// Coordinates background acoustic analysis of Journal entries one at a time so an 8 GB Mac
/// never experiences CPU or RAM spikes.
@MainActor
final class JournalExpressionService: ObservableObject {
    static let shared = JournalExpressionService()

    @Published private(set) var analyzingIDs: Set<UUID> = []

    private struct Job {
        let entryID: UUID
        let audioFilename: String
        let segments: [JournalTranscriptSegment]
    }

    private var queue: [Job] = []
    private var busy = false

    private init() {}

    func enqueue(entryID: UUID, audioFilename: String, segments: [JournalTranscriptSegment]) {
        guard !analyzingIDs.contains(entryID) else { return }
        analyzingIDs.insert(entryID)
        if let entry = fetch(entryID) {
            entry.expressionStatus = "analyzing"
            try? AppModel.shared.context.save()
        }
        queue.append(Job(entryID: entryID, audioFilename: audioFilename, segments: segments))
        drain()
    }

    /// Re-run acoustic analysis on an entry whose 12-hour `.m4a` file is still on disk.
    func reanalyze(_ entry: DictationEntry) {
        guard !entry.audioFilename.isEmpty, JournalAudioStore.existingURL(for: entry.audioFilename) != nil else { return }
        let segments: [JournalTranscriptSegment]
        if !entry.cuesData.isEmpty,
           let payload = try? JSONDecoder().decode(JournalExpressionPayload.self, from: entry.cuesData),
           !payload.segments.isEmpty {
            segments = payload.segments
        } else {
            segments = [JournalTranscriptSegment(start: 0, end: max(1, entry.seconds), text: entry.text)]
        }
        enqueue(entryID: entry.id, audioFilename: entry.audioFilename, segments: segments)
    }

    /// Returns the rendered text for a journal entry in the chosen style, using saved `cuesData`
    /// when available so switching styles updates immediately even after the 12h audio is deleted.
    static func displayText(for entry: DictationEntry, showCues: Bool, style: JournalCueStyle) -> String {
        guard showCues else { return entry.text }
        if !entry.cuesData.isEmpty,
           let payload = try? JSONDecoder().decode(JournalExpressionPayload.self, from: entry.cuesData),
           !payload.cues.isEmpty {
            let rendered = JournalCueFormatter.render(segments: payload.segments, cues: payload.cues, style: style)
            if !rendered.isEmpty { return rendered }
        }
        return entry.annotatedText.isEmpty ? entry.text : entry.annotatedText
    }

    private func drain() {
        guard !busy, !queue.isEmpty else { return }
        busy = true
        let job = queue.removeFirst()

        Task {
            defer {
                self.analyzingIDs.remove(job.entryID)
                self.busy = false
                self.drain()
            }
            guard let url = JournalAudioStore.existingURL(for: job.audioFilename) else {
                if let entry = self.fetch(job.entryID) {
                    entry.expressionStatus = "failed"
                    try? AppModel.shared.context.save()
                }
                return
            }

            let result = await JournalExpressionEngine.analyze(audioURL: url)
            guard let entry = self.fetch(job.entryID) else { return }

            let payload = JournalExpressionPayload(segments: job.segments, cues: result.cues)
            entry.cuesData = (try? JSONEncoder().encode(payload)) ?? Data()
            if result.cues.isEmpty {
                entry.annotatedText = ""
                entry.expressionStatus = "none"
            } else {
                let style = VoiceSettings.shared.journalCueStyle
                entry.annotatedText = JournalCueFormatter.render(segments: job.segments, cues: result.cues, style: style)
                entry.expressionStatus = "done"
            }
            try? AppModel.shared.context.save()
            DFLog.log("journal", "analyzed \(String(format: "%.1f", result.duration))s: \(result.cues.count) vocal cue(s)")
        }
    }

    private func fetch(_ id: UUID) -> DictationEntry? {
        let ctx = AppModel.shared.context
        ctx.processPendingChanges()
        return try? ctx.fetch(FetchDescriptor<DictationEntry>(predicate: #Predicate { $0.id == id })).first
    }
}
