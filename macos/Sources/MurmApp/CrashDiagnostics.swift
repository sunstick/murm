import Darwin
import Foundation

/// Lightweight, async-signal-safe crash logger writing fatal signals and uncaught NSExceptions
/// (plus the last dictation lifecycle breadcrumb) to `~/.murm/crash.log`.
///
/// Useful on managed Macs where `/Library/Logs/DiagnosticReports` is restricted to admin accounts.
enum CrashDiagnostics {
    // Fixed-size static buffers written via POSIX calls so the signal handler never allocates.
    nonisolated(unsafe) private static var crashLogPathBuf = [CChar](repeating: 0, count: 512)
    nonisolated(unsafe) private static var breadcrumbBuf = [CChar](repeating: 0, count: 256)
    nonisolated(unsafe) private static var breadcrumbLen: Int = 0
    nonisolated(unsafe) private static var signalHandled: Int32 = 0

    static func install() {
        let homeDir = MurmConfig.dbURL.deletingLastPathComponent()
        let logURL = homeDir.appendingPathComponent("crash.log")
        try? FileManager.default.createDirectory(
            at: homeDir,
            withIntermediateDirectories: true
        )
        logURL.path.withCString { cstr in
            let len = min(strlen(cstr), crashLogPathBuf.count - 1)
            for i in 0..<len {
                crashLogPathBuf[i] = cstr[i]
            }
            crashLogPathBuf[len] = 0
        }

        breadcrumb("app.launch")

        NSSetUncaughtExceptionHandler { exception in
            CrashDiagnostics.logUncaughtException(exception)
        }

        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGTRAP, SIGILL, SIGFPE]
        for sig in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = murmSignalHandler
            sigemptyset(&action.sa_mask)
            action.sa_flags = SA_RESETHAND
            sigaction(sig, &action, nil)
        }
    }

    static func breadcrumb(_ stage: String) {
        stage.withCString { cstr in
            let len = min(strlen(cstr), breadcrumbBuf.count - 1)
            for i in 0..<len {
                breadcrumbBuf[i] = cstr[i]
            }
            breadcrumbBuf[len] = 0
            breadcrumbLen = len
        }
    }

    private static func logUncaughtException(_ exception: NSException) {
        let iso = ISO8601DateFormatter().string(from: Date())
        let crumb = String(cString: breadcrumbBuf)
        let text = """
        \n=== MURM UNCAUGHT NSEXCEPTION ===
        time: \(iso)
        pid: \(getpid())
        breadcrumb: \(crumb)
        name: \(exception.name.rawValue)
        reason: \(exception.reason ?? "(none)")
        stack:
        \(exception.callStackSymbols.joined(separator: "\n"))
        === END ===\n
        """
        let logURL = MurmConfig.dbURL.deletingLastPathComponent().appendingPathComponent("crash.log")
        if let data = text.data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
                try? fh.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    fileprivate static func handleFatalSignal(_ sig: Int32) {
        // Restore default handler immediately and guard against re-entry across threads.
        Darwin.signal(sig, SIG_DFL)
        if signalHandled != 0 {
            Darwin._exit(128 + sig)
        }
        signalHandled = 1

        let fd = crashLogPathBuf.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress, base.pointee != 0 else { return -1 }
            return Darwin.open(base, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        }
        if fd >= 0 {
            writeLiteral(fd, "\n=== MURM FATAL SIGNAL ===\nsignal: ")
            writeSignalName(fd, sig)
            writeLiteral(fd, "\nbreadcrumb: ")
            if breadcrumbLen > 0 {
                breadcrumbBuf.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        _ = Darwin.write(fd, base, breadcrumbLen)
                    }
                }
            }
            writeLiteral(fd, "\nstack:\n")

            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
            let count = frames.withUnsafeMutableBufferPointer { buf in
                backtrace(buf.baseAddress, Int32(buf.count))
            }
            frames.withUnsafeMutableBufferPointer { buf in
                if let base = buf.baseAddress, count > 0 {
                    backtrace_symbols_fd(base, count, fd)
                }
            }
            writeLiteral(fd, "=== END ===\n")
            Darwin.close(fd)
        }
        // Unblock and re-deliver signal so the process terminates immediately without looping.
        var mask = sigset_t()
        sigemptyset(&mask)
        sigaddset(&mask, sig)
        sigprocmask(SIG_UNBLOCK, &mask, nil)
        Darwin.kill(getpid(), sig)
        Darwin._exit(128 + sig)
    }

    private static func writeLiteral(_ fd: Int32, _ str: StaticString) {
        str.withUTF8Buffer { buf in
            if let base = buf.baseAddress {
                _ = Darwin.write(fd, base, buf.count)
            }
        }
    }

    private static func writeSignalName(_ fd: Int32, _ sig: Int32) {
        switch sig {
        case SIGABRT: writeLiteral(fd, "SIGABRT (6)")
        case SIGSEGV: writeLiteral(fd, "SIGSEGV (11)")
        case SIGBUS:  writeLiteral(fd, "SIGBUS (10)")
        case SIGTRAP: writeLiteral(fd, "SIGTRAP (5)")
        case SIGILL:  writeLiteral(fd, "SIGILL (4)")
        case SIGFPE:  writeLiteral(fd, "SIGFPE (8)")
        default:      writeLiteral(fd, "OTHER")
        }
    }
}

private func murmSignalHandler(_ sig: Int32) {
    CrashDiagnostics.handleFatalSignal(sig)
}
