import Foundation

@main
enum Runner {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Benchmark failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let action = args.first else { throw BenchError("Choose asr, llm, hotwords, glossary or refine. See bench/README.md.") }
        if action == "refine" { return try await Refine.run(Array(args.dropFirst())) }
        if action == "hotwords" { return try await Hotwords.run(Array(args.dropFirst())) }
        if action == "glossary" { return try await GlossaryBench.run(Array(args.dropFirst())) }
        var asr: String?, gguf: String?, count = Int.max, live = true, together = false
        var options = args.dropFirst().makeIterator()
        while let key = options.next() {
            if key == "--no-stream" { live = false; continue }
            if key == "--with-asr" { together = true; continue }
            guard let value = options.next() else { throw BenchError("Missing value for \(key)") }
            switch key {
            case "--asr": asr = value
            case "--gguf": gguf = value
            case "--limit":
                guard let n = Int(value), n > 0 else { throw BenchError("Expected positive limit") }
                count = n
            default: throw BenchError("Unknown flag \(key)")
            }
        }
        let workers = try Workers(asrModel: asr, gguf: gguf)
        try await workers.run {
            switch action {
            case "asr":
                let suite: Speech = try fixture("speech")
                try await suite.run(workers, count: count, streaming: live)
            case "llm":
                let suite: Cleanup = try fixture("cleanup")
                try await suite.run(workers, count: count, withASR: together)
            default: throw BenchError("Unknown suite \(action)")
            }
        }
    }
}
