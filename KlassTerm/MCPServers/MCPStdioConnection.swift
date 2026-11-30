import Darwin
import Dispatch
import Foundation
import os

nonisolated enum MCPStdioConnection {
    static func run(
        command: String, arguments: [String], environment: [String: String], directory: URL,
        handshake: MCPProbeHandshake, deadline: ContinuousClock.Instant, byteLimit: Int, grace: Duration
    ) async throws {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try probe(
                            command: command, arguments: arguments, environment: environment, directory: directory,
                            handshake: handshake, byteLimit: byteLimit, grace: grace
                        ) {
                            if cancelled.withLock({ $0 }) { throw MCPConnectionTestFailure.cancelled }
                            if ContinuousClock.now >= deadline { throw MCPConnectionTestFailure.timedOut }
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func probe(
        command: String, arguments: [String], environment: [String: String], directory: URL,
        handshake: MCPProbeHandshake, byteLimit: Int, grace: Duration, checkBudget: () throws -> Void
    ) throws {
        try checkBudget()
        let child = try launch(command, arguments: arguments, environment: environment, directory: directory, checkBudget: checkBudget)
        let outcome = Result {
            try writeFrame(handshake.initialize, to: child.input, checkBudget: checkBudget)
            try readResponse(handshake, from: child.output, byteLimit: byteLimit, checkBudget: checkBudget)
            try writeFrame(handshake.initialized, to: child.input, checkBudget: checkBudget)
        }
        close(child.input)
        close(child.output)
        guard cleanUp(child.pid, grace: grace) else { throw MCPConnectionTestFailure.cleanupFailed }
        try outcome.get()
    }

    private struct Child {
        let pid: pid_t
        let input: Int32
        let output: Int32
    }

    private static func launch(
        _ command: String, arguments: [String], environment: [String: String], directory: URL,
        checkBudget: () throws -> Void
    ) throws -> Child {
        guard !command.isEmpty, directory.isFileURL,
              !([command, directory.path] + arguments + Array(environment.values)).contains(where: { $0.utf8.contains(0) }),
              environment.keys.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) && !$0.contains("=") })
        else { throw MCPConnectionTestFailure.invalidConfiguration }

        let input = try makePipe()
        var keepParentEnds = false
        defer {
            close(input.read)
            if !keepParentEnds { close(input.write) }
        }
        let output = try makePipe()
        defer {
            close(output.write)
            if !keepParentEnds { close(output.read) }
        }
        guard fcntl(input.write, F_SETNOSIGPIPE, 1) != -1,
              fcntl(input.write, F_SETFL, O_NONBLOCK) != -1,
              fcntl(output.read, F_SETFL, O_NONBLOCK) != -1
        else { throw MCPConnectionTestFailure.launchFailed }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw MCPConnectionTestFailure.launchFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let workingDirectoryStatus: Int32
        if #available(macOS 26, *) {
            workingDirectoryStatus = posix_spawn_file_actions_addchdir(&actions, directory.path)
        } else {
            workingDirectoryStatus = posix_spawn_file_actions_addchdir_np(&actions, directory.path)
        }
        guard workingDirectoryStatus == 0,
              posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addclose(&actions, input.read) == 0,
              posix_spawn_file_actions_addclose(&actions, output.write) == 0
        else { throw MCPConnectionTestFailure.launchFailed }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw MCPConnectionTestFailure.launchFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        var signalMask = sigset_t()
        var defaultSignals = sigset_t()
        sigemptyset(&signalMask)
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGPIPE)
        sigaddset(&defaultSignals, SIGTERM)
        guard posix_spawnattr_setflags(&attributes, Int16(flags)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigmask(&attributes, &signalMask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0
        else { throw MCPConnectionTestFailure.launchFailed }

        var argv = ([command] + arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { envp.forEach { free($0) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw MCPConnectionTestFailure.launchFailed }
        argv.append(nil)
        envp.append(nil)

        // The working-directory spawn action runs before the executable
        // opens. Resolve relative paths while preserving their components,
        // including any symlink followed by a .. component.
        let candidates: [String]
        if command.contains("/") {
            candidates = [command]
        } else if let path = environment["PATH"] {
            candidates = path.split(separator: ":", omittingEmptySubsequences: false).map {
                $0.isEmpty ? "./\(command)" : "\($0)/\(command)"
            }
        } else {
            candidates = []
        }

        for candidate in candidates {
            try checkBudget()
            var pid: pid_t = 0
            let status = posix_spawn(&pid, candidate, &actions, &attributes, &argv, &envp)
            if status == 0 {
                keepParentEnds = true
                return Child(pid: pid, input: input.write, output: output.read)
            }
            guard status == ENOENT || status == ENOTDIR || status == EACCES else { break }
        }
        throw MCPConnectionTestFailure.launchFailed
    }

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { throw MCPConnectionTestFailure.launchFailed }
        var keep = false
        defer { if !keep { descriptors.forEach { close($0) } } }
        for index in descriptors.indices {
            let fd = descriptors[index]
            if fd <= STDERR_FILENO {
                let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                guard duplicate >= 0 else { throw MCPConnectionTestFailure.launchFailed }
                descriptors[index] = duplicate
                close(fd)
            } else {
                guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else { throw MCPConnectionTestFailure.launchFailed }
            }
        }
        keep = true
        return (descriptors[0], descriptors[1])
    }

    private static func writeFrame(_ frame: Data, to fd: Int32, checkBudget: () throws -> Void) throws {
        var line = frame
        line.append(0x0a)
        try line.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { throw MCPConnectionTestFailure.protocolError }
            var sent = 0
            while sent < bytes.count {
                try wait(for: POLLOUT, on: fd, checkBudget: checkBudget)
                let count = Darwin.write(fd, start.advanced(by: sent), bytes.count - sent)
                if count > 0 {
                    sent += count
                } else if count == 0 || !canRetryIO(errno) {
                    throw MCPConnectionTestFailure.unreachable
                }
            }
        }
        try checkBudget()
    }

    private static func readResponse(
        _ handshake: MCPProbeHandshake, from fd: Int32, byteLimit: Int, checkBudget: () throws -> Void
    ) throws {
        var budget = MCPProbeResponseBudget(byteLimit)
        var line = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(for: POLLIN, on: fd, checkBudget: checkBudget)
            let capacity = min(chunk.count - 1, max(0, budget.remaining)) + 1
            let count = Darwin.read(fd, &chunk, capacity)
            if count < 0 {
                if canRetryIO(errno) { continue }
                throw MCPConnectionTestFailure.unreachable
            }
            guard count > 0 else { throw MCPConnectionTestFailure.protocolError }
            for byte in chunk.prefix(count) {
                try budget.consumeByte()
                if byte == 0x0a {
                    if try handshake.negotiatedVersion(in: line, allowsStdioVersion: true) != nil { return }
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
        }
    }

    private static func wait(for event: Int32, on fd: Int32, checkBudget: () throws -> Void) throws {
        var entry = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            try checkBudget()
            // This runs on a Dispatch thread. A silent peer delays a
            // cancellation/deadline check by at most one finite poll.
            let ready = poll(&entry, 1, 20)
            if ready > 0 {
                try checkBudget()
                return
            }
            if ready < 0 && errno != EINTR { throw MCPConnectionTestFailure.unreachable }
        }
    }

    private static func canRetryIO(_ error: Int32) -> Bool {
        error == EINTR || error == EAGAIN || error == EWOULDBLOCK
    }

    private static func cleanUp(_ pid: pid_t, grace: Duration) -> Bool {
        // The unreaped leader keeps its numeric process group reserved even
        // if it exits before a member that still owns a pipe.
        if !waitForGroupExit(pid, grace: grace) {
            guard stillOwnsChild(pid) else { return false }
            killpg(pid, SIGTERM)
            if !waitForGroupExit(pid, grace: grace) {
                guard stillOwnsChild(pid) else { return false }
                killpg(pid, SIGKILL)
            }
        }
        let drained = waitForGroupExit(pid, grace: grace)
        let reaped = reapIfExited(pid)
        if !reaped { handOffReap(pid) }
        return drained && reaped
    }

    private static let reapQueue = DispatchQueue(label: "KlassTerm MCP probe reaping")

    private static func handOffReap(_ pid: pid_t) {
        // One exact-child exit notification owns the exceptional reap.
        // It holds no pipe, blocks no thread and never signals again.
        reapQueue.async {
            let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reapQueue)
            watcher.setEventHandler {
                guard !watcher.isCancelled else { return }
                _ = reapIfExited(pid)
                watcher.cancel()
            }
            watcher.activate()
            if reapIfExited(pid) { watcher.cancel() }
        }
    }

    private static func waitForGroupExit(_ pid: pid_t, grace: Duration) -> Bool {
        let deadline = ContinuousClock.now.advanced(by: grace)
        repeat {
            if !groupHasLiveMember(pid) { return true }
            if ContinuousClock.now >= deadline { return false }
            // This is a bounded sleep on the process owner, also after the
            // initiating Swift task has been cancelled.
            usleep(5_000)
        } while true
    }

    private static func groupHasLiveMember(_ pid: pid_t) -> Bool {
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, pid]
        // A bounded snapshot. If the group outgrows it, keep ownership and
        // take the same escalation path as a known live process.
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: 32)
        let stride = MemoryLayout<kinfo_proc>.stride
        var length = stride * processes.count
        let queryCount = UInt32(query.count)
        let status = processes.withUnsafeMutableBytes { output in
            sysctl(&query, queryCount, output.baseAddress, &length, nil, 0)
        }
        guard status == 0 else { return true }
        return processes.prefix(length / stride).contains { $0.kp_proc.p_stat != SZOMB }
    }

    private static func stillOwnsChild(_ pid: pid_t) -> Bool {
        var information = siginfo_t()
        while true {
            if waitid(P_PID, id_t(pid), &information, WEXITED | WNOHANG | WNOWAIT) == 0 { return true }
            if errno != EINTR { return false }
        }
    }

    private static func reapIfExited(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { return true }
            if waited >= 0 { return false }
            if errno != EINTR { return errno == ECHILD }
        }
    }
}
