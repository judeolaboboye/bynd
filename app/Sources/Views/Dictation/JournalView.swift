import AVFoundation
import SwiftData
import SwiftUI

/// Lightweight single-track player for temporary 12-hour Journal `.m4a` clips.
@MainActor
final class JournalAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = JournalAudioPlayer()

    @Published private(set) var playingID: UUID?
    private var player: AVAudioPlayer?

    func toggle(entryID: UUID, url: URL) {
        if playingID == entryID {
            stop()
            return
        }
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            if p.play() {
                player = p
                playingID = entryID
            }
        } catch {
            DFLog.log("journal", "playback failed: \(error.localizedDescription)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            JournalAudioPlayer.shared.stop()
        }
    }
}

/// Journal: double-tap right ⌥ recordings. Transcribed like Flow, kept here with on-device
/// acoustic emotion & vocal-cue detection.
struct JournalView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var voice = VoiceSettings.shared
    @ObservedObject private var expressions = JournalExpressionService.shared
    @ObservedObject private var player = JournalAudioPlayer.shared
    @Query(filter: #Predicate<DictationEntry> { $0.destination == "journal" },
           sort: \DictationEntry.createdAt, order: .reverse) private var entries: [DictationEntry]
    @State private var query = ""
    @State private var showCues = true

    private var filtered: [DictationEntry] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? entries : entries.filter {
            $0.text.lowercased().contains(q) || $0.annotatedText.lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                NotionHeader(icon: .symbol("book.closed"), title: "Journal",
                             description: "Double-tap right \u{2325}, talk as long as you like, tap right \u{2325} to finish. Voice cues like laughs, sighs, pauses and tone shifts are detected on your Mac.") {
                    EmptyView()
                } below: {
                    HStack(spacing: 8) {
                        InfoChip(text: voice.journalExpressions ? "Voice cues \u{00B7} on this Mac" : "Voice cues \u{00B7} off",
                                 dot: voice.journalExpressions ? DF.thrivingInk : DF.faint)
                        InfoChip(text: "Audio kept 12h")
                    }
                    .padding(.top, 12)
                }
                Hairline().padding(.top, 24)
                if !entries.isEmpty {
                    HStack(spacing: 10) {
                        SearchField(text: $query, prompt: "Search your journal").frame(width: 260)
                        Spacer(minLength: 8)
                        cueControls
                    }
                    .padding(.top, 14)
                }
                if entries.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No journal entries yet").font(DF.font(16, .semibold))
                        Text("Double-tap right \u{2325} to start one.").font(DF.font(15)).foregroundStyle(DF.muted)
                    }
                    .padding(.top, 28)
                } else if filtered.isEmpty {
                    Text("Nothing matches \u{201C}\(query)\u{201D}").font(DF.font(15)).foregroundStyle(DF.muted).padding(.top, 28)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(DictationView.days(filtered), id: \.day) { group in
                            DayHeader(day: group.day, entries: group.entries)
                            ForEach(group.entries) { e in
                                JournalEntryRow(entry: e, showCues: showCues, style: voice.journalCueStyle,
                                                isAnalyzing: expressions.analyzingIDs.contains(e.id) || e.expressionStatus == "analyzing",
                                                isPlaying: player.playingID == e.id)
                            }
                        }
                    }
                }
            }
            .pageColumn()
            .padding(.top, 36).padding(.bottom, 48)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DF.paper)
        .onAppear {
            JournalAudioStore.pruneExpired(in: model.context)
        }
        .onDisappear {
            player.stop()
        }
    }

    private var cueControls: some View {
        HStack(spacing: 4) {
            ForEach(JournalCueStyle.allCases) { style in
                let active = showCues && voice.journalCueStyle == style
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        showCues = true
                        voice.journalCueStyle = style
                    }
                } label: {
                    Text(style.title)
                        .font(DF.font(12, active ? .semibold : .medium))
                        .foregroundStyle(active ? DF.ink : DF.muted)
                        .padding(.horizontal, 9).frame(height: 26)
                        .background(active ? DF.wash : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(style.example)
            }
            Button {
                withAnimation(.snappy(duration: 0.16)) { showCues = false }
            } label: {
                Text("Plain")
                    .font(DF.font(12, !showCues ? .semibold : .medium))
                    .foregroundStyle(!showCues ? DF.ink : DF.muted)
                    .padding(.horizontal, 9).frame(height: 26)
                    .background(!showCues ? DF.wash : .clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Hide inline voice cues")
        }
        .padding(2)
        .background(DF.canvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DF.line))
    }
}

private struct JournalEntryRow: View {
    let entry: DictationEntry
    let showCues: Bool
    let style: JournalCueStyle
    let isAnalyzing: Bool
    let isPlaying: Bool

    @EnvironmentObject var model: AppModel
    @State private var hover = false
    @State private var copied = false
    @State private var moreFrame: CGRect = .zero

    private var audioURL: URL? { JournalAudioStore.existingURL(for: entry.audioFilename) }

