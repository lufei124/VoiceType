import AppKit
import AVFoundation
import Speech
import ApplicationServices

final class OnboardingController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let keyField = NSSecureTextField(string: "")
    private var micStatus = NSTextField(labelWithString: "")
    private var speechStatus = NSTextField(labelWithString: "")
    private var accessStatus = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    var onFinished: (() -> Void)?

    static var needsSetup: Bool {
        APIKeyStore.load() == nil || !AXIsProcessTrusted() || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized
    }

    func show() {
        if let window {
            refreshStatus()
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "语音输入"
        window.titlebarAppearsTransparent = false
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false

        let icon = NSImageView(image: NSImage(systemSymbolName: "mic.circle.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 42, weight: .regular)
        icon.contentTintColor = .controlAccentColor

        let title = NSTextField(labelWithString: "设置语音输入")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        title.alignment = .center
        let body = NSTextField(wrappingLabelWithString: "按住右 Option 即实时向豆包上传语音，松开后输入终稿。Esc 停止并取消，已上传的音频无法撤回。")
        body.font = .systemFont(ofSize: 13)
        body.textColor = .secondaryLabelColor
        body.alignment = .center

        keyField.placeholderString = "粘贴 API Key"
        keyField.font = .systemFont(ofSize: 13)
        if let existing = APIKeyStore.load() { keyField.stringValue = existing }

        let form = NSStackView(views: [
            row(title: "豆包 API Key", detail: "实时识别并显示字幕", trailing: keyField),
            separator(),
            row(title: "麦克风", detail: "听取你说的话", trailing: actionButton("允许", #selector(askMic)), status: { self.micStatus = $0 }),
            separator(),
            row(title: "语音识别", detail: "可选，菜单中启用本机备用", trailing: actionButton("允许", #selector(askSpeech)), status: { self.speechStatus = $0 }),
            separator(),
            row(title: "辅助功能", detail: "把文字送进当前输入框", trailing: actionButton("打开设置", #selector(askAccess)), status: { self.accessStatus = $0 }),
        ])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 0
        form.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)

        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        form.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(form)

        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center

        let done = NSButton(title: "开始使用", target: self, action: #selector(finish))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.controlSize = .large

        let header = NSStackView(views: [icon, title, body])
        header.orientation = .vertical
        header.alignment = .centerX
        header.spacing = 6

        let root = NSStackView(views: [header, box, hint, done])
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 16
        root.edgeInsets = NSEdgeInsets(top: 28, left: 28, bottom: 24, right: 28)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(root)
        window.contentView = content
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            box.widthAnchor.constraint(equalToConstant: 464),
            form.leadingAnchor.constraint(equalTo: box.contentView!.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: box.contentView!.trailingAnchor),
            form.topAnchor.constraint(equalTo: box.contentView!.topAnchor),
            form.bottomAnchor.constraint(equalTo: box.contentView!.bottomAnchor),
            body.widthAnchor.constraint(equalToConstant: 420),
            keyField.widthAnchor.constraint(equalToConstant: 180),
        ])

        self.window = window
        refreshStatus()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func actionButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: 440).isActive = true
        return line
    }

    private func row(title: String, detail: String, trailing: NSView, status: ((NSTextField) -> Void)? = nil) -> NSView {
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 13)
        let sub = NSTextField(labelWithString: detail)
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [name, sub])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1

        var trailingViews: [NSView] = []
        if let status {
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            status(label)
            trailingViews.append(label)
        }
        trailingViews.append(trailing)
        let right = NSStackView(views: trailingViews)
        right.orientation = .horizontal
        right.spacing = 8
        right.alignment = .centerY

        let row = NSStackView(views: [labels, NSView(), right])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.edgeInsets = NSEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        row.widthAnchor.constraint(equalToConstant: 440).isActive = true
        return row
    }

    @objc private func askMic() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async { self.refreshStatus() }
        }
    }

    @objc private func askSpeech() {
        SFSpeechRecognizer.requestAuthorization { _ in
            DispatchQueue.main.async { self.refreshStatus() }
        }
    }

    @objc private func askAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        refreshStatus()
    }

    @objc private func finish() {
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            hint.stringValue = "先填入豆包 API Key。"
            return
        }
        guard APIKeyStore.save(key) else {
            hint.stringValue = "无法保存到钥匙串，请检查访问权限后重试。"
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, AXIsProcessTrusted() else {
            refreshStatus()
            hint.stringValue = "还差权限：麦克风和辅助功能都要允许。"
            return
        }
        UserDefaults.standard.set(true, forKey: "onboardingDone")
        window?.close()
        NSApp.setActivationPolicy(.accessory)
        onFinished?()
    }

    private func refreshStatus() {
        micStatus.stringValue = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? "已允许" : "未允许"
        micStatus.textColor = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? .systemGreen : .secondaryLabelColor
        let speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized
        speechStatus.stringValue = speechOK ? "已允许" : "未允许"
        speechStatus.textColor = speechOK ? .systemGreen : .secondaryLabelColor
        accessStatus.stringValue = AXIsProcessTrusted() ? "已允许" : "未允许"
        accessStatus.textColor = AXIsProcessTrusted() ? .systemGreen : .secondaryLabelColor
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
