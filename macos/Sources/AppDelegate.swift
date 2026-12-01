import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Foundation

private let defaultServerURL = "http://100.81.151.98:8000"
private let serverURLDefaultsKey = "VoiceToText.serverURL"
private let hotKeySignature: OSType = 0x5654544B // "VTTK"
private let hotKeyIdentifier: UInt32 = 1

private func voiceToTextHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData = userData else {
        return OSStatus(eventNotHandledErr)
    }

    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
    delegate.handleGlobalHotKey()
    return noErr
}

private struct TranscriptionResponse: Decodable {
    let text: String
    let language: String?
}

private enum AppActivity {
    case ready
    case requestingPermission
    case recording
    case uploading
}

final class AppDelegate: NSObject, NSApplicationDelegate, AVAudioRecorderDelegate {

    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var serverMenuItem: NSMenuItem!
    private var resultMenuItem: NSMenuItem!
    private var showResultMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!

    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var lastHotKeyDate = Date.distantPast

    private var activity: AppActivity = .ready
    private var recorder: AVAudioRecorder?
    private var currentAudioURL: URL?
    private var uploadTask: URLSessionDataTask?
    private var targetApplication: NSRunningApplication?
    private var lastResultText: String?
    private var lastResultLanguage: String?
    private var tunnelManager: ManagedSSHTunnel?
    private var managedConnectionReady = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [serverURLDefaultsKey: defaultServerURL])
        configureStatusItem()
        registerGlobalHotKey()
        configureManagedConnectionIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKeyRef = hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let hotKeyHandlerRef = hotKeyHandlerRef {
            RemoveEventHandler(hotKeyHandlerRef)
        }

        uploadTask?.cancel()
        tunnelManager?.stop()
        recorder?.stop()
        recorder = nil
        removeTemporaryAudio()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "VTT"
        statusItem.button?.toolTip = "Voice to Text — Cmd+Shift+L"

        let menu = NSMenu()

        toggleMenuItem = NSMenuItem(
            title: "Start Recording (Cmd+Shift+L)",
            action: #selector(toggleFromMenu),
            keyEquivalent: ""
        )
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        statusMenuItem = NSMenuItem(title: "Status: Starting…", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        serverMenuItem = NSMenuItem(title: "Server: \(storedServerURL())", action: nil, keyEquivalent: "")
        serverMenuItem.isEnabled = false
        menu.addItem(serverMenuItem)

        resultMenuItem = NSMenuItem(title: "Last result: None", action: nil, keyEquivalent: "")
        resultMenuItem.isEnabled = false
        menu.addItem(resultMenuItem)

        showResultMenuItem = NSMenuItem(
            title: "Show Last Result…",
            action: #selector(showLastResult),
            keyEquivalent: ""
        )
        showResultMenuItem.target = self
        showResultMenuItem.isEnabled = false
        menu.addItem(showResultMenuItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(
            title: "Server Settings…",
            action: #selector(showServerSettings),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let accessibilityItem = NSMenuItem(
            title: "Accessibility Setup…",
            action: #selector(showAccessibilitySetup),
            keyEquivalent: ""
        )
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Voice to Text", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func registerGlobalHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            voiceToTextHotKeyHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &hotKeyHandlerRef
        )

        guard handlerStatus == noErr else {
            reportError("Could not install the global hot-key handler (error \(handlerStatus)).")
            return
        }

        let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: hotKeyIdentifier)
        let modifiers = UInt32(cmdKey | shiftKey)
        let registrationStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_L),
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        if registrationStatus != noErr {
            reportError(
                "Cmd+Shift+L could not be registered (error \(registrationStatus)). " +
                "Another app may already use it."
            )
        }
    }

    @objc func handleGlobalHotKey() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastHotKeyDate) >= 0.35 else { return }
            self.lastHotKeyDate = now
            self.toggleRecording()
        }
    }

    @objc private func toggleFromMenu() {
        toggleRecording()
    }

    private func toggleRecording() {
        switch activity {
        case .ready:
            guard managedConnectionReady else {
                setStatus("SSH tunnel or transcription server is not ready yet")
                return
            }
            beginRecordingRequest()
        case .recording:
            stopRecordingAndUpload()
        case .requestingPermission:
            setStatus("Waiting for microphone permission…")
        case .uploading:
            setStatus("A recording is already being transcribed…")
        }
    }

    private func beginRecordingRequest() {
        targetApplication = frontmostDestinationApplication()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startRecording()
        case .notDetermined:
            activity = .requestingPermission
            setStatus("Waiting for microphone permission…")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        self.startRecording()
                    } else {
                        self.activity = .ready
                        self.targetApplication = nil
                        self.reportMicrophoneDenied()
                    }
                }
            }
        case .denied, .restricted:
            targetApplication = nil
            reportMicrophoneDenied()
        @unknown default:
            targetApplication = nil
            reportError("macOS returned an unknown microphone permission state.")
        }
    }

    private func frontmostDestinationApplication() -> NSRunningApplication? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        if frontmost.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return nil
        }
        return frontmost
    }

    private func startRecording() {
        removeTemporaryAudio()
        let audioURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("VoiceToText-\(UUID().uuidString).wav")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]

        do {
            let newRecorder = try AVAudioRecorder(url: audioURL, settings: settings)
            newRecorder.delegate = self
            guard newRecorder.prepareToRecord(), newRecorder.record() else {
                throw NSError(
                    domain: "VoiceToText",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "AVAudioRecorder did not start."]
                )
            }

            currentAudioURL = audioURL
            recorder = newRecorder
            activity = .recording
            toggleMenuItem.title = "Stop Recording (Cmd+Shift+L)"
            statusItem.button?.title = "VTT ●"
            setStatus("Recording — press Cmd+Shift+L to stop")
        } catch {
            try? FileManager.default.removeItem(at: audioURL)
            recorder = nil
            currentAudioURL = nil
            targetApplication = nil
            activity = .ready
            reportError("Could not start microphone recording: \(error.localizedDescription)")
        }
    }

    private func stopRecordingAndUpload() {
        guard let activeRecorder = recorder, let audioURL = currentAudioURL else {
            activity = .ready
            reportError("No active recording was found.")
            return
        }

        let duration = activeRecorder.currentTime
        activity = .uploading
        activeRecorder.stop()
        recorder = nil
        toggleMenuItem.title = "Start Recording (Cmd+Shift+L)"
        statusItem.button?.title = "VTT …"

        guard duration >= 0.35 else {
            finishWithoutUpload(
                "Recording was too short. Hold Cmd+Shift+L, speak, then press it again."
            )
            return
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: audioURL.path)
            let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard byteCount > 44 else {
                finishWithoutUpload(
                    "The recording was empty. Check microphone permission and input level."
                )
                return
            }
        } catch {
            finishWithoutUpload("Could not read the recorded audio: \(error.localizedDescription)")
            return
        }

        setStatus("Transcribing…")
        upload(audioAt: audioURL)
    }

    private func finishWithoutUpload(_ message: String) {
        removeTemporaryAudio()
        targetApplication = nil
        activity = .ready
        statusItem.button?.title = "VTT"
        reportError(message)
    }

    private func upload(audioAt audioURL: URL) {
        guard let endpoint = transcriptionEndpoint() else {
            finishWithoutUpload("The saved server URL is invalid. Open Server Settings and enter an http or https URL.")
            return
        }

        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioURL)
        } catch {
            finishWithoutUpload("Could not load the recorded audio: \(error.localizedDescription)")
            return
        }

        let boundary = "VoiceToTextBoundary\(UUID().uuidString)"
        var body = Data()
        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\n")
        body.appendUTF8("Content-Type: audio/wav\r\n\r\n")
        body.append(audioData)
        body.appendUTF8("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration)

        uploadTask = session.dataTask(with: request) { [weak self] data, response, error in
            try? FileManager.default.removeItem(at: audioURL)

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.currentAudioURL = nil
                self.uploadTask = nil
                self.activity = .ready
                self.statusItem.button?.title = "VTT"

                if let error = error {
                    self.targetApplication = nil
                    self.reportError(self.networkErrorMessage(error))
                    return
                }

                guard let httpResponse = response as? HTTPURLResponse else {
                    self.targetApplication = nil
                    self.reportError("The server returned no HTTP response.")
                    return
                }

                guard (200...299).contains(httpResponse.statusCode) else {
                    self.targetApplication = nil
                    let detail = self.serverErrorDetail(from: data)
                    self.reportError(
                        "Server error HTTP \(httpResponse.statusCode)" +
                        (detail.isEmpty ? "." : ": \(detail)")
                    )
                    return
                }

                guard let data = data else {
                    self.targetApplication = nil
                    self.reportError("The server returned an empty response.")
                    return
                }

                do {
                    let result = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else {
                        self.targetApplication = nil
                        self.reportError("No speech was detected. Nothing was pasted.")
                        return
                    }

                    let language = (result.language ?? "unknown").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.handleTranscription(text: text, language: language.isEmpty ? "unknown" : language)
                } catch {
                    self.targetApplication = nil
                    self.reportError("Could not read the server response: \(error.localizedDescription)")
                }
            }
        }
        uploadTask?.resume()
    }

    private func handleTranscription(text: String, language: String) {
        lastResultText = text
        lastResultLanguage = language
        updateResultMenu(text: text, language: language)

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            targetApplication = nil
            reportError("Transcription succeeded, but macOS would not update the clipboard.")
            return
        }

        guard AXIsProcessTrusted() else {
            targetApplication = nil
            statusItem.button?.title = "VTT COPY"
            setStatus("Copied — press Cmd+V (language: \(language))")
            return
        }

        guard let destination = targetApplication, !destination.isTerminated else {
            targetApplication = nil
            statusItem.button?.title = "VTT COPY"
            setStatus("Copied — press Cmd+V (language: \(language))")
            return
        }

        guard destination.activate(options: [.activateIgnoringOtherApps]) else {
            targetApplication = nil
            statusItem.button?.title = "VTT COPY"
            setStatus("Copied — press Cmd+V (language: \(language))")
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak destination] in
            guard let self = self else { return }
            guard let destination = destination,
                NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.processIdentifier,
                self.postCommandV() else {
                self.targetApplication = nil
                self.statusItem.button?.title = "VTT COPY"
                self.setStatus("Copied — press Cmd+V (language: \(language))")
                return
            }

            self.targetApplication = nil
            self.setStatus("Paste sent (language: \(language))")
        }
    }

    private func postCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        guard activity == .recording else { return }
        self.recorder?.stop()
        self.recorder = nil
        activity = .ready
        toggleMenuItem.title = "Start Recording (Cmd+Shift+L)"
        statusItem.button?.title = "VTT"
        removeTemporaryAudio()
        targetApplication = nil
        reportError("Microphone recording failed: \(error?.localizedDescription ?? "unknown audio error")")
    }

    @objc private func showServerSettings() {
        let alert = NSAlert()
        alert.messageText = "Voice to Text Server"
        if tunnelManager != nil {
            alert.informativeText = "A managed SSH tunnel is active, so recordings currently use " +
                "\(storedServerURL()). Disable the tunnel configuration to use this direct URL."
        } else {
            alert.informativeText = "Enter the base URL. Recordings are sent to /transcribe."
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.stringValue = storedServerURL()
        input.placeholderString = defaultServerURL
        alert.accessoryView = input

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let candidate = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validURL = validatedBaseURL(candidate) else {
            reportError("Invalid server URL. Enter a complete http or https URL, such as \(defaultServerURL).")
            showServerSettings()
            return
        }

        let normalized = validURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        UserDefaults.standard.set(normalized, forKey: serverURLDefaultsKey)
        serverMenuItem.title = "Server: \(normalized)"
        setStatus("Server saved — ready")
    }

    @objc private func showAccessibilitySetup() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showLastResult() {
        guard let text = lastResultText else { return }
        let language = lastResultLanguage ?? "unknown"
        let alert = NSAlert()
        alert.messageText = "Last Transcription — \(language)"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func reportMicrophoneDenied() {
        activity = .ready
        statusItem.button?.title = "VTT"
        reportError(
            "Microphone access is unavailable. Enable Voice to Text in System Preferences → " +
            "Security & Privacy → Privacy → Microphone."
        )
    }

    private func reportError(_ message: String) {
        statusItem.button?.title = "VTT !"
        setStatus("Error: \(message)")
    }

    private func setStatus(_ message: String) {
        statusMenuItem?.title = "Status: \(singleLine(message, limit: 180))"
    }

    private func updateResultMenu(text: String, language: String) {
        resultMenuItem.title = "Last result [\(language)]: \(singleLine(text, limit: 120))"
        showResultMenuItem.isEnabled = true
    }

    private func singleLine(_ text: String, limit: Int) -> String {
        let flattened = text.replacingOccurrences(of: "\n", with: " ")
        guard flattened.count > limit else { return flattened }
        let end = flattened.index(flattened.startIndex, offsetBy: limit)
        return String(flattened[..<end]) + "…"
    }

    private func storedServerURL() -> String {
        if let configuration = tunnelManager?.configuration ?? ManagedSSHTunnel.Configuration.load() {
            return configuration.localBaseURL.absoluteString
        }
        let stored = UserDefaults.standard.string(forKey: serverURLDefaultsKey) ?? defaultServerURL
        return validatedBaseURL(stored)?.absoluteString.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        ) ?? defaultServerURL
    }

    private func validatedBaseURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            components.host != nil,
            components.query == nil,
            components.fragment == nil,
            let url = components.url else {
            return nil
        }
        return url
    }

    private func transcriptionEndpoint() -> URL? {
        guard let baseURL = validatedBaseURL(storedServerURL()),
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path + "/transcribe"
        return components.url
    }

    private func configureManagedConnectionIfNeeded() {
        guard let configuration = ManagedSSHTunnel.Configuration.load() else {
            managedConnectionReady = true
            setStatus("Ready — press Cmd+Shift+L")
            return
        }

        managedConnectionReady = false
        serverMenuItem.title = "Server: SSH tunnel → \(configuration.localBaseURL.absoluteString)"

        let manager = ManagedSSHTunnel(configuration: configuration)
        manager.onStatus = { [weak self] status in
            self?.setStatus(status)
        }
        manager.onReady = { [weak self] in
            guard let self = self else { return }
            self.managedConnectionReady = true
            self.statusItem.button?.title = "VTT"
            self.setStatus("Ready via SSH — press Cmd+Shift+L")
        }
        manager.onFailure = { [weak self] message in
            guard let self = self else { return }
            self.managedConnectionReady = false
            self.reportError(message)
        }
        tunnelManager = manager
        manager.start()
    }

    private func serverErrorDetail(from data: Data?) -> String {
        guard let data = data,
            let object = try? JSONSerialization.jsonObject(with: data, options: []),
            let dictionary = object as? [String: Any],
            let detail = dictionary["detail"] else {
            return ""
        }
        return singleLine(String(describing: detail), limit: 240)
    }

    private func networkErrorMessage(_ error: Error) -> String {
        guard let urlError = error as? URLError else {
            return "Network error: \(error.localizedDescription)"
        }

        switch urlError.code {
        case .timedOut:
            return "The server timed out after 120 seconds. Check the server and Tailscale connection."
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost:
            return "Cannot reach the transcription server. Check its URL, server status, and Tailscale connection."
        case .notConnectedToInternet:
            return "This Mac is offline. Connect to the network/Tailscale and try again."
        case .cancelled:
            return "The transcription request was cancelled."
        default:
            return "Network error: \(urlError.localizedDescription)"
        }
    }

    private func removeTemporaryAudio() {
        if let audioURL = currentAudioURL {
            try? FileManager.default.removeItem(at: audioURL)
        }
        currentAudioURL = nil
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) {
        if let data = string.data(using: .utf8) {
            append(data)
        }
    }
}
