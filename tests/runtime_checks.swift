import Foundation

@main
enum RuntimeChecks {
    static func main() async throws {
        let terms = ["MLX", "Sotto", "飞书"]
        let prompt = Prompts.buildASRHotwordPrompt(terms: terms, modelRepo: SottoConfig().asrModelRepo)
        precondition(prompt.contains("飞书") && !prompt.contains("MLX"))
        let snippets = [SnippetEntry(trigger: "我的邮箱", expansion: "test@example.com")]
        precondition(Prompts.applySnippets("我的邮箱。", snippets: snippets) == "test@example.com")
        precondition(Prompts.applySnippets("请发到我的邮箱谢谢", snippets: snippets) == "请发到test@example.com谢谢")
        let first = "今天有三件事要做。第一，测一下 0.6B 和 1.7B 模型。"
        let pipeline = ClausePipeline(cleanupFn: {
            LLMCleanupResult(cleanText: $0, totalMS: 10, ttftMS: 1, tps: 40,
                             cachedPrefixTokens: 100, prefixCacheHit: true)
        }, minClauseChars: 4)
        let n = await pipeline.onPreview(first + "第二，接上后处理", segmentIsFinal: true)
        precondition(n == 2)
        let result = try await pipeline.finalize(first + "第二，接上后处理。")
        precondition(result.timings["reused_clauses"] as? Int == 2 && result.cleanText.contains("第二"))
        var mer = Metrics()
        mer.add(Metrics.tokens("明天四点 MLX C++"), Metrics.tokens("明天4点 MLX C++"))
        precondition(mer.errors == 0 && mer.length == 6)
        precondition(Metrics.hits(["GitHub Actions"], in: "github-actions") == 1)
        print("Pipeline, glossary guard, snippets and metrics passed")
    }
}
