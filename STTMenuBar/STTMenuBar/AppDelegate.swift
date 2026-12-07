import Cocoa
import AVFoundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let hotKeyMonitor = HotKeyMonitor()
    private let audioRecorder = AudioRecorder()
    private let soundPlayer = SystemSoundPlayer()
    private let transcriptionRunner: TranscriptionRunner
    private let pasteController = PasteController()
    private let recordingIndicator = RecordingIndicatorController()
    private let settings = Settings.shared
    private let permissionCoordinator: PermissionCoordinating
    private let modelManager: ModelManaging
    private let updateController: UpdateChecking

    private var isRecording = false
    private var isTranscribing = false
    private var currentRecordingURL: URL?

    private var setupWizardWindowController: SetupWizardWindowController?

    private var toggleItem: NSMenuItem?
    private var soundsItem: NSMenuItem?
    private let launchEnvironment = ProcessInfo.processInfo.environment

    override init() {
        self.permissionCoordinator = PermissionCoordinator()
        self.modelManager = ModelManager.shared
        self.transcriptionRunner = TranscriptionRunner(modelManager: ModelManager.shared)
        self.updateController = UpdateController()
        super.init()
    }

    init(
        permissionCoordinator: PermissionCoordinating,
        modelManager: ModelManaging,
        transcriptionRunner: TranscriptionRunner,
        updateController: UpdateChecking = UpdateController()
    ) {
        self.permissionCoordinator = permissionCoordinator
        self.modelManager = modelManager
        self.transcriptionRunner = transcriptionRunner
        self.updateController = updateController
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureStatusItem()
        configureHotKeyCallbacks()
        configureRecordingIndicator()

        if needsInitialSetup {
            showSetupWizard(activate: true)
        } else {
            completeLaunchAfterSetup()
        }

        runUITestLaunchHooksIfNeeded()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        setupWizardWindowController?.refreshState()
        refreshHotKeyRegistration()
    }

    private var needsInitialSetup: Bool {
        !permissionCoordinator.hasAllRequiredPermissions() || modelManager.needsSetup()
    }

    private func configureStatusItem() {
        if statusItem.button == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        }
        statusItem.length = NSStatusItem.squareLength
        if let button = statusItem.button {
            button.title = ""
            button.image = StatusIcon.image(color: .systemGreen)
            button.imagePosition = .imageOnly
            statusItem.isVisible = true
        }

        statusItem.menu = buildStatusMenu()
    }

    func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()

        let toggle = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording), keyEquivalent: "")
        toggle.target = self
        toggleItem = toggle
        menu.addItem(toggle)

        let setup = NSMenuItem(title: "Run Setup & Select Model", action: #selector(openSetupWizard), keyEquivalent: "")
        setup.target = self
        menu.addItem(setup)

        let checkForUpdatesItem = NSMenuItem(title: "Check for Updates...", action: #selector(checkForAppUpdates), keyEquivalent: "")
        checkForUpdatesItem.target = self
        checkForUpdatesItem.isEnabled = true
        menu.addItem(checkForUpdatesItem)

        menu.addItem(NSMenuItem.separator())

        let hotKeyMenu = NSMenu()
        for trigger in HotKeyMonitor.triggers {
            let item = NSMenuItem(title: trigger.title, action: #selector(selectHotKeyTrigger(_:)), keyEquivalent: "")
            item.representedObject = trigger.id
            item.state = settings.hotKeyTrigger == trigger.id ? .on : .off
            item.target = self
            hotKeyMenu.addItem(item)
        }
        let hotKeyItem = NSMenuItem(title: "Hotkey", action: nil, keyEquivalent: "")
        menu.setSubmenu(hotKeyMenu, for: hotKeyItem)
        menu.addItem(hotKeyItem)

        let sounds = NSMenuItem(title: "Sounds", action: #selector(toggleSounds), keyEquivalent: "")
        sounds.target = self
        sounds.state = settings.soundsEnabled ? .on : .off
        soundsItem = sounds
        menu.addItem(sounds)

        let prewarm = NSMenuItem(title: "Pre-warm Model on Launch", action: #selector(togglePrewarm), keyEquivalent: "")
        prewarm.target = self
        prewarm.state = settings.prewarmOnLaunch ? .on : .off
        menu.addItem(prewarm)

        let indicator = NSMenuItem(title: "Show Recording Indicator", action: #selector(toggleRecordingIndicator(_:)), keyEquivalent: "")
        indicator.target = self
        indicator.state = settings.showRecordingIndicator ? .on : .off
        menu.addItem(indicator)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    private func configureRecordingIndicator() {
        recordingIndicator.levelProvider = { [weak self] in
            self?.audioRecorder.normalizedLevel() ?? 0
        }
        recordingIndicator.onStop = { [weak self] in
            guard let self, self.isRecording else { return }
            self.stopRecording()
        }
    }

    private func refreshRecordingIndicator() {
        guard settings.showRecordingIndicator else {
            recordingIndicator.hide()
            return
        }
        if isRecording {
            recordingIndicator.showRecording()
        } else if isTranscribing {
            recordingIndicator.showTranscribing()
        } else {
            recordingIndicator.hide()
        }
    }

    private func configureHotKeyCallbacks() {
        hotKeyMonitor.onDoubleTap = { [weak self] in
            self?.toggleRecording()
        }
        hotKeyMonitor.onStartFailure = { [weak self] in
            self?.showHotkeyPermissionAlert()
        }
    }

    @objc private func toggleRecording() {
        if isTranscribing {
            return
        }

        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard permissionCoordinator.accessibilityTrusted else {
            permissionCoordinator.requestAccessibilityAccess()
            showSetupWizard(activate: true)
            return
        }

        permissionCoordinator.requestMicrophoneAccess { [weak self] granted in
            guard let self else { return }

            guard granted else {
                if self.permissionCoordinator.microphoneStatus == .denied || self.permissionCoordinator.microphoneStatus == .restricted {
                    self.permissionCoordinator.openMicrophoneSettings()
                }
                self.showSetupWizard(activate: true)
                return
            }

            guard self.modelManager.needsSetup() == false else {
                self.showSetupWizard(activate: true)
                return
            }

            // Toggling is blocked while a transcription runs, so the worker is idle here.
            // Leave it running: killing it forced a full model reload on every dictation.
            guard !self.isRecording, !self.isTranscribing else { return }

            do {
                self.currentRecordingURL = try self.audioRecorder.startRecording()
                self.isRecording = true
                self.updateStatusIcon()
                self.updateToggleTitle()
                self.refreshRecordingIndicator()
                if self.settings.soundsEnabled {
                    self.soundPlayer.playOn()
                }
            } catch {
                NSLog("Failed to start recording: %@", error.localizedDescription)
                self.showAlert(title: "Could Not Start Recording", message: error.localizedDescription)
            }
        }
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        currentRecordingURL = nil
        updateStatusIcon()
        refreshRecordingIndicator()
        // Block new toggles while the recorder captures its short tail and finalizes the file.
        setTranscribing(true)

        audioRecorder.stopRecording { [weak self] result in
            guard let self else { return }
            // Play the end sound after the tail so it is not captured into the recording.
            if self.settings.soundsEnabled {
                self.soundPlayer.playOff()
            }

            switch result {
            case .failure(let error):
                self.setTranscribing(false)
                NSLog("Failed to finish recording: %@", error.localizedDescription)
            case .success(let summary):
                self.transcribeRecording(summary)
            }
        }
    }

    private func transcribeRecording(_ summary: AudioRecorder.Summary) {
        if summary.looksSilent {
            setTranscribing(false)
            try? FileManager.default.removeItem(at: summary.url)
            guard summary.duration >= 1.0 else { return }
            showAlert(
                title: "No Audio From Microphone",
                message: "Speak recorded \(Self.formatSeconds(summary.duration)) from \"\(summary.inputDeviceName)\" but it was silent. Check that the right microphone is selected in System Settings > Sound > Input and that it is not muted."
            )
            return
        }

        transcriptionRunner.transcribe(audioURL: summary.url) { [weak self] result in
            guard let self else { return }
            self.setTranscribing(false)

            switch result {
            case .success(let text):
                guard !text.isEmpty else {
                    // Keep the file so a failed recording can be inspected.
                    NSLog("Transcription returned no text for %@ (%.2fs, peak %.4f)", summary.url.path, summary.duration, summary.peak)
                    if summary.duration < 5.0 {
                        return
                    }
                    self.showAlert(
                        title: "No Transcription Output",
                        message: "The transcription completed but returned no text. Try a longer or louder recording."
                    )
                    return
                }
                try? FileManager.default.removeItem(at: summary.url)
                self.pasteController.insertText(text)
            case .failure(let error):
                self.handleTranscriptionError(error)
            }
        }
    }

    private static func formatSeconds(_ seconds: TimeInterval) -> String {
        String(format: "%.1f seconds", seconds)
    }

    private func showAlert(title: String, message: String) {
        if isUITestMode { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    static func shouldRouteParakeetFailureToSetup(message: String) -> Bool {
        if message.contains("setup_required:") {
            return true
        }

        guard message.contains("parakeet") else { return false }
        let setupRecoverableSignals = [
            "not supported",
            "model directory is missing",
            "could not locate downloaded parakeet model artifacts",
            "bundled parakeet worker is missing"
        ]
        return setupRecoverableSignals.contains(where: { message.contains($0) })
    }

    private func handleTranscriptionError(_ error: Error) {
        if let runnerError = error as? TranscriptionRunner.RunnerError,
           runnerError == .modelSetupRequired {
            showSetupWizard(activate: true)
            return
        }

        let message = error.localizedDescription.lowercased()
        if Self.shouldRouteParakeetFailureToSetup(message: message) {
            showSetupWizard(activate: true)
            return
        }

        NSLog("Transcription failed: %@", error.localizedDescription)
        if isUITestMode {
            return
        }

        let alert = NSAlert()
        alert.messageText = "Transcription Failed"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private var isUITestMode: Bool {
        launchEnvironment["SPEAK_UI_TEST_MODE"] == "1"
    }

    private func runUITestLaunchHooksIfNeeded() {
        guard isUITestMode else { return }

        guard let simulatedError = launchEnvironment["SPEAK_UI_SIMULATE_TRANSCRIPTION_ERROR"],
              simulatedError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            let error = NSError(
                domain: "Speak.UITest",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: simulatedError]
            )
            self.handleTranscriptionError(error)
        }
    }

    private func completeLaunchAfterSetup() {
        refreshHotKeyRegistration()

        if settings.prewarmOnLaunch && modelManager.needsSetup() == false {
            transcriptionRunner.prewarm()
        }
    }

    private func refreshHotKeyRegistration() {
        hotKeyMonitor.stop()
        guard permissionCoordinator.accessibilityTrusted else { return }
        hotKeyMonitor.start()
    }

    private func ensureSetupWizard() {
        if setupWizardWindowController == nil {
            let controller = SetupWizardWindowController(
                permissionCoordinator: permissionCoordinator,
                modelManager: modelManager
            )
            controller.onSetupCompleted = { [weak self] in
                self?.completeLaunchAfterSetup()
            }
            setupWizardWindowController = controller
        }
    }

    private func showSetupWizard(activate: Bool) {
        ensureSetupWizard()
        setupWizardWindowController?.open(activate: activate)
    }

    private func showHotkeyPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "Hotkey Disabled"
        alert.informativeText = "Speak could not register the global hotkey because accessibility access is blocked. Open setup and enable Accessibility access."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func updateStatusIcon() {
        if let button = statusItem.button {
            let color: NSColor = isRecording ? .systemRed : (isTranscribing ? .systemOrange : .systemGreen)
            button.image = StatusIcon.image(color: color)
        }
    }

    private func updateToggleTitle() {
        if isTranscribing {
            toggleItem?.title = "Transcribing..."
            toggleItem?.isEnabled = false
        } else {
            toggleItem?.isEnabled = true
            toggleItem?.title = isRecording ? "Stop Recording" : "Start Recording"
        }
    }

    private func setTranscribing(_ value: Bool) {
        isTranscribing = value
        updateToggleTitle()
        updateStatusIcon()
        refreshRecordingIndicator()
    }

    @objc private func toggleRecordingIndicator(_ sender: NSMenuItem) {
        settings.showRecordingIndicator.toggle()
        sender.state = settings.showRecordingIndicator ? .on : .off
        refreshRecordingIndicator()
    }

    @objc private func selectHotKeyTrigger(_ sender: NSMenuItem) {
        guard let triggerID = sender.representedObject as? String else { return }
        settings.hotKeyTrigger = triggerID
        sender.menu?.items.forEach { $0.state = .off }
        sender.state = .on
    }

    @objc private func toggleSounds() {
        settings.soundsEnabled.toggle()
        soundsItem?.state = settings.soundsEnabled ? .on : .off
    }

    @objc private func togglePrewarm(_ sender: NSMenuItem) {
        settings.prewarmOnLaunch.toggle()
        sender.state = settings.prewarmOnLaunch ? .on : .off
        if settings.prewarmOnLaunch && modelManager.needsSetup() == false {
            transcriptionRunner.prewarm()
        }
    }

    @objc private func openSetupWizard() {
        showSetupWizard(activate: true)
    }

    @objc func checkForAppUpdates() {
        updateController.checkForUpdates()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

enum StatusIcon {
    static func image(color: NSColor, diameter: CGFloat = 14) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        let rect = NSRect(origin: .zero, size: size)
        let path = NSBezierPath(ovalIn: rect)
        path.fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}
