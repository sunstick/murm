import CoreFoundation
import Foundation

/// Runtime configuration stored in `~/.murm/config.json`, preserving legacy keys.
struct MurmConfig: Sendable {
    static let currentIdlePolicyVersion = 2

    var asrModelRepo: String = "mlx-community/Qwen3-ASR-1.7B-6bit"
    var asrCacheLimitMB: Int = 256
    var asrDecodeIntervalMS: Int = 250
    var asrFirstDecodeMS: Int = 300
    var asrMaxSegmentSeconds: Double = 25.0
    var asrShortUtteranceFullDecodeS: Double = 5.0

    // Stage-2 LLM: local llama-server (GGUF) or optional remote OpenAI-compatible API
    var llmGGUFRepo: String = "unsloth/gemma-4-E4B-it-GGUF"
    var llmGGUFFile: String = "gemma-4-E4B-it-Q4_K_M.gguf"
    var llmAPIBaseURL: String = ""
    var llmAPIKey: String = ""
    var llmAPIModel: String = ""
    var llmMaxTokens: Int = 384
    var llmCacheRAMMB: Int = 512

    // Idle auto-unload policy (seconds; nil inherits default 0, which disables)
    var idlePolicyVersion: Int = MurmConfig.currentIdlePolicyVersion
    var llmIdleUnloadOverrideS: Double? = nil
    var asrIdleUnloadOverrideS: Double? = nil

    var llmIdleUnloadS: Double {
        get { llmIdleUnloadOverrideS ?? 0 }
        set { llmIdleUnloadOverrideS = Self.sanitizeAssignedIdleSeconds(newValue) }
    }

    var asrIdleUnloadS: Double {
        get { asrIdleUnloadOverrideS ?? 0 }
        set { asrIdleUnloadOverrideS = Self.sanitizeAssignedIdleSeconds(newValue) }
    }

    var recordings = RecordingPolicy()

    var defaultMode: String = "raw"
    var sampleRate: Int = 16_000
    var channels: Int = 1

    // Optional explicit binary overrides from config.json
    var configuredASRBinary: String?
    var configuredLlamaBinary: String?

    var usesRemoteLLMAPI: Bool {
        !llmAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveLLMDisplayModel: String {
        if usesRemoteLLMAPI {
            let m = llmAPIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return m.isEmpty ? llmAPIBaseURL : m
        }
        return llmGGUFFile
            .replacingOccurrences(of: ".gguf", with: "", options: .caseInsensitive)
    }

    // MARK: - Idle Policy Parsing

    enum ParsedIdlePolicyVersion: Equatable {
        case absent
        case valid(Int)
        case invalid
    }

    private static func sanitizeAssignedIdleSeconds(_ value: Double) -> Double? {
        guard value.isFinite, value > 0 else { return nil }
        return value
    }

    static func parseIdleUnloadSeconds(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let value = num.doubleValue
        guard value.isFinite, value >= 0 else { return nil }
        return value == 0 ? 0 : value
    }

    static func parseIdlePolicyVersion(in dict: [String: Any]) -> ParsedIdlePolicyVersion {
        guard let raw = dict["idle_policy_version"] else { return .absent }
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return .invalid
        }
        let value = num.doubleValue
        guard value.isFinite, value.rounded() == value, let intValue = Int(exactly: value), intValue >= 0 else {
            return .invalid
        }
        return .valid(intValue)
    }

    // MARK: - Paths

