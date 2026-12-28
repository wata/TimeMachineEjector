//
//  Command.swift
//  TimeMachineEjector
//

import Darwin
import Foundation
import os

struct CommandResult: Sendable {
    let exitStatus: Int32
    let output: Data
    let errorOutput: String

    var isSuccess: Bool { exitStatus == 0 }
}

/// Abstraction over external command execution. The default `ProcessCommandExecutor` runs real commands;
/// unit tests can inject a mock explicitly via `CommandRunner`.
protocol CommandExecuting: Sendable {
    func run(executable: String, arguments: [String], stdin: Data?) async -> CommandResult?
}

/// A command runner bound to an explicit executor. Tests construct their own runner instead of
/// replacing a global executor, so the host app's own `tmutil`/`diskutil` calls are never affected.
struct CommandRunner: Sendable {
    let executor: any CommandExecuting

    static let `default` = CommandRunner(executor: ProcessCommandExecutor())

    func tmutil(_ arguments: String...) async -> CommandResult? {
        await run("/usr/bin/tmutil", arguments)
    }

    func diskutil(_ arguments: String...) async -> CommandResult? {
        await run("/usr/sbin/diskutil", arguments)
    }

    func diskutil(_ arguments: [String], stdin: Data? = nil) async -> CommandResult? {
        await run("/usr/sbin/diskutil", arguments, stdin: stdin)
    }

    /// Runs on a background queue so waiting for the process never blocks the main thread.
    /// When `stdin` is provided, raw bytes are written through a Pipe (NUL bytes in a passphrase are preserved).
    func run(_ path: String, _ arguments: [String], stdin: Data? = nil) async -> CommandResult? {
        await executor.run(executable: path, arguments: arguments, stdin: stdin)
    }
}

/// Convenience entry point for production callers using the real process executor.
enum Command {
    static func tmutil(_ arguments: String...) async -> CommandResult? {
        await CommandRunner.default.run("/usr/bin/tmutil", arguments)
    }

    static func diskutil(_ arguments: String...) async -> CommandResult? {
        await CommandRunner.default.run("/usr/sbin/diskutil", arguments)
    }

    static func diskutil(_ arguments: [String], stdin: Data? = nil) async -> CommandResult? {
        await CommandRunner.default.diskutil(arguments, stdin: stdin)
    }

    static func run(_ path: String, _ arguments: [String], stdin: Data? = nil) async -> CommandResult? {
        await CommandRunner.default.run(path, arguments, stdin: stdin)
    }
}

struct ProcessCommandExecutor: CommandExecuting {
    /// Thread-safe buffer for collecting pipe output.
    private final class PipeBuffer: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: Data())

        func set(_ newValue: Data) {
            lock.withLock { $0 = newValue }
        }

        func value() -> Data {
            lock.withLock { $0 }
        }
    }

    func run(executable: String, arguments: [String], stdin: Data?) async -> CommandResult? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let outputPipe = Pipe()
                let errorPipe = Pipe()
                process.standardOutput = outputPipe
                process.standardError = errorPipe
                let inputPipe = stdin == nil ? nil : Pipe()
                if let inputPipe {
                    // Prevent SIGPIPE (exit 141) when the child exits before consuming all of stdin.
                    // The flag belongs to the open file description, so the parent's write handle inherits it.
                    let writeFD = inputPipe.fileHandleForWriting.fileDescriptor
                    if fcntl(writeFD, F_SETNOSIGPIPE, 1) == -1 {
                        AppLogger.error("Failed to disable SIGPIPE on stdin pipe: \(String(cString: strerror(errno)))")
                    }
                    process.standardInput = inputPipe
                }
                do {
                    try process.run()
                } catch {
                    AppLogger.error("Failed to run \(executable): \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                    return
                }

                let outputBuffer = PipeBuffer()
                let errorBuffer = PipeBuffer()
                let ioQueue = DispatchQueue.global(qos: .utility)
                let ioGroup = DispatchGroup()

                // Read stdout/stderr and write stdin concurrently so the child process cannot block on a full output pipe
                // and large inputs do not stall the write.
                ioGroup.enter()
                ioQueue.async {
                    defer { ioGroup.leave() }
                    outputBuffer.set(outputPipe.fileHandleForReading.readDataToEndOfFile())
                }
                ioGroup.enter()
                ioQueue.async {
                    defer { ioGroup.leave() }
                    errorBuffer.set(errorPipe.fileHandleForReading.readDataToEndOfFile())
                }
                if let stdin, let inputPipe {
                    ioGroup.enter()
                    ioQueue.async {
                        defer {
                            try? inputPipe.fileHandleForWriting.close()
                            ioGroup.leave()
                        }
                        do {
                            try inputPipe.fileHandleForWriting.write(contentsOf: stdin)
                        } catch {
                            // e.g. the child process exited early. Never log the input bytes.
                            AppLogger.error("Failed to write stdin for \(executable): \(error.localizedDescription)")
                        }
                    }
                }

                ioGroup.wait()
                process.waitUntilExit()
                let result = CommandResult(
                    exitStatus: process.terminationStatus,
                    output: outputBuffer.value(),
                    errorOutput: String(decoding: errorBuffer.value(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                )
                continuation.resume(returning: result)
            }
        }
    }
}

/// Log sink that unit tests can capture. By default messages go straight to os.Logger.
enum AppLogger {
    private static let sinkLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    static func withSink<T>(_ sink: @escaping @Sendable (String) -> Void, operation: () async throws -> T) async rethrows -> T {
        let previous = sinkLock.withLock { current -> (@Sendable (String) -> Void)? in
            let old = current
            current = sink
            return old
        }
        defer {
            sinkLock.withLock { $0 = previous }
        }
        return try await operation()
    }

    private static func emit(_ message: String, level: OSLogType) {
        let sink = sinkLock.withLock { $0 }
        sink?(message)
        Logger.app.log(level: level, "\(message, privacy: .public)")
    }

    static func notice(_ message: String) {
        emit(message, level: .default)
    }

    static func error(_ message: String) {
        emit(message, level: .error)
    }
}

extension Logger {
    static let app = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.wata.TimeMachineEjector", category: "app")
}
