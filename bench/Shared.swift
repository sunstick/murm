import Foundation

struct BenchError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func milliseconds(_ start: Date) -> Double { Date().timeIntervalSince(start) * 1000 }
func number(_ x: Double) -> String { String(format: "%.1f", x) }
func percent(_ x: Double) -> String { String(format: "%.2f%%", 100 * x) }
func median(_ values: [Double]) -> String {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return "—" }
    return number((sorted[(sorted.count-1)/2] + sorted[sorted.count/2]) / 2)
}

func table(_ columns: [String]) {
    let cells = columns.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }
    print("| " + cells.joined(separator: " | ") + " |")
}

func header(_ columns: [String]) {
    table(columns)
    table(columns.map { _ in "---" })
}

func fixture<T: Decodable>(_ file: String) throws -> T {
    let url = URL(fileURLWithPath: "bench/fixtures/\(file).json")
    return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
}

struct Metrics {
    private(set) var errors = 0
    private(set) var length = 0

    var rate: String { length == 0 ? "—" : percent(Double(errors) / Double(length)) }

    mutating func add<T: Equatable>(_ reference: [T], _ output: [T]) {
        var previous = Array(0...output.count)
        for (i, token) in reference.enumerated() {
            var next = [i + 1]
            for (j, candidate) in output.enumerated() {
                next.append(min(previous[j + 1] + 1, next[j] + 1, previous[j] + (token == candidate ? 0 : 1)))
            }
            previous = next
        }
        errors += previous.last ?? 0
        length += reference.count
    }

    static func normalize(_ input: String) -> String {
        let digits = Dictionary(uniqueKeysWithValues: zip("零〇一二两三四五六七八九", "001223456789"))
        let text = input.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "gigabytes", with: "gb").replacingOccurrences(of: "gigabyte", with: "gb")
        return String(text.map { digits[$0] ?? $0 })
    }

    static func chars(_ text: String) -> [Character] {
        normalize(text).filter { $0.isLetter || $0.isNumber || $0 == "+" }.map { $0 }
    }

    static func tokens(_ text: String) -> [String] {
        let value = normalize(text)
        return value.ranges(of: #/[\u{3400}-\u{9fff}]|[a-z0-9]+(?:[.+][a-z0-9+]*)*\+*/#).map {
            String(value[$0]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
    }

    static func hits(_ terms: [String], in output: String) -> Int {
        func squash(_ text: String) -> String {
            String(normalize(text).filter { !$0.isWhitespace && !"-_.·".contains($0) })
        }
        let value = squash(output)
        return terms.filter { value.contains(squash($0)) }.count
    }
}

// Use a fresh local-only config. Never inherit a remote cleanup endpoint.
struct Workers {
    let asr: NativeASRSupervisor
    let llm: NativeLLMService
    let config: SottoConfig

    init(asrModel: String? = nil, gguf: String? = nil) throws {
        var cfg = SottoConfig()
        if let asrModel { cfg.asrModelRepo = asrModel }
        if let gguf {
            let path = URL(fileURLWithPath: (gguf as NSString).expandingTildeInPath).path
            guard FileManager.default.isReadableFile(atPath: path) else { throw BenchError("Unreadable GGUF: \(path)") }
            cfg.llmGGUFFile = path
        }
        config = cfg
        let models = HFModelStore()
        asr = NativeASRSupervisor(config: cfg, modelStore: models)
        llm = NativeLLMService(config: cfg, modelStore: models)
    }

    func run(_ operation: () async throws -> Void) async throws {
        do {
            try await operation()
        } catch {
            await llm.stop()
            await asr.stop()
            throw error
        }
        await llm.stop()
        await asr.stop()
    }
}
