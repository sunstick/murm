import Carbon.HIToolbox
import Foundation

enum DictationMode: String, CaseIterable, Identifiable {
    case raw
    case clean

    var id: String { rawValue }
    var label: String {
        switch self {
        case .raw: return "Raw (Fast)"
        case .clean: return "Clean (LLM)"
        }
    }
}

enum LLMModelOption: String, CaseIterable, Identifiable {
    case gemma4E4B = "gemma-4-E4B-it-Q4_K_M.gguf"
    case qwen3_4B = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gemma4E4B: return "Gemma 4 E4B (5 GB)"
        case .qwen3_4B: return "Qwen3-4B (2.5 GB)"
        }
    }

    var repo: String {
        switch self {
        case .gemma4E4B: return "unsloth/gemma-4-E4B-it-GGUF"
        case .qwen3_4B: return "unsloth/Qwen3-4B-Instruct-2507-GGUF"
        }
    }

    var file: String { rawValue }

    static func matching(file: String) -> LLMModelOption? {
        let name = URL(fileURLWithPath: file).lastPathComponent
        return allCases.first { $0.file.caseInsensitiveCompare(name) == .orderedSame }
    }
}

enum StyleOption: String, CaseIterable, Identifiable {
    case auto
    case `default`
    case chat
    case email
    case code

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto (by App)"
        case .default: return "Default"
        case .chat: return "Chat"
        case .email: return "Email"
        case .code: return "Code"
        }
    }
}

enum LongSilenceTimeoutOption: Int, CaseIterable, Identifiable {
    case off = 0
    case thirtySeconds = 30
    case oneMinute = 60
    case threeMinutes = 180
    case fiveMinutes = 300

    var id: Int { rawValue }

    var seconds: Double {
        Double(rawValue)
    }

    var label: String {
        switch self {
        case .off: return "Off"
        case .thirtySeconds: return "30s"
        case .oneMinute: return "1 min"
        case .threeMinutes: return "3 min"
        case .fiveMinutes: return "5 min"
        }
    }
}

enum HotkeyChoice: String, CaseIterable, Identifiable {
    case optionSpace
    case controlSpace
    case rightOption
    case fnKey
    case rightCommand

    var id: String { rawValue }

    /// Carbon RegisterEventHotKey combos work with ZERO Accessibility / Input Monitoring permissions.
    var requiresAccessibility: Bool {
        switch self {
        case .optionSpace, .controlSpace:
            return false
        case .rightOption, .fnKey, .rightCommand:
            return true
        }
    }

    var label: String {
        switch self {
        case .optionSpace: return "Option + Space (⌥␣ · No AX)"
        case .controlSpace: return "Control + Space (⌃␣ · No AX)"
        case .rightOption: return "Right Option (⌥)"
        case .fnKey: return "Fn / Globe (🌐)"
        case .rightCommand: return "Right Command (⌘)"
        }
    }

    var shortHint: String {
        switch self {
        case .optionSpace: return "⌥ + Space (+⇧ Command)"
        case .controlSpace: return "⌃ + Space (+⇧ Command)"
        case .rightOption: return "Right ⌥ (+⇧ Command)"
        case .fnKey: return "Fn (+⇧ Command)"
        case .rightCommand: return "Right ⌘ (+⇧ Command)"
        }
    }

    /// Virtual key code used by CGEventTap (single-modifier choices).
    var keyCode: Int64 {
        switch self {
        case .optionSpace, .controlSpace: return Int64(kVK_Space)
        case .rightOption: return 61
        case .fnKey: return 63
        case .rightCommand: return 54
        }
    }

    /// Carbon modifier mask used by RegisterEventHotKey (zero-permission combo choices).
    var carbonModifiers: UInt32 {
        switch self {
        case .optionSpace: return UInt32(optionKey)
        case .controlSpace: return UInt32(controlKey)
        default: return 0
        }
    }
}

enum HUDPhase: Equatable {
    case hidden
    case recording(isCommand: Bool, style: String)
    case finalizing(isCommand: Bool)
    case longRecording(isPaused: Bool)
    case longFinalizing
    case done(summary: String)
    case error(message: String)
}

