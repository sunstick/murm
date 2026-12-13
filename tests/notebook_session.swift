import Foundation
import SQLite3

/// Run only in a new, empty SOTTO_HOME. The fixture is synthetic PCM, no mic or pasteboard.
@main
enum NotebookSessionTest {
    static func main() async throws {
        let home = SottoConfig.sottoHome
        guard ProcessInfo.processInfo.environment["SOTTO_HOME"] != nil,
              !FileManager.default.fileExists(atPath: SottoConfig.dbURL.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let pcm = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        var cfg = SottoConfig()
        cfg.llmGGUFFile = CommandLine.arguments[2]
        cfg.save()
        precondition(SottoConfig.load().recordings == cfg.recordings)

        func session(_ engine: NativeEngine, mode: String = "clean") async throws -> NativeDictationSession {
            let stream = AsyncStream<Data> { sink in
                sink.yield(pcm)
                sink.finish()
            }
            return try await engine.startDictationSession(
                mode: mode, style: "code", useClausePipeline: true, selectedText: "",
                context: "Testing", pcmStream: stream, onPreview: { _, _ in })
        }
        let engine = NativeEngine(config: cfg)
        let cancelled = try await session(engine, mode: "raw")
        await cancelled.cancel()
        let result = try await session(engine).commit()
        precondition(result.historyID == 1 && !result.rawText.isEmpty && !result.cleanText.isEmpty)
        let saved = await engine.store.storageSnapshot()
        precondition(saved.files.count == 1 && saved.bytes == Int64(44 + pcm.count))
        let folder = home.appendingPathComponent("recordings")
        let wav = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
            .allObjects as? [URL])?.first { $0.pathExtension == "wav" }
        let bytes = try Data(contentsOf: wav!)
        precondition(bytes == NativeASRSupervisor.pcm16ToWAV(pcm))
        await engine.shutdown()

        // Force Stage 2 to fail without sending any audio or text to a remote service.
        cfg.llmAPIBaseURL = "http://127.0.0.1:1/v1"
        let broken = NativeEngine(config: cfg)
        let bad = try await session(broken)
        do {
            _ = try await bad.commit()
            fatalError("Expected unavailable cleanup service")
        } catch {}
        broken.store.flushRecordings()
        await broken.shutdown()

        // A valid PCM stream with a failing ASR process at final decode.
        cfg.configuredASRBinary = "/usr/bin/false"
        let unavailable = NativeEngine(config: cfg)
        let store = unavailable.store
        let offline = try await session(unavailable, mode: "raw")
        do {
            _ = try await offline.commit()
            fatalError("Expected unavailable ASR service")
        } catch {}
        await unavailable.shutdown()
        let all = await store.storageSnapshot()
        precondition(all.files.count == 3)
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(SottoConfig.dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = """
        SELECT count(*) FROM history WHERE audio_status='Saved' AND (
          (id=1 AND pre_snippet_text=clean_text AND length(raw_text)>0 AND failure_stage IS NULL) OR
          (id=2 AND failure_stage='llm' AND length(raw_text)>0 AND pre_snippet_text IS NULL) OR
          (id=3 AND failure_stage='asr' AND raw_text=''))
        """
        precondition(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        precondition(sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 3)
        print("Passed native commit, exact WAV, cancellation, Stage 1 and Stage 2 failures")
    }
}
