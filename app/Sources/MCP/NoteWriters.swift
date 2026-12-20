import Foundation
import SwiftData

/// Who can write a meeting's notes (and answer Guide): the AI CLIs on this Mac, each on the user's own plan.
enum NoteWriterKind: String, CaseIterable, Identifiable, Sendable {
    case antigravity, gemini, claude, codex
    var id: String { rawValue }
    var title: String {
        switch self {
        case .antigravity: "Antigravity"
        case .gemini: "Gemini CLI"
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }
    var command: String {
        switch self {
        case .antigravity: "agy"
        case .gemini: "gemini"
        case .claude: "claude"
        case .codex: "codex"
        }
    }
    var plan: String {
        switch self {
        case .antigravity: "your Google / Antigravity plan"
        case .gemini: "your Google account"
        case .claude: "your Claude plan"
        case .codex: "your ChatGPT plan"
        }
    }
    /// Brand tile in Resources/Brand.
    var logo: String {
        switch self {
        case .antigravity: "ai-antigravity"
        case .gemini: "ai-gemini"
        case .claude: "ai-claude"
        case .codex: "ai-chatgpt"
        }
    }
    var installHint: String {
        switch self {
        case .antigravity: "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        case .gemini: "npm i -g @google/gemini-cli"
        case .claude: "npm i -g @anthropic-ai/claude-code"
        case .codex: "npm i -g @openai/codex"
        }
    }
}

/// Writes a meeting's notes once the meeting is saved, so nobody has to paste the "Create notes"
/// prompt. Runs Claude Code, Codex or Gemini CLI headless on this Mac, signed in with the user's own
/// plan, and lets it reach only Bynd's MCP tools for reading and updating meetings.
@MainActor
final class NoteWriters: ObservableObject {
    static let shared = NoteWriters()

    /// Meetings being written right now.
    @Published private(set) var running: Set<UUID> = []
    /// Why the last try failed, per meeting.
    @Published private(set) var errors: [UUID: String] = [:]
    /// Where each CLI lives; missing until looked up, "" when it isn't installed.
    @Published private(set) var paths: [NoteWriterKind: String] = [:]
    @Published private(set) var lookedUp = false

