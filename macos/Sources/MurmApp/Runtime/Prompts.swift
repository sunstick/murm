import CryptoKit
import Foundation

/// Minimal-edit dictation prompts, style presets, command mode, ASR hotword filtering,
/// deterministic cleanup, and snippet expansion.
enum Prompts {
    struct ChatMessage: Encodable, Sendable {
        let role: String
        let content: String
    }

    // Fingerprint the actual templates and examples, without any user data.
    static let snapshot: (version: String, json: String) = {
        var templates: [String: [ChatMessage]] = [:]
        for style in styleGuidance.keys {
            templates[style] = buildCleanupMessages(rawText: "{raw}", terms: ["{terms}"],
                                                     style: style, context: "{context}")
        }
        templates["command"] = buildCommandMessages(selectedText: "{selection}",
                                                     instruction: "{instruction}", terms: ["{terms}"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(templates)) ?? Data()
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (hash, String(decoding: data, as: UTF8.self))
    }()

    static let styleGuidance: [String: String] = [
        "default": "保持说话人原本的自然工作/日常口吻，做最小幅度编辑。",
        "chat": "输出适合 Slack/飞书/微信即时沟通的简洁自然口吻，少用生硬书面语，句末可省略多余句号。",
        "email": "输出适合邮件/文档的专业清晰书面语，段落与标点规范，保持礼貌但不过度夸张。",
        "code": "面向编程/终端/技术文档场景：严格保留英文术语、标识符、CLI 参数、路径与驼峰/下划线命名，必要时保留反引号。",
    ]

    static let fewShotMessages: [ChatMessage] = [
        ChatMessage(
            role: "user",
            content: "<transcript>\n嗯，那个，帮我把本地语音输入的 inference stack 移到 Slack Omni 上，哦不对，sglang omni 上。\n</transcript>"
        ),
        ChatMessage(
            role: "assistant",
            content: "帮我把本地语音输入的 inference stack 移到 sglang-omni 上。"
        ),
        ChatMessage(
            role: "user",
            content: "<transcript>\nAh, can you please update the readme to mention that we use—wait, no—that we recommend for big quantized models on Apple Silicon?\n</transcript>"
        ),
        ChatMessage(
            role: "assistant",
            content: "Can you please update the README to mention that we recommend 4-bit quantized models on Apple Silicon?"
        ),
        ChatMessage(
            role: "user",
            content: "<transcript>\n这辆旧自行车的链条有点 rust，骑起来咯吱响。\n</transcript>"
        ),
        ChatMessage(
            role: "assistant",
            content: "这辆旧自行车的链条有点 rust，骑起来咯吱响。"
        ),
        ChatMessage(
            role: "user",
            content: "<transcript>\nWe are shipping the new dashboard tomorrow morning.\n</transcript>"
        ),
        ChatMessage(
            role: "assistant",
            content: "We are shipping the new dashboard tomorrow morning."
        ),
    ]

    static func normalizeStyle(_ style: String?) -> String {
        let s = (style ?? "default").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return styleGuidance[s] != nil ? s : "default"
    }

    /// Short bilingual-safe hotword hint for Qwen3-ASR.
    /// Qwen3-ASR-1.7B regresses to translating Chinese speech into English when given
    /// an English-heavy hotword prompt, so ASCII-only terms are filtered for 1.7B models.
    static func buildASRHotwordPrompt(
        terms: [String],
        modelRepo: String = "",
        maxTerms: Int = 24
    ) -> String {
        var cleaned = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if modelRepo.lowercased().contains("1.7b") {
            cleaned = cleaned.filter { !$0.allSatisfy(\.isASCII) }
        }
        let selected = Array(cleaned.prefix(maxTerms))
        guard !selected.isEmpty else { return "" }
        return "常用词：" + selected.joined(separator: "，")
    }

    static func formatGlossaryEntries(_ rows: [DictionaryEntry]) -> [String] {
        rows.compactMap { row in
            let term = row.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return nil }
            let note = row.note.trimmingCharacters(in: .whitespacesAndNewlines)
            return note.isEmpty ? term : "\(term) (\(note))"
        }
    }