struct TranscriptSegment: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let startS: Double
    let endS: Double
    let text: String

    var timestampRangeLabel: String {
        "\(Self.formatTimestamp(startS)) - \(Self.formatTimestamp(endS))"
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

struct LongRecordingRecord: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    let createdAt: Double
    var updatedAt: Double
    var durationS: Double
    var status: String
    let audioPath: String
    let markdownPath: String
    var segments: [TranscriptSegment]
    var rawText: String
    var cleanText: String?
    var asrModel: String
    var llmModel: String?

    var formattedDuration: String {
        TranscriptSegment.formatTimestamp(durationS)
    }

    var createdDate: Date {
        Date(timeIntervalSince1970: createdAt)
    }

    var isLive: Bool {
        status == "recording" || status == "paused"
    }

    /// Strips unsupported Unicode control scalars (NUL, ESC, DEL, C0/C1) and normalizes
    /// all whitespace/newline scalars to single spaces, trimming leading/trailing spaces.
    /// Preserves Unicode text, CJK, accents, emoji, ZWJ (`U+200D`), and variation selectors.
    static func sanitizeTitleScalars(_ raw: String) -> String {
        var cleaned = String.UnicodeScalarView()
        cleaned.reserveCapacity(raw.unicodeScalars.count)
        let space: Unicode.Scalar = " "
        var lastWasSpace = true
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace || CharacterSet.newlines.contains(scalar) {
                if !lastWasSpace {
                    cleaned.append(space)
                    lastWasSpace = true
                }
            } else if scalar.properties.generalCategory == .control {
                continue
            } else {
                cleaned.append(scalar)
                lastWasSpace = false
            }
        }
        if lastWasSpace, !cleaned.isEmpty {
            cleaned.removeLast()
        }
        return String(cleaned)
    }

    /// Returns a non-empty sanitized single-line title, or `nil` if empty after sanitization.
    static func normalizedTitle(_ raw: String) -> String? {
        let sanitized = sanitizeTitleScalars(raw)
        return sanitized.isEmpty ? nil : sanitized
    }

    func renderMarkdown() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let createdStr = df.string(from: createdDate)
        let audioFile = URL(fileURLWithPath: audioPath).lastPathComponent
        let sanitizedTitle = Self.sanitizeTitleScalars(title)
        let safeYAMLTitle = sanitizedTitle
            .replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal)

        var lines: [String] = [
            "---",
            "id: \(id)",
            "title: \"\(safeYAMLTitle)\"",
            "created_at: \(createdStr)",
            "duration: \(formattedDuration)",
            "status: \(status)",
            "audio: \(audioFile)",
        ]
        if !asrModel.isEmpty {
            lines.append("asr_model: \(asrModel)")
        }
        if let llmModel, !llmModel.isEmpty {
            lines.append("llm_model: \(llmModel)")
        }
        lines.append("---")
        lines.append("")
        lines.append("# \(sanitizedTitle)")
        lines.append("")

        if let cleaned = cleanText?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
            lines.append("## Cleaned Transcript")
            lines.append("")
            lines.append(cleaned)
            lines.append("")
        }

        lines.append("## Transcript")
        lines.append("")
        if !segments.isEmpty {
            for seg in segments {
                let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                lines.append("- `[\(seg.timestampRangeLabel)]` \(text)")
            }
        } else {
            let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRaw.isEmpty {
                lines.append(trimmedRaw)
            } else {
                lines.append("_No speech transcribed yet._")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}

struct DictionaryEntry: Decodable, Identifiable, Equatable {
    let term: String
    let note: String
    var id: String { term }
}

struct SnippetEntry: Decodable, Identifiable, Equatable {
    let trigger: String
    let expansion: String
    var id: String { trigger }
}

// MARK: - Native Runtime Telemetry & History Models

struct ProcessMem: Decodable {
    let rss_mb: Double?
    let footprint_mb: Double?
}

struct WorkerStatus: Decodable {
    let state: String
    let model: String
    let pid: Int?
    let port: Int?
    let idle_s: Double?
    let memory: ProcessMem
}

struct DaemonInfo: Decodable {
    let pid: Int
    let uptime_s: Double
    let socket: String
    let http_url: String?
    let memory: ProcessMem
}

struct DaemonStatusResponse: Decodable {
    let daemon: DaemonInfo
    let asr: WorkerStatus
    let llm: WorkerStatus
    let combined_footprint_mb: Double
    let dictionary_terms: Int
    let snippets_count: Int?
}

struct HistoryItem: Decodable, Identifiable {
    let id: Int
    let created_at: Double
    let source: String
    let mode: String
    let duration_s: Double?
    let raw_text: String
    let clean_text: String
    let timings_ms: [String: AnyCodableValue]?
}

enum AnyCodableValue: Decodable {
    case double(Double)
    case int(Int)
    case bool(Bool)
    case string(String)
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else { self = .null }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }
}
