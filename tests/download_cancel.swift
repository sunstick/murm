import Foundation

@main
enum DownloadTest {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let port = startSlowServer(in: root)
        setenv("SOTTO_HOME", root.path, 1)
        setenv("HF_HUB_CACHE", root.path, 1)
        setenv("HF_ENDPOINT", "http://127.0.0.1:" + String(port), 1)
        unsetenv("HF_TOKEN")
        unsetenv("HUGGING_FACE_HUB_TOKEN")
        let store = HFModelStore()
        func fetch(_ file: String) -> Task<URL, Error> {
            Task { try await store.resolveGGUFFile(repo: "test/slow", filename: file) }
        }
        func waitFor(_ file: String) async throws {
            for _ in 0..<500 {
                if FileManager.default.fileExists(atPath: SottoConfig.sottoHome.appendingPathComponent(file).path) {
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("Missing server event")
        }
        func cancel(_ task: Task<URL, Error>, last: Bool) async throws {
            let start = ContinuousClock.now
            task.cancel()
            do {
                _ = try await task.value
                fatalError("Expected cancellation")
            } catch is CancellationError {}
            if last { try await waitFor("closed") }
            let elapsed = start.duration(to: .now)
            print("Cancellation (last waiter = \(last)) took \(elapsed)")
            precondition(elapsed < .milliseconds(200))
        }

        let first = fetch("shared.gguf")
        let second = fetch("shared.gguf")
        try await waitFor("shared.gguf")
        try await cancel(first, last: false)
        let result = try await second.value
        let bytes = try Data(contentsOf: result)
        precondition(bytes.count == 100 * 4096)
        let last = fetch("alone.gguf")
        try await waitFor("alone.gguf")
        try await cancel(last, last: true)
    }
}