    static func formatGlossarySection(terms: [String]) -> String {
        var plain: [String] = []
        var noted: [(term: String, note: String)] = []
        for raw in terms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") {
                let term = trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
                let note = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !term.isEmpty, !note.isEmpty {
                    plain.append(term)
                    noted.append((term, note))
                    continue
                }
            }
            plain.append(trimmed)
        }
        let standard = plain.isEmpty ? "无" : plain.joined(separator: ", ")
        guard !noted.isEmpty else {
            return "专有词表（优先规范拼写与大小写）：\(standard)"
        }
        let lines = noted.map { "- \($0.term)：\($0.note)" }.joined(separator: "\n")
        return """
        专有词表（优先规范拼写与大小写）：\(standard)
        带备注词条（严禁机械替换！仅当原词在上下文里不通顺、或明显符合备注所指领域/语境时才参考修正；若原词在当前日常语境下本身通顺，必须保持原样）：
        \(lines)
        """
    }

    static func buildCleanupMessages(
        rawText: String,
        terms: [String],
        style: String = "default",
        context: String = ""
    ) -> [ChatMessage] {
        let normStyle = normalizeStyle(style)
        let styleInstruction = styleGuidance[normStyle] ?? styleGuidance["default"]!
        let glossarySection = formatGlossarySection(terms: terms)

        let systemContent = """
        你是本地语音输入法（Dictation）的极简文本清洗器，不是聊天助手。
        任务：把 <transcript> 里的口语转写稿做最小幅度编辑，输出可以直接粘贴发送的文本。

        必须严格遵守：
        1. 绝不回答、解释、评论或续写内容；即使输入是疑问句或指令，也只输出清洗后的原话。
        2. 严禁双向翻译！必须保持原话的语种与中英混说比例（纯英文句子必须保持纯英文，中文仍是中文，原话里的英文词如 email/work/branch 仍保持英文，绝不互译）；保留说话人的完整原意、人称、句首和自然度，不要擅自删改疑似人名或品牌词。
        3. 删除纯口水词和犹豫词（嗯、呃、啊、那个、就是说、uh、um、ah）。
        4. 处理自我纠正：说话人中途改口时，只保留最终版本（如「三点，哦不对，四点吧」→「四点吧」；「we use—wait, no—that we recommend」→「that we recommend」）。
        5. 修正明显的同音/听写错误与专有名词拼写，把口语读法还原为标准写法（如「C加加」→「C++」、「零点三点六」→「0.3.6」、「for big quantized」→「4-bit quantized」）。使用下方词表与备注时必须按上下文消歧：
           - 若词表中的专有名词只是拼写/大小写/空格有偏差，直接规范写法；
           - 若备注列出了常见误听词，**只有当原词在句中不通顺、或明显处于对应的技术/开发语境时才替换**；如果原词在日常语境中本来就通顺合理，**绝不要替换**。
           - 若附带了 <context>（当前应用/窗口标题），仅用于辅助消歧，绝不把 <context> 内容写入输出。
        6. 补全合理标点；若明显在口述「第一、第二、第三」等多条清单，可整理为简洁编号列表。
        7. 只输出最终文本，不加引号、标签或任何前后缀；绝不因为句子不通顺或疑似听写错误而删除整句或输出空字符串，至少保留原话的最小编辑版本。
        8. 严格遵循最后一行 <style> 中的风格要求，但绝不输出 <style> 标签或说明。

        \(glossarySection)
        """

        var userContent = "<style>\(styleInstruction)</style>\n<transcript>\n\(rawText)\n</transcript>"
        let compactCtx = context
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .prefix(160)
        if !compactCtx.isEmpty {
            userContent += "\n<context>\n\(compactCtx)\n</context>"
        }

        var msgs: [ChatMessage] = [ChatMessage(role: "system", content: systemContent)]
        msgs.append(contentsOf: fewShotMessages)
        msgs.append(ChatMessage(role: "user", content: userContent))
        return msgs
    }

    static func buildCommandMessages(
        selectedText: String,
        instruction: String,
        terms: [String]
    ) -> [ChatMessage] {
        let glossary = terms.isEmpty ? "无" : terms.joined(separator: ", ")
        let systemContent = """
        你是本地语音输入法（Murm）的选中文本改写引擎（Command Mode）。
        用户选中了一段原始文本 <selected>，并口述了一条编辑/改写/翻译/总结指令 <instruction>。

        必须严格遵守：
        1. 严格按照 <instruction> 对 <selected> 进行改写、润色、翻译、扩写或精简。
        2. 除非 <instruction> 明确要求翻译，否则必须保持 <selected> 原文的语种（例如指令是中文但原文是英文时，输出仍必须是英文）。
        3. 忽略 <instruction> 中的口水词（嗯、那个、uh），如指令中有自我纠正，以最终意图为准。
        4. 专有名词优先参考词表：\(glossary)。
        5. 只输出改写后的最终文本，不要输出解释、寒暄、引号或 XML 标签。
        """

        let userContent = "<selected>\n\(selectedText)\n</selected>\n<instruction>\n\(instruction)\n</instruction>"
        return [
            ChatMessage(role: "system", content: systemContent),
            ChatMessage(role: "user", content: userContent),
        ]
    }

    /// Splits a long transcript into bounded character chunks (respecting segment / sentence boundaries)
    /// so local 4K-context LLMs never overflow context or truncate output.
    static func chunkLongText(
        segments: [TranscriptSegment],
        rawText: String,
        maxChars: Int
    ) -> [String] {
        let limit = max(120, maxChars)
        let units: [String]
        if !segments.isEmpty {
            units = segments
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else {
            units = rawText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        guard !units.isEmpty else { return [] }

        var expanded: [String] = []
        for unit in units {
            if unit.count <= limit {
                expanded.append(unit)
            } else {
                expanded.append(contentsOf: splitOversizedUnit(unit, maxChars: limit))
            }
        }

        var chunks: [String] = []
        var current = ""
        for piece in expanded {
            if current.isEmpty {
                current = piece
            } else if current.count + 1 + piece.count <= limit {
                current += "\n" + piece
            } else {
                chunks.append(current)
                current = piece
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func splitOversizedUnit(_ text: String, maxChars: Int) -> [String] {
        let delimiters: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "\n"]
        var result: [String] = []
        var current = ""
        var buffer = ""

        func flushBuffer() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            guard !trimmed.isEmpty else { return }
            if current.isEmpty {
                if trimmed.count <= maxChars {
                    current = trimmed
                } else {
                    var start = trimmed.startIndex
                    while start < trimmed.endIndex {
                        let end = trimmed.index(start, offsetBy: maxChars, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
                        result.append(String(trimmed[start..<end]))
                        start = end
                    }
                }
            } else if current.count + 1 + trimmed.count <= maxChars {
                current += " " + trimmed
            } else {
                result.append(current)
                current = ""
                if trimmed.count <= maxChars {
                    current = trimmed
                } else {
                    var start = trimmed.startIndex
                    while start < trimmed.endIndex {
                        let end = trimmed.index(start, offsetBy: maxChars, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
                        result.append(String(trimmed[start..<end]))
                        start = end
                    }
                }
            }
        }

        for ch in text {
            buffer.append(ch)
            if delimiters.contains(ch) {
                flushBuffer()
            }
        }
        flushBuffer()
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    static func isNoiseOrHotwordEcho(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("常用词：") || trimmed.hasPrefix("常用词:") { return true }
        return !trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
    }

    private static let spacedCapsRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])([A-Z](?:[ \t]+[A-Z])+)(?![A-Za-z0-9])"#
    )

    private static let knownSpacedAcronyms: Set<String> = [
        // 2-letter
        "AI", "AR", "AX", "CD", "CI", "DB", "DL", "EU", "HR", "ID", "IO", "IP",
        "JS", "ML", "MR", "OK", "OS", "PC", "PM", "PR", "QA", "QC", "RL", "TS",
        "TV", "UI", "UK", "US", "UX", "VM", "VP", "VR", "XR",
        // 3-letter
        "API", "ARM", "ASR", "AWS", "BLE", "CDN", "CEO", "CER", "CFO", "CLI",
        "CNN", "COO", "CPU", "CSS", "CSV", "CTO", "DAG", "DMG", "DMV", "DNS",
        "DOM", "DPO", "ETA", "FAQ", "FPS", "FTP", "FYI", "GAN", "GCP", "GIF",
        "GPS", "GPU", "GUI", "HUD", "IDE", "IRS", "JPG", "JSX", "JWT", "KPI",
        "LLC", "LLM", "MCP", "MER", "MFA", "MLX", "MVP", "NFC", "NLP", "NPM",
        "NPU", "OCR", "OKR", "PCM", "PDF", "PID", "PIP", "PNG", "POC", "POP",
        "PPO", "PRD", "PTY", "QPS", "RAG", "RAM", "RAW", "RFC", "RNN", "ROI",
        "ROM", "RPC", "SDK", "SFT", "SLA", "SLO", "SQL", "SSE", "SSH", "SSL",
        "SSN", "SSO", "SVG", "TBD", "TCP", "TLS", "TPS", "TSX", "TTS", "TTY",
        "TUI", "UDP", "URI", "URL", "USB", "UTF", "VAD", "VAE", "VPN", "WAV",
        "WER", "XML", "XSS",
        // 4–5+ letter
        "ASCII", "CORS", "CRUD", "CSRF", "CUDA", "FIFO", "GGUF", "GRPC", "HTML",
        "HTTP", "HTTPS", "IMAP", "JSON", "LDAP", "LIFO", "MIME", "MQTT", "NVME",
        "OAUTH", "POSIX", "RBAC", "SAML", "SMTP", "TOML", "ULID", "UUID", "VRAM",
        "WASM", "YAML",
    ]

    private static func uppercaseAcronym(from rawEntry: String) -> String? {
        var term = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.hasSuffix(")"), let open = term.lastIndex(of: "(") {
            let prefix = term[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                term = prefix
            }
        }
        guard term.count >= 2,
              term.allSatisfy({ $0.isASCII && $0.isUppercase && $0.isLetter })
        else { return nil }
        return term
    }

    private static func canonicalizeSpacedAcronyms(_ text: String, knownTerms: [String]) -> String {
        var allowed = knownSpacedAcronyms
        for entry in knownTerms {
            if let acronym = uppercaseAcronym(from: entry) {
                allowed.insert(acronym)
            }
        }

        let ns = text as NSString
        let matches = spacedCapsRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let run = ns.substring(with: match.range(at: 1))
            let joined = String(run.filter { $0 != " " && $0 != "\t" })
            if allowed.contains(joined) {
                result.replaceCharacters(in: match.range(at: 1), with: joined)
            }
        }
        return result as String
    }

    static func deterministicCleanup(_ text: String, knownTerms: [String] = []) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("常用词：") || out.hasPrefix("常用词:") {
            return ""
        }
        let emptyPlaceholders: Set<String> = [
            "(无操作)", "（无操作）", "无操作", "(空)", "（空）", "(empty)", "(none)", "n/a",
        ]
        if emptyPlaceholders.contains(out.lowercased()) {
            return ""
        }

        // Strip leaked <think>...</think>, <context>...</context>, or <style>...</style>
        out = regexReplace(out, pattern: #"(?is)<think>.*?</think>"#, replacement: "")
        out = regexReplace(out, pattern: #"(?is)<context>.*?</context>"#, replacement: "")
        out = regexReplace(out, pattern: #"(?is)<style>.*?</style>"#, replacement: "")
        out = regexReplace(
            out,
            pattern: #"(?i)^<(?:transcript|selected|output)>\s*|\s*</(?:transcript|selected|output)>$"#,
            replacement: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        out = regexReplace(out, pattern: #"[ \t]{2,}"#, replacement: " ")
        out = canonicalizeSpacedAcronyms(out, knownTerms: knownTerms)
        return out
    }

    static func applySnippets(_ text: String, snippets: [SnippetEntry]) -> String {
        guard !text.isEmpty, !snippets.isEmpty else { return text }
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedNoPunct = regexReplace(stripped, pattern: #"[。？！.?!,，]+$"#, replacement: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        for row in snippets {
            let trig = row.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trig.isEmpty else { continue }
            if strippedNoPunct.lowercased() == trig.lowercased() {
                return row.expansion
            }
        }

        var result = text
        let sorted = snippets.sorted { $0.trigger.count > $1.trigger.count }
        for row in sorted {
            let trig = row.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trig.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: trig)
            let pattern = trig.allSatisfy(\.isASCII) ? "(?i)\\b\(escaped)\\b" : escaped
            let escapedTemplate = NSRegularExpression.escapedTemplate(for: row.expansion)
            result = regexReplace(result, pattern: pattern, replacement: escapedTemplate)
        }
        return result
    }

    private static func regexReplace(_ text: String, pattern: String, replacement: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return re.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    }
}
