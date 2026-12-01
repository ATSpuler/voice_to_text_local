import Foundation

final class ManagedSSHTunnel {
    struct Configuration {
        static let enabledKey = "VoiceToText.sshTunnelEnabled"
        static let jumpTargetKey = "VoiceToText.sshJumpTarget"
        static let destinationTargetKey = "VoiceToText.sshDestinationTarget"
        static let remoteProjectPathKey = "VoiceToText.sshRemoteProjectPath"
        static let localPortKey = "VoiceToText.sshLocalPort"
        static let remotePortKey = "VoiceToText.sshRemotePort"

        let jumpTarget: String
        let destinationTarget: String
        let remoteProjectPath: String
        let localPort: Int
        let remotePort: Int

        var localBaseURL: URL {
            return URL(string: "http://127.0.0.1:\(localPort)")!
        }

        static func load(from defaults: UserDefaults = .standard) -> Configuration? {
            guard defaults.bool(forKey: enabledKey),
                let jump = defaults.string(forKey: jumpTargetKey),
                let destination = defaults.string(forKey: destinationTargetKey),
                let projectPath = defaults.string(forKey: remoteProjectPathKey),
                validSSHTarget(jump),
                validSSHTarget(destination),
                projectPath.hasPrefix("/"),
                !projectPath.contains("\n") else {
                return nil
            }

            let localPort = defaults.integer(forKey: localPortKey)
            let remotePort = defaults.integer(forKey: remotePortKey)
            guard (1...65_535).contains(localPort), (1...65_535).contains(remotePort) else {
                return nil
            }

            return Configuration(
                jumpTarget: jump,
                destinationTarget: destination,
                remoteProjectPath: projectPath,
                localPort: localPort,
                remotePort: remotePort
            )
        }

