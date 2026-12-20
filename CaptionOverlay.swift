import AppKit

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

private final class CaptionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class CaptionOverlay: NSObject {
    private var panel: CaptionPanel?
    private let surface: NSView
    private var presenting = false
    private var wasVisible = false
    private var repair: DispatchWorkItem?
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

    override init() {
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
            surface = glass
        } else {
            let fx = NSVisualEffectView(frame: content.frame)
            fx.material = .hudWindow
            fx.blendingMode = .behindWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.cornerRadius = height / 2
            fx.layer?.masksToBounds = true
            fx.addSubview(content)
            surface = fx
        }
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(spaceChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    }

    func beginListening() {
        wave.processing = false
        wave.start()
        hint.stringValue = "实时上传 · Esc 取消"
        setText("")
        present(newSession: true)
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
        present(newSession: false)
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.generation == g { self?.hide() }
        }
    }

    func hide() {
        generation += 1
        presenting = false
        repair?.cancel()
        guard let panel else { wave.stop(); return }
        let g = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(frame(width: panel.frame.width, lift: -6), display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.generation == g else { return }
            self.discardPanel()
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
        guard presenting, let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame(width: fittingWidth(), lift: 0), display: true)
        }
    }

    private func locate() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        midX = screen.visibleFrame.midX
        baseY = screen.visibleFrame.minY + 24
    }

    private func discardPanel() {
        guard let old = panel else { return }
        panel = nil
        wasVisible = false
        old.orderOut(nil)
        old.contentView = nil
        old.close()
    }

    // WindowServer can detach a long-lived panel from another app's full-screen
    // Space. A fresh window gets fresh Space membership. Keep the same views
    // so a repair never resets the caption, waveform, or flash deadline.
    private func mount(animated: Bool) {
        discardPanel()
        let rect = frame(width: fittingWidth(), lift: animated ? -8 : 0)
        let window = CaptionPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless],
                                  backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary,
                                     .stationary, .ignoresCycle]
        window.contentView = surface
        window.setFrame(rect, display: true)
        window.alphaValue = animated ? 0 : 1
        panel = window
        window.orderFrontRegardless()
        wasVisible = window.occlusionState.contains(.visible)
        guard animated else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
            window.animator().setFrame(frame(width: rect.width, lift: 0), display: true)
        }
    }

    private func present(newSession: Bool) {
        generation += 1
        locate()
        if newSession || !presenting || panel == nil {
            // If the previous panel is still fading out, replace it at full opacity.
            mount(animated: panel == nil)
        } else {
            panel?.setFrame(frame(width: fittingWidth(), lift: 0), display: true)
        }
        presenting = true
        scheduleCheck()
    }

    @objc private func spaceChanged(_ note: Notification) {
        guard presenting else { return }
        locate()
        panel?.setFrame(frame(width: fittingWidth(), lift: 0), display: true)
        scheduleCheck()
    }

    @objc private func occlusionChanged(_ note: Notification) {
        guard let panel, note.object as? NSWindow === panel else { return }
        let visible = panel.occlusionState.contains(.visible)
        // Only a visible → hidden change warrants another attempt. A newly
        // mounted panel that stays covered must not start a rebuild loop.
        if presenting && wasVisible && !visible { scheduleCheck() }
        wasVisible = visible
    }

    // Coalesce Space transitions. Never re-order a healthy panel or let an
    // old notification reopen a dismissed session. No repeating timer.
    private func scheduleCheck() {
        repair?.cancel()
        let g = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presenting, self.generation == g, let panel = self.panel else { return }
            guard !panel.isVisible || !panel.isOnActiveSpace || !panel.occlusionState.contains(.visible) else { return }
            self.locate()
            self.mount(animated: false)
        }
        repair = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
    }

    private func fittingWidth() -> CGFloat {
        let textW = ceil(textField.attributedStringValue.size().width)
        return min(maxW, max(minW, textX + textW + trailing + 4))
    }

    private func frame(width: CGFloat, lift: CGFloat) -> NSRect {
        NSRect(x: (midX - width / 2).rounded(), y: baseY + lift, width: width, height: height)
    }
}