    private var cueCount: Int {
        guard !entry.cuesData.isEmpty,
              let payload = try? JSONDecoder().decode(JournalExpressionPayload.self, from: entry.cuesData) else { return 0 }
        return payload.cues.count
    }

    private var displayedText: String {
        JournalExpressionService.displayText(for: entry, showCues: showCues, style: style)
    }

    private var remainingAudioLabel: String? {
        guard audioURL != nil else { return nil }
        let exp = entry.audioExpiresAt ?? entry.createdAt.addingTimeInterval(JournalAudioStore.retentionSeconds)
        let left = exp.timeIntervalSinceNow
        guard left > 0 else { return nil }
        let hrs = Int(ceil(left / 3600))
        return hrs <= 1 ? "<1h left" : "\(hrs)h left"
    }

    private var durationLabel: String? {
        guard entry.seconds >= 1 else { return nil }
        let total = Int(round(entry.seconds))
        if total < 60 { return "\(total)s" }
        let m = total / 60
        let s = total % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "book.closed")
                .font(.system(size: 11))
                .foregroundStyle(DF.muted)
                .frame(width: 22, height: 22)
                .background(DF.wash, in: RoundedRectangle(cornerRadius: 6))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 5) {
                if showCues {
                    Text(JournalCueFormatter.attributedString(for: displayedText, style: style))
                        .font(DF.font(16)).foregroundStyle(DF.ink).textSelection(.enabled)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(entry.text)
                        .font(DF.font(16)).foregroundStyle(DF.ink).textSelection(.enabled)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Text(metaLine).font(DF.font(13)).foregroundStyle(DF.muted)

                    if isAnalyzing {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini).scaleEffect(0.75)
                            Text("Listening for voice cues\u{2026}")
                                .font(DF.font(12)).foregroundStyle(DF.faint)
                        }
                    }

                    if let url = audioURL {
                        Button {
                            JournalAudioPlayer.shared.toggle(entryID: entry.id, url: url)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                                    .font(.system(size: 9))
                                Text(isPlaying ? "Stop" : "Play")
                                    .font(DF.font(12, .medium))
                                if let left = remainingAudioLabel, !isPlaying {
                                    Text("\u{00B7} \(left)")
                                        .font(DF.font(11.5)).foregroundStyle(DF.faint)
                                }
                            }
                            .foregroundStyle(isPlaying ? DF.ink : DF.muted)
                            .padding(.horizontal, 8).frame(height: 22)
                            .background(DF.wash, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Audio is kept on this Mac for 12 hours, then deleted automatically")
                    }
                }
            }

            Spacer(minLength: 8)

            ZStack(alignment: .topTrailing) {
                Text(entry.createdAt.formatted(date: .omitted, time: .shortened))
                    .font(DF.font(13)).foregroundStyle(DF.faint)
                    .monospacedDigit().padding(.top, 2).opacity(hover ? 0 : 1)
                HStack(spacing: 2) {
                    Button { copy(displayedText) } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                        .buttonStyle(.dfIcon(size: 26)).help("Copy")
                    Button {
                        Popups.shared.showMenu(menu, below: moreFrame, width: 200)
                    } label: { Image(systemName: "ellipsis") }
                        .buttonStyle(.dfIcon(size: 26)).popupAnchor($moreFrame).help("More")
                }
                .opacity(hover ? 1 : 0)
            }
            .frame(width: 64, alignment: .topTrailing)
        }
        .padding(.horizontal, 10).padding(.vertical, 10)
        .background(hover ? DF.canvas : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .padding(.horizontal, -10)
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
        .dfContextMenu { menu }
    }

    private var metaLine: String {
        var parts: [String] = ["\(entry.wordCount) words"]
        if let dur = durationLabel { parts.append(dur) }
        if cueCount > 0 { parts.append("\(cueCount) \(cueCount == 1 ? "voice cue" : "voice cues")") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var menu: [DFMenuItem] {
        var items: [DFMenuItem] = [
            .action(showCues && cueCount > 0 ? "Copy with voice cues" : "Copy", icon: "doc.on.doc") { copy(displayedText) },
        ]
        if showCues && cueCount > 0 {
            items.append(.action("Copy plain text", icon: "text.alignleft") { copy(entry.text) })
        }
        if audioURL != nil {
            items.append(.divider)
            items.append(.action("Re-analyze voice cues", icon: "waveform.badge.magnifyingglass") {
                JournalExpressionService.shared.reanalyze(entry)
            })
            items.append(.action("Delete audio now", icon: "speaker.slash") {
                if isPlaying { JournalAudioPlayer.shared.stop() }
                JournalAudioStore.deleteFile(entry.audioFilename)
                entry.audioFilename = ""
                entry.audioExpiresAt = nil
                try? model.context.save()
            })
        }
        items.append(.divider)
        items.append(.action("Delete entry", icon: "trash", destructive: true) {
            if isPlaying { JournalAudioPlayer.shared.stop() }
            if !entry.audioFilename.isEmpty { JournalAudioStore.deleteFile(entry.audioFilename) }
            model.context.delete(entry)
            try? model.context.save()
        })
        return items
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.snappy) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { withAnimation(.snappy) { copied = false } }
    }
}
