import AVFoundation
import Foundation
import SwiftData

/// Manages temporary compressed `.m4a` audio clips for Journal recordings.
///
/// Design goals for 8 GB Apple Silicon Macs:
/// - Stream-writes 16 kHz mono AAC directly to disk during recording (~350 KB/min, ~0 MB RAM).
/// - Retains audio for 12 hours so the user can replay or re-analyze, then deletes it automatically.
enum JournalAudioStore {
    static let retentionSeconds: TimeInterval = 12 * 60 * 60

    static var folder: URL {
        StoreLocation.folder.appendingPathComponent("JournalAudio", isDirectory: true)
    }

    static func prepare() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    static func url(for filename: String) -> URL? {
        guard !filename.isEmpty else { return nil }
        return folder.appendingPathComponent(filename)
    }

    static func existingURL(for filename: String) -> URL? {
        guard let u = url(for: filename), FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u
    }

    static func deleteFile(_ filename: String) {
        guard let u = url(for: filename) else { return }
        try? FileManager.default.removeItem(at: u)
    }

    /// Deletes expired (>12h) journal audio files and clears their references in SwiftData.
    /// Also sweeps any orphaned `.m4a` files in the folder whose modification date is >12h old.
    @MainActor
    static func pruneExpired(in context: ModelContext, now: Date = Date()) {
        let desc = FetchDescriptor<DictationEntry>(predicate: #Predicate { $0.destination == "journal" && $0.audioFilename != "" })
        if let entries = try? context.fetch(desc) {
            var changed = false
            for e in entries {
                let expired = (e.audioExpiresAt ?? e.createdAt.addingTimeInterval(retentionSeconds)) <= now
                let missing = existingURL(for: e.audioFilename) == nil
                if expired || missing {
                    if !missing { deleteFile(e.audioFilename) }
                    e.audioFilename = ""
                    e.audioExpiresAt = nil
                    changed = true
                }
            }
            if changed { try? context.save() }
        }

        // Sweep orphaned files older than retentionSeconds.
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = now.addingTimeInterval(-retentionSeconds)
        for file in files where file.pathExtension.lowercased() == "m4a" {
            let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: file)
            }
        }
    }
}

/// Streams 16 kHz mono Float32 samples into a compressed `.m4a` (AAC) file on a background serial queue.
/// Keeps peak memory near zero even for 15+ minute journal takes.
final class JournalAudioWriter: @unchecked Sendable {
    let filename: String
    let url: URL
    private let queue = DispatchQueue(label: "com.bynd.journal.audio-writer", qos: .utility)
    private let pcmFormat: AVAudioFormat
    private var file: AVAudioFile?
    private var closed = false
    private var framesWritten: Int64 = 0

    init?(id: UUID = UUID(), directory: URL = JournalAudioStore.folder) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "\(id.uuidString).m4a"
        let targetURL = directory.appendingPathComponent(name)
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioSamples.targetRate, channels: 1, interleaved: false) else {
            return nil
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioSamples.targetRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        guard let avFile = try? AVAudioFile(forWriting: targetURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) else {
            return nil
        }
        self.filename = name
        self.url = targetURL
        self.pcmFormat = pcm
        self.file = avFile
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.closed, let file = self.file else { return }
            guard let buf = AVAudioPCMBuffer(pcmFormat: self.pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { src in
                if let dst = buf.floatChannelData?[0], let base = src.baseAddress {
                    memcpy(dst, base, samples.count * MemoryLayout<Float>.size)
                }
            }
            if (try? file.write(from: buf)) != nil {
                self.framesWritten += Int64(samples.count)
            }
        }
    }

    /// Flushes and closes the `.m4a` file. Returns `filename` if at least 0.3s of audio was written.
    func finish() async -> String? {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self else { cont.resume(returning: nil); return }
                self.closed = true
                self.file = nil
                let minFrames = Int64(AudioSamples.targetRate * 0.3)
                if self.framesWritten >= minFrames {
                    cont.resume(returning: self.filename)
                } else {
                    try? FileManager.default.removeItem(at: self.url)
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Cancels and deletes the partial `.m4a` file.
    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.closed = true
            self.file = nil
            try? FileManager.default.removeItem(at: self.url)
        }
    }
}
