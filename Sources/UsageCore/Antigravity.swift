import Foundation

/// Antigravity's subscription quotas, read from its own CLI: `agy -p /usage`.
///
/// The command answers from Antigravity's quota endpoint (`retrieveUserQuotaSummary`);
/// it runs no model turn and saves no conversation (checked 2026-11-30 against agy
/// 1.5.20: three calls in a row left every percentage and the conversation count
/// unchanged, and cli.log shows only loadCodeAssist + retrieveUserQuotaSummary). It
/// still boots the CLI for ~4 s, so it is asked at most every `minInterval`.
///
/// Output is one tab-separated line per (model group, window):
///   Gemini Models <TAB> Weekly Limit Remaining <TAB> 29% <TAB> 2026-12-04T02:45:51Z
/// Percentages are what is *left*; a reset of 1970-01-01 means the window has not
/// started (nothing used yet).
public enum Antigravity {
    public static let provider = "antigravity"
    public static let minInterval: TimeInterval = 600

    /// One model group's windows, as percentages *remaining*.
    public struct Group: Sendable, Equatable {
        public let name: String            // short display name: "Gemini", "Claude·GPT"
        public var weeklyLeft: Double?
        public var weeklyReset: Date?
        public var fiveHourLeft: Double?
        public var fiveHourReset: Date?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastRun = Date.distantPast
    nonisolated(unsafe) private static var inFlight = false
    nonisolated(unsafe) private static var diagnosis = "아직 조회 안 함"
    public static var lastDiagnosis: String { lock.withLock { diagnosis } }
    private static func note(_ s: String) { lock.withLock { diagnosis = s } }

    /// The CLI, if installed. Antigravity's installer puts it in ~/.local/bin.
    public static func binary(home: String = Paths.home) -> String? {
        [home + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// nil when the CLI is missing, signed out, slow, or prints something unexpected;
    /// the caller then keeps showing the last good reading.
    public static func fetch(force: Bool = false) async -> ProviderQuota? {
        guard !Paths.offline, let bin = binary() else { note("agy 없음"); return nil }
        // One CLI at a time: a forced lookup while one is still running just waits for
        // the next round instead of starting a second agy.
        let due: Bool = lock.withLock {
            guard !inFlight, force || Date().timeIntervalSince(lastRun) >= minInterval else { return false }
            lastRun = Date(); inFlight = true; return true
        }
        guard due else { return nil }
        defer { lock.withLock { inFlight = false } }
        guard let out = await run(bin, ["-p", "/usage", "--print-timeout", "30s"], timeout: 40) else {
            note("agy 응답 없음"); return nil
        }
        let groups = parse(out)
        guard let q = quota(groups, at: Date()) else {
            note("읽을 줄 없음: " + String(out.prefix(80))); return nil
        }
        note("ok")
        return q
    }

    /// Tab-separated rows → groups, in the order the CLI lists them.
    public static func parse(_ text: String) -> [Group] {
        var groups: [Group] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard f.count >= 3,
                  let pct = Double(f[2].replacingOccurrences(of: "%", with: "")) else { continue }
            let left = max(0, min(100, pct))
            let reset = f.count >= 4 ? TimeUtil.iso(f[3]).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil } : nil
            let name = shortName(f[0])
            var g = groups.first { $0.name == name } ?? Group(name: name)
            let window = f[1].lowercased()
            if window.hasPrefix("weekly") { g.weeklyLeft = left; g.weeklyReset = reset }
            else if window.hasPrefix("five hour") { g.fiveHourLeft = left; g.fiveHourReset = reset }
            else { continue }
            if let i = groups.firstIndex(where: { $0.name == name }) { groups[i] = g } else { groups.append(g) }
        }
        return groups
    }

    /// The row shows the group closest to running out for the week; the sub-line
    /// names every group, so the headline number is never ambiguous.
    public static func quota(_ groups: [Group], at now: Date) -> ProviderQuota? {
        let weekly = groups.filter { $0.weeklyLeft != nil }
        guard let tight = weekly.min(by: { $0.weeklyLeft! < $1.weeklyLeft! }) else { return nil }
        return ProviderQuota(provider: provider,
                             weeklyPercent: 100 - tight.weeklyLeft!,
                             fiveHourPercent: tight.fiveHourLeft.map { 100 - $0 },
                             resetsAt: tight.weeklyReset, updatedAt: now,
                             parts: groups.map { g in
                                 QuotaPart(name: g.name, weeklyLeft: g.weeklyLeft, weeklyReset: g.weeklyReset,
                                           fiveHourLeft: g.fiveHourLeft, fiveHourReset: g.fiveHourReset)
                             })
    }

    static func shortName(_ s: String) -> String {
        let l = s.lowercased()
        if l.hasPrefix("gemini") { return "Gemini" }
        if l.contains("claude") && l.contains("gpt") { return "Claude·GPT" }
        return s.replacingOccurrences(of: " models", with: "", options: .caseInsensitive)
    }

    /// Runs a command off the caller's thread; nil on non-zero exit or timeout
    /// (the process is killed, so a hung CLI never piles up).
    static func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.currentDirectoryURL = URL(fileURLWithPath: Paths.home)
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: nil); return }
                // Past the limit: ask it to stop, then force it, then close our end of the
                // pipe so the read below returns even if a child still holds the other end.
                let pid = p.processIdentifier
                // The pipe is closed even when agy itself has already exited: a child it
                // left behind can still hold the write end and keep the read open.
                let killer = DispatchWorkItem {
                    if p.isRunning { p.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if p.isRunning { kill(pid, SIGKILL) }
                        try? pipe.fileHandleForReading.close()
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                p.waitUntilExit()
                killer.cancel()
                guard p.terminationReason == .exit, p.terminationStatus == 0 else { cont.resume(returning: nil); return }
                cont.resume(returning: String(data: data, encoding: .utf8))
            }
        }
    }
}

extension Antigravity.Group {
    init(name: String) { self.init(name: name, weeklyLeft: nil, weeklyReset: nil, fiveHourLeft: nil, fiveHourReset: nil) }
}
