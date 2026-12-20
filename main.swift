// 菜单栏语音输入：按住右 Option 说话，屏幕底部实时显示字幕，松开后把识别结果粘贴到当前聚焦的输入框，按 Esc 取消。
import AppKit
import AVFoundation
import Speech
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let overlay = CaptionOverlay()
    private let engine = AVAudioEngine()
    private let onboarding = OnboardingController()
    private var gate = DeliveryGate()
    private var target: InputTarget?
    private var stream: AudioStream?
    private var backupRequest: SFSpeechAudioBufferRecognitionRequest?
    private var backupTask: SFSpeechRecognitionTask?
    private var backupRecognizer: SFSpeechRecognizer?
    private var backupFinal: String?
    private var cloudFailed = false
    private var tapInstalled = false
    private var backupItem: NSMenuItem!
    private var optionDown = false
    private var manualResult: String?
    private var copyItem: NSMenuItem!
    private var copyGeneration = UUID()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon(recording: false)
        let menu = NSMenu()
        menu.addItem(withTitle: "按住右 Option 实时上传至豆包，松开上屏", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Esc 停止并取消，已上传的音频无法撤回", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        copyItem = menu.addItem(withTitle: "复制本次终稿（30 秒内）", action: #selector(copyResult), keyEquivalent: "")
        copyItem.target = self
        copyItem.isHidden = true
        backupItem = menu.addItem(withTitle: "故障时使用 Apple 本机识别", action: #selector(toggleBackup), keyEquivalent: "")
        backupItem.target = self
        backupItem.state = UserDefaults.standard.bool(forKey: "localBackup") ? .on : .off
        let setup = menu.addItem(withTitle: "设置引导…", action: #selector(showOnboarding), keyEquivalent: "")
        setup.target = self
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.handleFlags($0) }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.handleFlags($0); return $0 }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] in self?.handleKey($0) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] in self?.handleKey($0); return $0 }
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            // Some web editors expose a single AX element for multiple fields.
            self?.target = nil
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping),
            name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping),
            name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if OnboardingController.needsSetup || !UserDefaults.standard.bool(forKey: "onboardingDone") {
            onboarding.show()
        }
    }

    @objc private func showOnboarding() { onboarding.show() }

    @objc private func toggleBackup() {
        let enabled = backupItem.state != .on
        backupItem.state = enabled ? .on : .off
        UserDefaults.standard.set(enabled, forKey: "localBackup")
        if enabled && SFSpeechRecognizer.authorizationStatus() != .authorized {
            SFSpeechRecognizer.requestAuthorization { _ in }
        }
    }

    @objc private func appChanged(_ note: Notification) {
        guard gate.current != nil, let target,
              let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != target.pid else { return }
        self.target = nil
    }

    @objc private func sleeping() {
        optionDown = false
        cancel()
        clearManualResult()
    }

    func applicationWillTerminate(_ notification: Notification) { sleeping() }

    private func setIcon(recording: Bool) {
        let name = recording ? "mic.circle.fill" : "mic"
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "VoiceType")
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
    }

    private func handleFlags(_ event: NSEvent) {
        guard event.keyCode == 61 else { return }
        let mask = event.modifierFlags.rawValue
        let sides = UInt(NX_DEVICERALTKEYMASK | NX_DEVICELALTKEYMASK)
        let down = mask & sides == 0 ? event.modifierFlags.contains(.option) : mask & UInt(NX_DEVICERALTKEYMASK) != 0
        guard down != optionDown else { return }
        optionDown = down
        if down { start() } else if gate.recording { stop() }
    }

    private func handleKey(_ e: NSEvent) {
        if e.keyCode == 53, gate.current != nil { cancel() }
        if e.keyCode == 48 { target = nil } // Tab may move focus within a shared web view.
    }

    private func start() {
        if gate.current != nil { cancel() }
        clearManualResult()
        guard UserDefaults.standard.bool(forKey: "onboardingDone") else {
            onboarding.show()
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            overlay.flash("请在设置引导中允许麦克风", hint: "未录音", seconds: 2)
            return
        }
        let originalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let id = gate.begin()
        let cloud = AudioStream { [weak self] event in
            DispatchQueue.main.async { self?.receive(event, id: id) }
        }
        stream = cloud
        cloud.start()
        setIcon(recording: true)
        overlay.beginListening()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { fail(); return }
        let local = makeBackup(id)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            cloud.append(buffer)
            local?.append(buffer)
            guard let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += ch[i] * ch[i] }
            let db = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 1e-6))
            let level = CGFloat(min(max((db + 50) / 40, 0), 1))
            DispatchQueue.main.async {
                guard self?.gate.current == id else { return }
                self?.overlay.setLevel(level)
            }
        }
        tapInstalled = true
        engine.prepare()
        do { try engine.start() } catch { fail(); return }
        if let field = InputTarget.capture(), field.pid == originalPID { target = field }
    }

    private func makeBackup(_ id: UUID) -> SFSpeechAudioBufferRecognitionRequest? {
        guard backupItem.state == .on, SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return nil }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = false
        req.addsPunctuation = true
        backupRequest = req
        backupRecognizer = recognizer
        backupTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard result?.isFinal == true || error != nil else { return }
            DispatchQueue.main.async {
                guard let self, self.gate.current == id, self.backupTask != nil else { return }
                // Early termination (including Apple's duration limit) cannot cover the complete capture.
                if !self.gate.recording, error == nil, result?.isFinal == true {
                    self.backupFinal = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.backupTask = nil
                if self.cloudFailed { self.resolveBackup(id) }
            }
        }
        return req
    }

    private func stopAudio() {
        guard tapInstalled else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        backupRequest?.endAudio()
    }

    private func stop() {
        gate.release()
        stopAudio()
        overlay.setProcessing()
        stream?.endAudio()
        if cloudFailed, let id = gate.current { resolveBackup(id) }
    }

    private func cancel() {
        gate.cancel()
        cleanup()
        overlay.hide()
    }

    private func cleanup() {
        stream?.cancel()
        stream = nil
        stopAudio()
        backupTask?.cancel()
        backupTask = nil
        backupRecognizer = nil
        backupRequest = nil
        backupFinal = nil
        cloudFailed = false
        target = nil
        setIcon(recording: false)
    }

    private func fail() {
        gate.cancel()
        cleanup()
        overlay.flash("识别未完成，未输入文字", hint: "请重试", seconds: 2.5)
    }

    private func receive(_ event: StreamEvent, id: UUID) {
        guard gate.current == id else { return }
        switch event {
        case .preview(let text):
            overlay.update(String(text.suffix(140)))
        case .final(let text):
            deliver(text, id: id)
        case .empty:
            cancel()
        case .failed:
            cloudFailed = true
            resolveBackup(id)
        }
    }

    private func resolveBackup(_ id: UUID) {
        guard gate.current == id else { return }
        if let text = backupFinal, !text.isEmpty { deliver(text, id: id); return }
        guard backupTask != nil else { fail(); return }
        if gate.recording {
            overlay.update("豆包连接失败，正在使用本机识别")
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.gate.current == id else { return }
                self.fail()
            }
        }
    }

    private func deliver(_ text: String, id: UUID) {
        guard gate.current == id, !gate.recording else { return }
        let original = target
        let allowed = gate.claim(id, sameFocus: original != nil && original == InputTarget.capture())
        cleanup()
        if allowed, let original, Injector.paste(text, into: original) {
            overlay.hide()
        } else {
            // No automatic clipboard writes on focus change or missing AX permission.
            manualResult = text
            copyItem.isHidden = false
            let generation = copyGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                if self?.copyGeneration == generation { self?.clearManualResult() }
            }
            overlay.flash("无法确认原输入框，可在菜单栏复制终稿", hint: "保留 30 秒", seconds: 4)
        }
    }

    private func clearManualResult() {
        copyGeneration = UUID()
        manualResult = nil
        copyItem.isHidden = true
    }

    @objc private func copyResult() {
        guard let text = manualResult else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        clearManualResult()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