    static let enabledKey = "notes.auto"
    static let writerKey = "notes.writer"
    var autoEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey); objectWillChange.send() }
    }

    /// The writer the user picked, if any.
    var preferred: NoteWriterKind? {
        get { UserDefaults.standard.string(forKey: Self.writerKey).flatMap(NoteWriterKind.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: Self.writerKey); objectWillChange.send() }
    }

    func isInstalled(_ k: NoteWriterKind) -> Bool {
        !(paths[k] ?? "").isEmpty
    }

    /// The picked writer if it's ready, else the first one found.
    var active: NoteWriterKind? {
        if let p = preferred, isInstalled(p) { return p }
        return NoteWriterKind.allCases.first(where: isInstalled)
    }

    var available: Bool { active != nil }

    private init() { Task { await locateAll() } }

    /// What the writer is asked to do: the same prompt the Create notes button copies.
    static func prompt(for note: MeetingNote) -> String {
        """
        Use the Bynd MCP to create the notes for my meeting "\(note.title)" (\(note.startedAt.formatted(date: .abbreviated, time: .shortened)), id \(note.id.uuidString)).

        1. Call get_meeting with that id. Read the whole transcript and my own notes.
        2. Fix the transcript: correct mis-heard words, names, product names and jargon, and wrong speaker labels (You is me, Them is the call). Use my notes and the rest of the conversation for context. Don't add anything that wasn't said. Save the fixes with update_meeting transcript_edits, using the #numbers from get_meeting.
        3. Write Granola-style notes and save them with one update_meeting call:
           - title: short and specific, 2 to 6 words, from what was discussed.
           - notes: 2 to 6 topic sections in meeting order, each "### Short topic" then 2 to 6 terse "- " bullets. Fragments, not sentences. Keep names, numbers, dates, prices and decisions exact. Build the sections around what I wrote in my notes.
           - End the notes with a "### Next steps" section: one clear task per bullet, starting with a verb, with owner and date only if they were said. Skip it if nothing was agreed.
           - summary: 1 to 3 short lines with the gist.
           Leave my own notes alone.
        4. Reply with a two-line recap of what you changed.
        """
    }

    /// Called when a meeting is saved: writes its notes if that's switched on and there's something to write from.
    func meetingSaved(_ note: MeetingNote) {
        guard autoEnabled, note.notesMarkdown.isEmpty, !note.transcriptData.isEmpty else { return }
        run(note)
    }

    /// Meetings waiting their turn: one meeting's notes at a time.
    private var queue: [(id: UUID, prompt: String)] = []
    private var busy = false

    /// Queues the active writer on this meeting. Its notes appear in Bynd as soon as it saves them over MCP.
    func run(_ note: MeetingNote) {
        let id = note.id
        guard !running.contains(id) else { return }
        guard active != nil else {
            errors[id] = "Install Antigravity, Gemini CLI, Claude Code or Codex to write notes on your own plan."
            return
        }
        guard MCPServer.shared.isRunning else { errors[id] = "Bynd\u{2019}s MCP server is off (Settings \u{203A} MCP)."; return }
        errors[id] = nil
        running.insert(id)
        queue.append((id, Self.prompt(for: note)))
        next()
    }

    private func next() {
        guard !busy, !queue.isEmpty, let kind = active else { return }
        guard let path = paths[kind] else { return }
        busy = true
        let (id, prompt) = queue.removeFirst()
        DFLog.log("notes", "\(kind.title) writing notes for \(id.uuidString) (\(queue.count) waiting)")
        let job = Self.job(kind, prompt: prompt, url: MCPSettingsTab.url)
        Task.detached(priority: .utility) {
            let outcome = Self.execute(kind, path, job.args, cwd: job.cwd)
            await MainActor.run {
                let me = NoteWriters.shared
                me.running.remove(id)
                // A clean exit isn't proof: a CLI that never reached update_meeting still exits 0.
                var outcome = outcome
                if case .success = outcome, me.notesMissing(id) {
                    outcome = .failure("\(kind.title) finished without saving notes. Try again, or pick another writer in Settings.")
                }
                if case .failure(let reason) = outcome {
                    me.errors[id] = reason
                    DFLog.log("notes", "\(kind.title) failed for \(id.uuidString): \(reason)")
                } else {
                    DFLog.log("notes", "\(kind.title) wrote notes for \(id.uuidString)")
                }
                me.busy = false
                me.next()
            }
        }
    }

    private func notesMissing(_ id: UUID) -> Bool {
        let context = AppModel.shared.context
        context.processPendingChanges()
        let note = try? context.fetch(FetchDescriptor<MeetingNote>(predicate: #Predicate { $0.id == id })).first
        return note?.notesMarkdown.isEmpty ?? false
    }

    /// The command line for each CLI, with only Bynd's meeting tools reachable.
    nonisolated static func job(_ kind: NoteWriterKind, prompt: String, url: String) -> (args: [String], cwd: URL) {
        let tmp = FileManager.default.temporaryDirectory
        switch kind {
        case .antigravity:
            // Antigravity CLI shares your local Antigravity / Google AI Pro sign-in and reads HTTP MCP
            // servers from ~/.gemini/config/mcp_config.json. Ensure Bynd's local MCP server is registered.
            ensureAntigravityMCP(url: url)
            let dir = tmp.appendingPathComponent("bynd-agy", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return (["-p", prompt,
                     "--output-format", "json",
                     "--dangerously-skip-permissions",
                     "--disable-slash-commands",
                     "--print-timeout", "15m"], dir)
        case .claude:
            let mcp = #"{"mcpServers":{"bynd":{"type":"http","url":"\#(url)"}}}"#
            return (["-p", prompt,
                     "--mcp-config", mcp, "--strict-mcp-config",
                     "--allowedTools", "mcp__bynd__get_meeting mcp__bynd__update_meeting",
                     "--model", "sonnet", "--output-format", "json"], tmp)
        case .codex:
            // Headless Codex refuses MCP calls that would need a prompt, so Bynd's tools are pre-approved.
            // The sandbox stays read-only for everything else.
            return (["exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only",
                     "-c", #"mcp_servers.bynd.url="\#(url)""#,
                     "-c", #"mcp_servers.bynd.default_tools_approval_mode="approve""#,
                     "-c", #"approval_policy="never""#,
                     prompt], tmp)
        case .gemini:
            // Gemini reads MCP servers from .gemini/settings.json in its working folder. Shell and file
            // tools are switched off, so auto-approving only lets it use Bynd's meeting tools.
            let dir = tmp.appendingPathComponent("bynd-gemini", isDirectory: true)
            let cfg = dir.appendingPathComponent(".gemini", isDirectory: true)
            try? FileManager.default.createDirectory(at: cfg, withIntermediateDirectories: true)
            let settings = #"{"mcpServers":{"bynd":{"httpUrl":"\#(url)","trust":true}},"excludeTools":["run_shell_command","write_file","replace","web_fetch"]}"#
            try? settings.write(to: cfg.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
            // Gemini drops yolo back to prompting in an untrusted folder; --skip-trust trusts only this temp folder, this run.
            return (["-p", prompt, "--approval-mode", "yolo", "--skip-trust", "--allowed-mcp-server-names", "bynd", "-o", "json"], dir)
        }
    }

    /// Ensures Bynd's local HTTP MCP server is registered in ~/.gemini/config/mcp_config.json for Antigravity.
    nonisolated static func ensureAntigravityMCP(url: String) {
        let cfgDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config", isDirectory: true)
        let cfgFile = cfgDir.appendingPathComponent("mcp_config.json")
        try? FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: cfgFile),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = parsed
        }
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        if let existing = servers["bynd"] as? [String: Any],
           existing["serverUrl"] as? String == url,
           (existing["disabled"] as? Bool) != true {
            return
        }
        servers["bynd"] = ["serverUrl": url, "disabled": false]
        root["mcpServers"] = servers
        if let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: cfgFile, options: .atomic)
        }
    }

    /// Directories to search for CLI binaries (and put on PATH when spawning them).
    /// Native installers and nvm Node versions go before Homebrew so Node-based CLIs (like Gemini CLI)
    /// find a working `node` even if Homebrew's system node is broken or missing.
    nonisolated static func cliSearchPaths() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["\(home)/.gemini/bin", "\(home)/.local/bin", "\(home)/.claude/local"]
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmRoot) {
            for v in versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                let bin = "\(nvmRoot)/\(v)/bin"
                if FileManager.default.fileExists(atPath: bin) { dirs.append(bin) }
            }
        }
        dirs += ["\(home)/.npm-global/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return dirs
    }

    /// Clean subprocess environment with full CLI PATH and stripped parent Claude session overrides.
    nonisolated static func cliEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDE") || key == "ANTHROPIC_BASE_URL" || key == "ANTHROPIC_AUTH_TOKEN" {
            env[key] = nil
        }
        var pathParts = cliSearchPaths()
        pathParts.append(env["PATH"] ?? "/usr/bin:/bin")
        env["PATH"] = pathParts.joined(separator: ":")
        return env
    }

    enum Outcome { case success, failure(String) }

    /// Runs the CLI and waits (up to 15 minutes). A GUI app gets a bare PATH, so native installers,
    /// nvm, Homebrew and npm folders go first.
    nonisolated private static func execute(_ kind: NoteWriterKind, _ path: String, _ args: [String], cwd: URL) -> Outcome {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = cliEnvironment()
        p.currentDirectoryURL = cwd
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failure("Couldn\u{2019}t start \(kind.title): \(error.localizedDescription)") }
        let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15 * 60, execute: timeout)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        timeout.cancel()
        return outcome(kind, status: p.terminationStatus, stdout: data, stderr: errText)
    }

    /// Extracts a JSON object from stdout even if a CLI prints banner/log lines before single- or multi-line JSON.
    nonisolated static func parseJSONEnvelope(_ stdout: Data) -> [String: Any]? {
        if let json = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] { return json }
        let raw = String(decoding: stdout, as: UTF8.self)
        if let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
           let d = String(raw[start...end]).data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            return json
        }
        for line in raw.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
                  let d = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            return json
        }
        return nil
    }

    nonisolated static func outcome(_ kind: NoteWriterKind, status: Int32, stdout: Data, stderr: String) -> Outcome {
        // Antigravity: `{ "status": "SUCCESS"|"ERROR", "response": "...", "error": "..." }`
        // Claude: `{ "is_error": Bool, "result": String }`
        // Gemini: `{ "response": "...", "error": {...} }`
        if let json = parseJSONEnvelope(stdout) {
            if let st = json["status"] as? String, st.uppercased() != "SUCCESS" {
                let errMsg = (json["error"] as? String) ?? ""
                let l = errMsg.lowercased()
                if l.contains("auth") || l.contains("login") || l.contains("sign in") {
                    return .failure("\(kind.title) isn\u{2019}t signed in on this Mac. Open Terminal and run `\(kind.command) login`, then try again.")
                }
                return .failure(errMsg.isEmpty ? "\(kind.title) stopped (\(st))." : String(errMsg.prefix(200)))
            }
            if json["is_error"] as? Bool == true {
                let result = (json["result"] as? String) ?? ""
                let l = result.lowercased()
                if l.contains("login") || l.contains("logged in") || l.contains("api key") {
                    return .failure("\(kind.title) isn\u{2019}t signed in on this Mac. Open Terminal, run `\(kind.command)`, type /login, then Try again.")
                }
                return .failure(result.isEmpty ? "\(kind.title) stopped with an error." : String(result.prefix(200)))
            }
            if let e = json["error"] as? [String: Any], let m = e["message"] as? String { return .failure(String(m.prefix(200))) }
            if let e = json["error"] as? String, !e.isEmpty { return .failure(String(e.prefix(200))) }
        }
        if status == 0 { return .success }
        let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = reason.lowercased()
        if lower.contains("login") || lower.contains("auth") || lower.contains("sign in") {
            let cmd = kind == .antigravity ? "agy login" : kind.command
            return .failure("\(kind.title) isn\u{2019}t signed in. Run `\(cmd)` in Terminal once to sign in.")
        }
        return .failure(reason.isEmpty ? "\(kind.title) stopped (exit \(status))." : String(reason.suffix(200)))
    }

    /// Finds each CLI in the usual places, then asks a login shell (which has the user's PATH).
    func locateAll() async {
        let searchDirs = Self.cliSearchPaths()
        var found: [NoteWriterKind: String] = [:]
        for k in NoteWriterKind.allCases {
            let c = k.command
            let known = searchDirs.map { "\($0)/\(c)" }
            if let hit = known.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { found[k] = hit; continue }
            found[k] = await Task.detached(priority: .utility) { () -> String in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", "command -v \(c)"]
                let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
                guard (try? p.run()) != nil else { return "" }
                let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
        }
        paths = found
        lookedUp = true
    }
}
