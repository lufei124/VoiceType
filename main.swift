// 菜单栏语音输入：按住右 Option 说话，屏幕底部实时显示字幕，松开后把识别结果粘贴到当前聚焦的输入框，按 Esc 取消。
import AppKit
import AVFoundation
import Speech
import ApplicationServices

final class WaveformView: NSView {
    private var bars: [CALayer] = []
    private let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.75, 0.45]
    private var timer: Timer?
    private var shown: CGFloat = 0
    private var t: CGFloat = 0
    var target: CGFloat = 0
    var processing = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for _ in weights {
            let b = CALayer()
            b.backgroundColor = NSColor.white.cgColor
            b.cornerRadius = 1.5
            layer!.addSublayer(b)
            bars.append(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        target = 0
        shown = 0
    }

    private func tick() {
        t += 1.0 / 30
        shown = max(target, shown * 0.82)
        let level = processing ? 0.35 : shown
        let w: CGFloat = 3, gap: CGFloat = 3
        let total = CGFloat(bars.count) * w + CGFloat(bars.count - 1) * gap
        let x0 = (bounds.width - total) / 2
        let minH: CGFloat = 3
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, b) in bars.enumerated() {
            let phase = CGFloat(i)
            let wave = processing ? 0.5 + 0.5 * sin(t * 6 - phase * 0.9) : 0.7 + 0.3 * sin(t * 9 + phase * 1.7)
            let h = minH + (bounds.height - minH) * level * weights[i] * wave
            b.frame = CGRect(x: x0 + phase * (w + gap), y: (bounds.height - h) / 2, width: w, height: h)
            b.opacity = processing ? 0.6 : 1
        }
        CATransaction.commit()
    }
}

final class CaptionOverlay {
    private let panel: NSPanel
    private let wave = WaveformView(frame: .zero)
    private let textField = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let height: CGFloat = 46
    private let minW: CGFloat = 294
    private let maxW: CGFloat = 640
    private let textX: CGFloat = 54
    private let trailing: CGFloat = 146
    private var midX: CGFloat = 0
    private var baseY: CGFloat = 0
    private var generation = 0

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: minW, height: height),
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: minW, height: height))
        content.autoresizingMask = [.width, .height]

        wave.frame = NSRect(x: 18, y: (height - 18) / 2, width: 27, height: 18)
        wave.autoresizingMask = [.maxXMargin]

        textField.font = .systemFont(ofSize: 15, weight: .medium)
        textField.lineBreakMode = .byTruncatingHead
        textField.maximumNumberOfLines = 1
        textField.frame = NSRect(x: textX, y: (height - 20) / 2, width: minW - textX - trailing, height: 20)
        textField.autoresizingMask = [.width]

        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.textColor = NSColor(white: 1, alpha: 0.42)
        hint.alignment = .right
        hint.frame = NSRect(x: minW - trailing + 10, y: (height - 14) / 2, width: trailing - 28, height: 14)
        hint.autoresizingMask = [.minXMargin]

        [wave, textField, hint].forEach(content.addSubview)

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: content.frame)
            glass.cornerRadius = height / 2
            glass.tintColor = NSColor(white: 0.06, alpha: 0.55)
            glass.contentView = content
            panel.contentView = glass
        } else {
            let fx = NSVisualEffectView(frame: content.frame)
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = height / 2
            fx.layer?.masksToBounds = true
            fx.addSubview(content)
            panel.contentView = fx
        }
    }

    func beginListening() {
        wave.processing = false
        wave.start()
        hint.stringValue = "实时上传 · Esc 取消"
        setText("")
        present()
    }

    func update(_ text: String) { setText(text) }

    func setLevel(_ level: CGFloat) { wave.target = level }

    func setProcessing() {
        wave.processing = true
        hint.stringValue = "收尾中 · Esc 取消"
    }

    func flash(_ message: String, hint hintText: String, seconds: Double) {
        wave.processing = true
        wave.start()
        hint.stringValue = hintText
        setText(message)
        present()
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.generation == g { self?.hide() }
        }
    }

    func hide() {
        generation += 1
        let g = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(frame(width: panel.frame.width, lift: -6), display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.generation == g else { return }
            self.panel.orderOut(nil)
            self.textField.stringValue = ""
            self.wave.stop()
        })
    }

    private func setText(_ text: String) {
        if text.isEmpty {
            textField.stringValue = "正在听…"
            textField.textColor = NSColor(white: 1, alpha: 0.5)
        } else {
            textField.stringValue = text
            textField.textColor = NSColor(white: 1, alpha: 0.96)
        }
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame(width: fittingWidth(), lift: 0), display: true)
        }
    }

    private func present() {
        generation += 1
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
        midX = screen.visibleFrame.midX
        baseY = screen.visibleFrame.minY + 24

        let w = fittingWidth()
        if !panel.isVisible || panel.alphaValue < 1 {
            panel.alphaValue = 0
            panel.setFrame(frame(width: w, lift: -8), display: true)
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(frame(width: w, lift: 0), display: true)
        }
    }

    private func fittingWidth() -> CGFloat {
        let textW = ceil(textField.attributedStringValue.size().width)
        return min(maxW, max(minW, textX + textW + trailing + 4))
    }

    private func frame(width: CGFloat, lift: CGFloat) -> NSRect {
        NSRect(x: (midX - width / 2).rounded(), y: baseY + lift, width: width, height: height)
    }
}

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
