import Foundation

struct MonitorAgentUsage: Identifiable {
    struct Limit {
        let remaining: Double
        let reset: Date
        let windowMinutes: Int?
    }

    let id: String
    let name: String
    let sessions: Int?
    let tokens: UInt64?
    var limits: [Limit] = []
}

actor MonitorAgentReader {
    private static let codexMarkers = ["session_meta", "token_count", "task_started", "user_message"].map { Data($0.utf8) }
    private static let claudeMarkers = ["\"assistant\"", "\"user\""].map { Data($0.utf8) }
    private let dates: ISO8601DateFormatter
    private let fallbackDates = ISO8601DateFormatter()
    private let decoder = JSONDecoder()
    private var cached: [URL: (size: Int, modified: Date, result: LogSummary)] = [:]
    private var cachedDay: Date?

    private struct LogSummary {
        var active = false
        var tokens: UInt64?
        var limits: (timestamp: Date, values: [MonitorAgentUsage.Limit])?
    }

    private struct CodexEvent: Decodable {
        struct Payload: Decodable {
            struct Usage: Decodable {
                struct Total: Decodable {
                    let total_tokens: UInt64
                }
                let total_token_usage: Total?
            }
            struct Limits: Decodable {
                struct Window: Decodable {
                    let used_percent: Double
                    let window_minutes: Int?
                    let resets_at: Double?
                }
                let limit_id: String?
                let primary: Window?
                let secondary: Window?
            }
            let type: String?
            let parent_thread_id: String?
            let info: Usage?
            let rate_limits: Limits?
        }
        let timestamp: String
        let type: String
        let payload: Payload
    }

    private struct ClaudeEvent: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input_tokens: UInt64?
                let cache_creation_input_tokens: UInt64?
                let cache_read_input_tokens: UInt64?
                let output_tokens: UInt64?

                var tokens: UInt64 {
                    (input_tokens ?? 0) + (cache_creation_input_tokens ?? 0)
                        + (cache_read_input_tokens ?? 0) + (output_tokens ?? 0)
                }
            }
            let id: String?
            let usage: Usage?
        }
        let timestamp: String
        let type: String
        let message: Message?
    }

    private struct ClaudeLimits: Decodable {
        struct Window: Decodable {
            let used_percentage: Double
            let resets_at: Double
        }
        let five_hour: Window?
        let seven_day: Window?
    }

    init() {
        dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func read(now: Date = .now, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [MonitorAgentUsage] {
        let calendar = Calendar.autoupdatingCurrent
        let day = calendar.startOfDay(for: now)
        if cachedDay != day { cached.removeAll() }
        cachedDay = day
        let environment = ProcessInfo.processInfo.environment
        func config(_ variable: String, fallback: String) -> URL {
            guard let path = environment[variable], path.hasPrefix("/") else { return home.appending(path: fallback) }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let codexRoot = config("CODEX_HOME", fallback: ".codex")
            .appending(path: "sessions")
        let claudeRoot = config("CLAUDE_CONFIG_DIR", fallback: ".claude")
            .appending(path: "projects")

        var used = Set<URL>()
        defer { cached = cached.filter { used.contains($0.key) } }
        var claude = provider("claude", name: "Claude Code", root: claudeRoot, day: day, now: now, used: &used)
        claude.limits = claudeLimits(home: home, now: now)
        return [
            provider("codex", name: "Codex", root: codexRoot, day: day, now: now, used: &used),
            claude
        ]
    }

    private func claudeLimits(home: URL, now: Date) -> [MonitorAgentUsage.Limit] {
        let file = home.appending(path: "Library/Application Support/MacTern/claude-rate-limits.json")
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384), data.count < 16_384,
              let windows = try? decoder.decode(ClaudeLimits.self, from: data) else { return [] }
        return [(windows.seven_day, 10_080), (windows.five_hour, 300)].compactMap { window, minutes in
            guard let window, (0...100).contains(window.used_percentage), window.resets_at.isFinite,
                  window.resets_at > now.timeIntervalSince1970 else { return nil }
            return .init(remaining: 100 - window.used_percentage, reset: Date(timeIntervalSince1970: window.resets_at),
                         windowMinutes: minutes)
        }
    }

    private func provider(_ id: String, name: String, root: URL, day: Date, now: Date,
                          used: inout Set<URL>) -> MonitorAgentUsage {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let manager = FileManager.default
        guard let directories = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else {
            return MonitorAgentUsage(id: id, name: name, sessions: nil, tokens: nil)
        }
        var sessions = 0
        var tokens: UInt64?
        var latest: (timestamp: Date, values: [MonitorAgentUsage.Limit])?
        let cutoff = id == "codex" ? day.addingTimeInterval(-7 * 86_400) : day
        let files: AnySequence<URL>
        if id == "codex", let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: keys,
                                                               options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            files = AnySequence { AnyIterator { enumerator.nextObject() as? URL } }
        } else {
            files = AnySequence(directories.lazy.flatMap {
                (try? manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            })
        }
        for file in files {
            if Task.isCancelled { break }
            guard file.pathExtension == "jsonl",
                  let info = try? file.resourceValues(forKeys: Set(keys)), info.isRegularFile == true,
                  let size = info.fileSize, let modified = info.contentModificationDate, modified >= cutoff else { continue }
            used.insert(file)
            let result: LogSummary
            if let item = cached[file], item.size == size, item.modified == modified {
                result = item.result
            } else {
                result = id == "codex" ? readCodex(file, from: day) : readClaude(file, from: day)
                if !Task.isCancelled { cached[file] = (size, modified, result) }
            }
            if result.active { sessions += 1 }
            if let count = result.tokens { tokens = (tokens ?? 0) + count }
            if let limits = result.limits, latest.map({ limits.timestamp > $0.timestamp }) ?? true { latest = limits }
        }
        return MonitorAgentUsage(id: id, name: name, sessions: sessions,
                                 tokens: tokens ?? (sessions == 0 ? 0 : nil),
                                 limits: latest?.values.filter { $0.reset > now } ?? [])
    }

    private func readCodex(_ file: URL, from day: Date) -> LogSummary {
        var result = LogSummary()
        var previous: UInt64?
        var existedBeforeToday = false
        var childSession = false
        forEachLine(in: file) { line in
            guard Self.codexMarkers.contains(where: { line.range(of: $0) != nil }),
                  let event = try? decoder.decode(CodexEvent.self, from: line),
                  let date = parseDate(event.timestamp) else { return }
            if event.type == "session_meta" {
                existedBeforeToday = date < day
                childSession = event.payload.parent_thread_id != nil
            }
            guard event.type == "session_meta" || (event.type == "event_msg"
                    && ["token_count", "task_started", "user_message"].contains(event.payload.type ?? "")) else { return }
            if date >= day && !childSession { result.active = true }
            if event.payload.type == "token_count", let total = event.payload.info?.total_token_usage?.total_tokens {
                if date >= day {
                    if let previous, total >= previous {
                        result.tokens = (result.tokens ?? 0) + (total - previous)
                    } else if previous == nil, !existedBeforeToday {
                        result.tokens = (result.tokens ?? 0) + total
                    }
                }
                previous = total
            }
            if let limits = event.payload.rate_limits, limits.limit_id == nil || limits.limit_id == "codex" {
                let windows = [limits.primary, limits.secondary].compactMap { $0 }.compactMap { window -> MonitorAgentUsage.Limit? in
                    guard let reset = window.resets_at, reset.isFinite, (0...100).contains(window.used_percent) else { return nil }
                    return .init(remaining: 100 - window.used_percent, reset: Date(timeIntervalSince1970: reset),
                                 windowMinutes: window.window_minutes)
                }
                if !windows.isEmpty, result.limits.map({ date >= $0.timestamp }) ?? true {
                    result.limits = (date, windows.sorted { ($0.windowMinutes ?? 0) > ($1.windowMinutes ?? 0) })
                }
            }
        }
        return result
    }

    private func readClaude(_ file: URL, from day: Date) -> LogSummary {
        var result = LogSummary()
        var messages: [String: UInt64] = [:]
        forEachLine(in: file) { line in
            guard Self.claudeMarkers.contains(where: { line.range(of: $0) != nil }),
                  let event = try? decoder.decode(ClaudeEvent.self, from: line),
                  ["assistant", "user"].contains(event.type), let date = parseDate(event.timestamp),
                  date >= day else { return }
            result.active = true
            if event.type == "assistant", let id = event.message?.id, let usage = event.message?.usage {
                messages[id] = max(messages[id] ?? 0, usage.tokens)
            }
        }
        if !messages.isEmpty { result.tokens = messages.values.reduce(0, +) }
        return result
    }

    private func parseDate(_ string: String) -> Date? {
        dates.date(from: string) ?? fallbackDates.date(from: string)
    }

    private func forEachLine(in file: URL, handle: (Data) -> Void) {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? reader.close() }
        let maximum = 256 * 1024
        var carry = Data()
        var skipping = false
        while !Task.isCancelled, let data = try? reader.read(upToCount: maximum), !data.isEmpty {
            var position = data.startIndex
            for end in data.indices where data[end] == 10 {
                if !skipping, carry.count + end - position <= maximum {
                    if carry.isEmpty { handle(data[position..<end]) }
                    else {
                        carry.append(data[position..<end])
                        handle(carry)
                    }
                }
                carry.removeAll(keepingCapacity: true)
                skipping = false
                position = end + 1
            }
            if !skipping, carry.count + data.endIndex - position <= maximum {
                carry.append(data[position...])
            } else {
                carry.removeAll(keepingCapacity: true)
                skipping = true
            }
        }
        if !skipping, !carry.isEmpty, !Task.isCancelled { handle(carry) }
    }
}