        private static func validSSHTarget(_ value: String) -> Bool {
            guard !value.isEmpty, !value.hasPrefix("-") else { return false }
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._%+-@:")
            return value.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    var onStatus: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onFailure: ((String) -> Void)?

    let configuration: Configuration

    private var bootstrapProcess: Process?
    private var tunnelProcess: Process?
    private var healthTask: URLSessionDataTask?
    private var retryWorkItem: DispatchWorkItem?
    private var monitorWorkItem: DispatchWorkItem?
    private var stopped = false
    private var ready = false
    private var consecutiveHealthFailures = 0
    // A client launch gets one opportunity to start its dedicated tmux
    // session.  Once that session has been killed, reconnecting the tunnel
    // must never bring the GPU workload back on its own.
    private var mayBootstrapRemoteServer = true

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func start() {
        stopped = false
        ready = false
        mayBootstrapRemoteServer = true
        retryWorkItem?.cancel()
        retryWorkItem = nil
        monitorWorkItem?.cancel()
        monitorWorkItem = nil
        beginConnectionAttempt()
    }

    private func beginConnectionAttempt() {
        guard !stopped else { return }
        let canBootstrap = mayBootstrapRemoteServer
        mayBootstrapRemoteServer = false
        onStatus?("Checking SSH tunnel…")
        probeHealth { [weak self] healthy in
            guard let self = self, !self.stopped else { return }
            if healthy {
                self.markReady()
            } else if canBootstrap {
                self.bootstrapRemoteServer()
            } else {
                // Reconnect only the SSH tunnel.  In particular, do not
                // restart Whisper after an administrator or user kills it.
                self.startTunnel()
            }
        }
    }

    func stop() {
        stopped = true
        healthTask?.cancel()
        healthTask = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
        monitorWorkItem?.cancel()
        monitorWorkItem = nil

        if let process = bootstrapProcess, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        if let process = tunnelProcess, process.isRunning {
            process.terminate()
        }
        bootstrapProcess = nil
        tunnelProcess = nil

        // Always clean up the app-specific session.  This also closes the
        // small race where Quit arrives while the bootstrap SSH command is
        // still finishing on the remote machine.
        stopManagedRemoteServer()
    }

    private func bootstrapRemoteServer() {
        onStatus?("Starting remote transcription server…")

        let healthURL = "http://127.0.0.1:\(configuration.remotePort)/"
        let projectPath = shellQuote(configuration.remoteProjectPath)
        let serverCommand = shellQuote(".venv/bin/python server.py")
        let remoteCommand = "cd \(projectPath) && " +
            "if tmux has-session -t voice_server_native 2>/dev/null; then exit 0; fi; " +
            "if curl --silent --fail --max-time 2 \(healthURL) >/dev/null 2>&1; then exit 0; fi; " +
            "tmux new-session -d -s voice_server_native \(serverCommand)"

        let process = Process()
        let standardError = Pipe()
        process.launchPath = "/usr/bin/ssh"
        process.arguments = commonSSHArguments() + [configuration.destinationTarget, remoteCommand]
        process.standardOutput = Pipe()
        process.standardError = standardError
        bootstrapProcess = process

        process.terminationHandler = { [weak self, weak process] finishedProcess in
            let errorData = standardError.fileHandleForReading.readDataToEndOfFile()
            let detail = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            DispatchQueue.main.async {
                guard let self = self, !self.stopped, self.bootstrapProcess === process else { return }
                self.bootstrapProcess = nil
                guard finishedProcess.terminationStatus == 0 else {
                    self.failAndRetry(
                        "Could not start the remote server over SSH" +
                        (detail.isEmpty ? "." : ": \(self.singleLine(detail))")
                    )
                    return
                }
                self.startTunnel()
            }
        }

        do {
            try process.run()
        } catch {
            bootstrapProcess = nil
            failAndRetry("Could not run /usr/bin/ssh: \(error.localizedDescription)")
        }
    }

    private func stopManagedRemoteServer() {
        let process = Process()
        process.launchPath = "/usr/bin/ssh"
        process.arguments = commonSSHArguments() + [
            configuration.destinationTarget,
            "tmux kill-session -t voice_server_native 2>/dev/null || true",
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        // applicationWillTerminate is synchronous.  Waiting here ensures the
        // app-owned GPU process is actually stopped before the client exits.
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Shutdown is best-effort when SSH itself is unavailable.
        }
    }

    private func startTunnel() {
        onStatus?("Opening SSH tunnel…")

        let process = Process()
        let standardError = Pipe()
        process.launchPath = "/usr/bin/ssh"
        process.arguments = commonSSHArguments() + [
            "-N",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-L", "127.0.0.1:\(configuration.localPort):127.0.0.1:\(configuration.remotePort)",
            configuration.destinationTarget,
        ]
        process.standardOutput = Pipe()
        process.standardError = standardError
        tunnelProcess = process

        process.terminationHandler = { [weak self, weak process] finishedProcess in
            let errorData = standardError.fileHandleForReading.readDataToEndOfFile()
            let detail = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            DispatchQueue.main.async {
                guard let self = self, !self.stopped, self.tunnelProcess === process else { return }
                self.tunnelProcess = nil
                self.ready = false
                self.failAndRetry(
                    "SSH tunnel stopped (status \(finishedProcess.terminationStatus))" +
                    (detail.isEmpty ? "." : ": \(self.singleLine(detail))")
                )
            }
        }

        do {
            try process.run()
            waitForServer(attempt: 1)
        } catch {
            tunnelProcess = nil
            failAndRetry("Could not open the SSH tunnel: \(error.localizedDescription)")
        }
    }

    private func waitForServer(attempt: Int) {
        guard !stopped else { return }
        probeHealth { [weak self] healthy in
            guard let self = self, !self.stopped else { return }
            if healthy {
                self.markReady()
                return
            }

            guard attempt < 90 else {
                if let process = self.tunnelProcess, process.isRunning {
                    process.terminate()
                }
                self.failAndRetry(
                    "The SSH tunnel opened, but the transcription server was not ready after 180 seconds."
                )
                return
            }

            if attempt % 5 == 0 {
                self.onStatus?("Waiting for Whisper model… (\(attempt * 2)s)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.waitForServer(attempt: attempt + 1)
            }
        }
    }

    private func probeHealth(completion: @escaping (Bool) -> Void) {
        var request = URLRequest(url: configuration.localBaseURL)
        request.timeoutInterval = 3
        healthTask = URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            let healthy = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            DispatchQueue.main.async {
                guard let self = self, !self.stopped else { return }
                self.healthTask = nil
                completion(healthy)
            }
        }
        healthTask?.resume()
    }

    private func markReady() {
        ready = true
        consecutiveHealthFailures = 0
        onReady?()
        scheduleHealthMonitor()
    }

    private func failAndRetry(_ message: String) {
        guard !stopped else { return }
        ready = false
        monitorWorkItem?.cancel()
        monitorWorkItem = nil
        onFailure?(message)
        scheduleReconnect()
    }

    private func scheduleReconnect(after delay: TimeInterval = 3) {
        guard !stopped else { return }
        retryWorkItem?.cancel()
        onStatus?("SSH unavailable — retrying automatically…")

        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.retryWorkItem = nil
            self.beginConnectionAttempt()
        }
        retryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleHealthMonitor(after delay: TimeInterval = 10) {
        guard !stopped, ready else { return }
        monitorWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.stopped, self.ready else { return }
            self.monitorWorkItem = nil
            self.checkConnectionHealth()
        }
        monitorWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func checkConnectionHealth() {
        probeHealth { [weak self] healthy in
            guard let self = self, !self.stopped, self.ready else { return }
            if healthy {
                self.consecutiveHealthFailures = 0
                self.scheduleHealthMonitor()
                return
            }

            self.consecutiveHealthFailures += 1
            guard self.consecutiveHealthFailures >= 2 else {
                self.scheduleHealthMonitor(after: 3)
                return
            }

            self.ready = false
            if let process = self.tunnelProcess, process.isRunning {
                process.terminate()
            } else {
                self.failAndRetry("The SSH connection was lost.")
            }
        }
    }

    private func commonSSHArguments() -> [String] {
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ConnectionAttempts=1",
            "-J", configuration.jumpTarget,
        ]
    }

    private func shellQuote(_ value: String) -> String {
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func singleLine(_ value: String) -> String {
        return value.replacingOccurrences(of: "\n", with: " ")
    }
}
