import Foundation

struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum ProcessRunnerError: Error, LocalizedError, Sendable {
    /// The process outlived its deadline and was terminated (SIGTERM, then SIGKILL).
    case timedOut(executable: String, seconds: Int)

    var errorDescription: String? {
        switch self {
        case .timedOut(let executable, let seconds):
            return "\(executable) did not finish within \(seconds)s and was terminated"
        }
    }
}

enum ProcessRunner {
    /// Hard deadline for any spawned process. `gh` normally finishes in seconds;
    /// a wedged network call or a pipe-buffer deadlock must never pin a refresh forever.
    private static let defaultTimeout: TimeInterval = 60
    /// Grace period between SIGTERM and SIGKILL after the deadline.
    private static let killGrace: TimeInterval = 5

    /// Blocking syscalls (waitpid, pipe read/write) must stay off the Swift
    /// cooperative pool: one refresh can run ~8 `gh` processes at once and
    /// each would pin 3 blocked threads, starving the pool. GCD's global
    /// queue grows threads under blocking load, so run the body there and
    /// suspend the caller on a continuation instead.
    private static func runOnGlobal<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Resolve the user's login shell environment once at startup.
    /// This picks up GH_TOKEN, GITHUB_TOKEN, custom PATH entries, etc.
    /// that aren't available to GUI apps launched by launchd or Spotlight.
    private static let shellEnvironment: [String: String] = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-c", "env"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        // Drain concurrently — reading only after waitUntilExit() deadlocks once
        // the child fills the OS pipe buffer (~64 KB).
        let outputBox = LockedBox<Data>()
        let reader = Thread {
            outputBox.set(pipe.fileHandleForReading.readDataToEndOfFile())
        }
        reader.name = "ReviewRadar.env-reader"
        reader.start()

        try? process.run()
        // Drop the parent-side write end so the reader sees EOF even if the
        // child never launched or exits without consuming the pipe.
        try? pipe.fileHandleForWriting.close()
        process.waitUntilExit()

        let data = outputBox.get() ?? Data()
        var env: [String: String] = [:]
        for line in String(data: data, encoding: .utf8)?.components(separatedBy: "\n") ?? [] {
            guard let eqIndex = line.firstIndex(of: "=") else { continue }
            let key = String(line[line.startIndex..<eqIndex])
            let value = String(line[line.index(after: eqIndex)...])
            if !key.isEmpty { env[key] = value }
        }
        return env.isEmpty ? ProcessInfo.processInfo.environment : env
    }()

    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil
    ) async throws -> ProcessResult {
        let exec = executable
        let args = arguments
        let env = environment
        let input = stdinData
        let timeout = defaultTimeout

        return try await runOnGlobal {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: exec)
            process.arguments = args

            var processEnv = shellEnvironment
            if let env {
                processEnv.merge(env) { _, new in new }
            }
            let existingPath = processEnv["PATH"] ?? "/usr/bin:/bin"
            processEnv["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
            process.environment = processEnv

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            if let input {
                let stdinPipe = Pipe()
                process.standardInput = stdinPipe
                try process.run()
                // Feed stdin off this thread: a large body must not wedge the
                // wait, and an early-exiting child turns a sync write into an
                // exception (EPIPE).
                DispatchQueue.global().async {
                    do { try stdinPipe.fileHandleForWriting.write(contentsOf: input) }
                    catch { /* child exited before consuming stdin */ }
                    try? stdinPipe.fileHandleForWriting.close()
                }
            } else {
                process.standardInput = FileHandle.nullDevice
                try process.run()
            }

            // Drain both pipes WHILE the process runs. Reading only after
            // waitUntilExit() deadlocks once output exceeds the pipe buffer
            // (e.g. `gh api --paginate` or large GraphQL responses).
            let readers = DispatchGroup()
            let outBox = LockedBox<Data>()
            let errBox = LockedBox<Data>()

            readers.enter()
            DispatchQueue.global().async {
                outBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
                readers.leave()
            }
            readers.enter()
            DispatchQueue.global().async {
                errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                readers.leave()
            }

            // Watchdog: SIGTERM at the deadline, SIGKILL after the grace period.
            let flag = TimeoutFlag()
            let watchdog = DispatchQueue(label: "com.reviewradar.process-watchdog")
            watchdog.asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                guard flag.markTimedOut() else { return }
                process.terminate()
                watchdog.asyncAfter(deadline: .now() + killGrace) {
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
            }

            process.waitUntilExit()
            flag.markFinished()

            // Readers started before spawn, so once the child is gone both
            // pipes reach EOF; joining here is bounded, not a second waitpid.
            readers.wait()
            let outData = outBox.get() ?? Data()
            let errData = errBox.get() ?? Data()

            if flag.didTimeOut {
                throw ProcessRunnerError.timedOut(executable: exec, seconds: Int(timeout))
            }

            return ProcessResult(
                exitCode: process.terminationStatus,
                stdout: String(data: outData, encoding: .utf8) ?? "",
                stderr: String(data: errData, encoding: .utf8) ?? ""
            )
        }
    }

    static func gh(_ arguments: String...) async throws -> ProcessResult {
        try await run(executable: "/usr/bin/env", arguments: ["gh"] + arguments)
    }

    /// Run `gh` with a JSON body on stdin (used for GraphQL).
    static func ghJSONInput(_ arguments: [String], body: Data) async throws -> ProcessResult {
        try await run(
            executable: "/usr/bin/env",
            arguments: ["gh"] + arguments,
            stdinData: body
        )
    }
}

/// Minimal lock-guarded box for handoff between reader blocks and the waiter.
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    func set(_ value: T) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Lock-guarded flag shared between the watchdog queue and the awaiting task.
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var timedOut = false

    /// Returns false if the process already finished.
    func markTimedOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        timedOut = true
        return true
    }

    func markFinished() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }
}