    static var murmHome: URL {
        if let env = ProcessInfo.processInfo.environment["MURM_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".murm", isDirectory: true)
    }

    static var dbURL: URL { murmHome.appendingPathComponent("murm.db") }
    static var configURL: URL { murmHome.appendingPathComponent("config.json") }
    static var modelsDir: URL { murmHome.appendingPathComponent("models", isDirectory: true) }
    static var transcriptsDir: URL { murmHome.appendingPathComponent("transcripts", isDirectory: true) }

    // MARK: - Serialized JSON File Access (single non-recursive lock)

    private static let fileLock = NSLock()

    private static func isFileNotFound(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoSuchFile.rawValue {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == ENOENT
        {
            return true
        }
        return false
    }

    private static func redactedErrorDescription(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) code \(nsError.code)"
    }

    private static func logDiagnostic(_ message: String) {
        fputs("\(message)\n", stderr)
    }

    private static func readJSONObjectLocked(at url: URL) throws -> [String: Any]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if isFileNotFound(error) {
                return nil
            }
            throw error
        }
        let parsed = try JSONSerialization.jsonObject(with: data)
        guard let dict = parsed as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return dict
    }

    private static func writeJSONObjectLocked(_ dict: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    private enum ConfigPatchAbort: Error {
        case invalidIdlePolicyVersion
    }

    static func patchConfigFile(
        at url: URL = MurmConfig.configURL,
        createIfMissing: Bool = false,
        mutate: (inout [String: Any]) throws -> Void
    ) throws {
        fileLock.lock()
        defer { fileLock.unlock() }

        var dict: [String: Any]
        if let existing = try readJSONObjectLocked(at: url) {
            dict = existing
        } else if createIfMissing {
            dict = [:]
        } else {
            throw CocoaError(.fileNoSuchFile)
        }
        try mutate(&dict)
        try writeJSONObjectLocked(dict, to: url)
    }

    static func updateLocalLLMModel(repo: String, file: String, at url: URL = MurmConfig.configURL) throws {
        try patchConfigFile(at: url, createIfMissing: true) { dict in
            dict["llm_gguf_repo"] = repo
            dict["llm_gguf_file"] = file
        }
    }

    // MARK: - Load / Save (preserving unknown keys for compatibility)

    static func load() -> MurmConfig {
        load(from: configURL)
    }

    static func load(from url: URL) -> MurmConfig {
        fileLock.lock()
        defer { fileLock.unlock() }

        let existingDict: [String: Any]?
        do {
            existingDict = try readJSONObjectLocked(at: url)
        } catch {
            // Never silently override a recording opt-out or modify an unreadable/corrupt file.
            logDiagnostic("MurmConfig: failed to read config (\(redactedErrorDescription(error))); failing closed.")
            var cfg = MurmConfig()
            cfg.recordings.enabled = false
            cfg.llmIdleUnloadOverrideS = nil
            cfg.asrIdleUnloadOverrideS = nil
            return cfg
        }

        // Case 1: Confirmed missing file — write default v2 config without timer keys.
        guard let dict = existingDict else {
            let cfg = MurmConfig()
            var defaults: [String: Any] = [:]
            cfg.applyFields(to: &defaults, includeIdlePolicy: true)
            do {
                try writeJSONObjectLocked(defaults, to: url)
            } catch {
                logDiagnostic("MurmConfig: failed to write default config (\(redactedErrorDescription(error))); using in-memory defaults.")
            }
            return cfg
        }

        // Case 3: Valid JSON object dictionary.
        var cfg = MurmConfig()
        let decodedDict: [String: Any]

        switch parseIdlePolicyVersion(in: dict) {
        case .absent:
            var migrated = dict
            migrated.removeValue(forKey: "llm_idle_unload_s")
            migrated.removeValue(forKey: "asr_idle_unload_s")
            migrated["idle_policy_version"] = currentIdlePolicyVersion
            do {
                try writeJSONObjectLocked(migrated, to: url)
            } catch {
                logDiagnostic("MurmConfig: failed to migrate idle policy to v\(currentIdlePolicyVersion) (\(redactedErrorDescription(error))); using in-memory defaults.")
            }
            cfg.idlePolicyVersion = currentIdlePolicyVersion
            cfg.llmIdleUnloadOverrideS = nil
            cfg.asrIdleUnloadOverrideS = nil
            decodedDict = migrated

        case .valid(let v) where v < currentIdlePolicyVersion:
            var migrated = dict
            migrated.removeValue(forKey: "llm_idle_unload_s")
            migrated.removeValue(forKey: "asr_idle_unload_s")
            migrated["idle_policy_version"] = currentIdlePolicyVersion
            do {
                try writeJSONObjectLocked(migrated, to: url)
            } catch {
                logDiagnostic("MurmConfig: failed to migrate idle policy from v\(v) to v\(currentIdlePolicyVersion) (\(redactedErrorDescription(error))); using in-memory defaults.")
            }
            cfg.idlePolicyVersion = currentIdlePolicyVersion
            cfg.llmIdleUnloadOverrideS = nil
            cfg.asrIdleUnloadOverrideS = nil
            decodedDict = migrated

        case .valid(let v):
            cfg.idlePolicyVersion = v
            cfg.llmIdleUnloadOverrideS = parseIdleUnloadSeconds(dict["llm_idle_unload_s"])
            cfg.asrIdleUnloadOverrideS = parseIdleUnloadSeconds(dict["asr_idle_unload_s"])
            decodedDict = dict

        case .invalid:
            logDiagnostic("MurmConfig: invalid idle_policy_version; preserving file untouched and using in-memory idle defaults.")
            cfg.idlePolicyVersion = currentIdlePolicyVersion
            cfg.llmIdleUnloadOverrideS = nil
            cfg.asrIdleUnloadOverrideS = nil
            decodedDict = dict
        }

        cfg.decodeCommonFields(from: decodedDict)
        return cfg
    }

    private mutating func decodeCommonFields(from dict: [String: Any]) {
        if let v = dict["asr_model_repo"] as? String, !v.isEmpty { asrModelRepo = v }
        if let v = dict["asr_cache_limit_mb"] as? Int { asrCacheLimitMB = v }
        if let v = dict["asr_decode_interval_ms"] as? Int { asrDecodeIntervalMS = v }
        if let v = dict["asr_first_decode_ms"] as? Int { asrFirstDecodeMS = v }
        if let v = dict["asr_max_segment_seconds"] as? Double { asrMaxSegmentSeconds = v }
        else if let v = dict["asr_max_segment_seconds"] as? Int { asrMaxSegmentSeconds = Double(v) }
        if let v = dict["asr_short_utterance_full_decode_s"] as? Double { asrShortUtteranceFullDecodeS = v }
        else if let v = dict["asr_short_utterance_full_decode_s"] as? Int { asrShortUtteranceFullDecodeS = Double(v) }

        if let v = dict["llm_gguf_repo"] as? String, !v.isEmpty { llmGGUFRepo = v }
        if let v = dict["llm_gguf_file"] as? String, !v.isEmpty { llmGGUFFile = v }
        if let v = dict["llm_api_base_url"] as? String { llmAPIBaseURL = v }
        if let v = dict["llm_api_key"] as? String { llmAPIKey = v }
        if let v = dict["llm_api_model"] as? String { llmAPIModel = v }
        if let v = dict["llm_max_tokens"] as? Int { llmMaxTokens = v }
        if let v = dict["llm_cache_ram_mb"] as? Int { llmCacheRAMMB = v }
        else if let v = dict["llm_cache_limit_mb"] as? Int { llmCacheRAMMB = v }

        recordings = RecordingPolicy(dict)
        if let v = dict["default_mode"] as? String, !v.isEmpty { defaultMode = v }
        if let v = dict["sample_rate"] as? Int { sampleRate = v }
        if let v = dict["channels"] as? Int { channels = v }
        if let v = dict["asr_binary"] as? String, !v.isEmpty { configuredASRBinary = v }
        if let v = dict["llama_binary"] as? String, !v.isEmpty { configuredLlamaBinary = v }
    }

    private func applyFields(to dict: inout [String: Any], includeIdlePolicy: Bool) {
        recordings.apply(to: &dict)
        dict["asr_model_repo"] = asrModelRepo
        dict["asr_cache_limit_mb"] = asrCacheLimitMB
        dict["asr_decode_interval_ms"] = asrDecodeIntervalMS
        dict["asr_first_decode_ms"] = asrFirstDecodeMS
        dict["asr_max_segment_seconds"] = asrMaxSegmentSeconds
        dict["asr_short_utterance_full_decode_s"] = asrShortUtteranceFullDecodeS
        dict["llm_gguf_repo"] = llmGGUFRepo
        dict["llm_gguf_file"] = llmGGUFFile
        if !llmAPIBaseURL.isEmpty { dict["llm_api_base_url"] = llmAPIBaseURL }
        if !llmAPIKey.isEmpty { dict["llm_api_key"] = llmAPIKey }
        if !llmAPIModel.isEmpty { dict["llm_api_model"] = llmAPIModel }
        dict["llm_max_tokens"] = llmMaxTokens
        dict["llm_cache_ram_mb"] = llmCacheRAMMB
        if includeIdlePolicy {
            dict["idle_policy_version"] = max(idlePolicyVersion, Self.currentIdlePolicyVersion)
            if let v = llmIdleUnloadOverrideS, v.isFinite, v >= 0 {
                dict["llm_idle_unload_s"] = v
            } else {
                dict.removeValue(forKey: "llm_idle_unload_s")
            }
            if let v = asrIdleUnloadOverrideS, v.isFinite, v >= 0 {
                dict["asr_idle_unload_s"] = v
            } else {
                dict.removeValue(forKey: "asr_idle_unload_s")
            }
        }
        dict["default_mode"] = defaultMode
        dict["sample_rate"] = sampleRate
        dict["channels"] = channels
    }

    func save() {
        save(to: Self.configURL)
    }

    func save(to url: URL) {
        do {
            try Self.patchConfigFile(at: url, createIfMissing: true) { dict in
                switch Self.parseIdlePolicyVersion(in: dict) {
                case .invalid:
                    throw Self.ConfigPatchAbort.invalidIdlePolicyVersion
                case .valid(let existingV) where existingV > Self.currentIdlePolicyVersion:
                    applyFields(to: &dict, includeIdlePolicy: false)
                    dict["idle_policy_version"] = existingV
                case .absent, .valid:
                    applyFields(to: &dict, includeIdlePolicy: true)
                }
            }
        } catch Self.ConfigPatchAbort.invalidIdlePolicyVersion {
            Self.logDiagnostic("MurmConfig: invalid idle_policy_version; refusing full save and preserving file untouched.")
        } catch {
            Self.logDiagnostic("MurmConfig: failed to save config (\(Self.redactedErrorDescription(error))).")
        }
    }

    // MARK: - Bundled Native Runtime Binary Resolution

    func resolveASRBinary() -> URL? {
        resolveRuntimeBinary(
            name: "qwen3_asr_server",
            envVar: "MURM_ASR_BINARY",
            configuredPath: configuredASRBinary
        )
    }

    func resolveLlamaBinary() -> URL? {
        resolveRuntimeBinary(
            name: "llama-server",
            envVar: "MURM_LLAMA_BINARY",
            configuredPath: configuredLlamaBinary
        )
    }

    private func resolveRuntimeBinary(name: String, envVar: String, configuredPath: String?) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []

        // Priority order:
        // 1. Explicit env var override (`MURM_ASR_BINARY` / `MURM_LLAMA_BINARY`)
        // 2. Bundled binary inside `Murm.app/Contents/Resources/runtime/bin/`
        //    (intentionally preferred over legacy `config.json` paths pointing at old dev checkouts)
        // 3. `config.json` path override (fallback for unbundled dev builds)
        // 4. Local workspace / Homebrew fallbacks
        if let env = ProcessInfo.processInfo.environment[envVar], !env.isEmpty {
            candidates.append(env)
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("runtime/bin/\(name)").path)
        }
        if let configuredPath, !configuredPath.isEmpty {
            candidates.append(configuredPath)
        }
        // 3. Development workspace fallbacks
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/workspace/murm/.runtime/bin/\(name)")
        candidates.append("\(home)/projects/murm/.runtime/bin/\(name)")
        candidates.append("/opt/homebrew/bin/\(name)")
        candidates.append("/usr/local/bin/\(name)")

        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}

/// Decimal MB to match Finder. A missing legacy file limit means unlimited count.
struct RecordingPolicy: Equatable, Sendable {
    var enabled: Bool
    var days: Int
    var maxMB: Int
    var reserveMB: Int
    var maxFiles: Int?

    init(_ json: [String: Any] = [:]) {
        enabled = json["save_recent_audio"] as? Bool ?? true
        days = max(0, json["recent_audio_retention_days"] as? Int ?? 180)
        maxMB = max(0, json["recent_audio_max_mb"] as? Int ?? 2000)
        reserveMB = max(0, json["recent_audio_min_free_mb"] as? Int ?? 2000)
        maxFiles = (json["recent_audio_max_files"] as? Int).map { max(0, $0) }
    }

    var maxBytes: Int64 { Int64(min(maxMB, Int.max / 1_000_000)) * 1_000_000 }
    var reserveBytes: Int64 { Int64(min(reserveMB, Int.max / 1_000_000)) * 1_000_000 }

    func apply(to json: inout [String: Any]) {
        json["save_recent_audio"] = enabled
        json["recent_audio_retention_days"] = days
        json["recent_audio_max_mb"] = maxMB
        json["recent_audio_min_free_mb"] = reserveMB
        json["recent_audio_max_files"] = maxFiles
    }

    func save(to url: URL) throws {
        try MurmConfig.patchConfigFile(at: url, createIfMissing: true) { json in
            apply(to: &json)
        }
    }
}
