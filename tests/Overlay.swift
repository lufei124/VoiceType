import AppKit

// Compile only the overlay. No hotkey monitor, microphone, network, or pasteboard.
@main
final class OverlayTest: NSObject, NSApplicationDelegate {
    private let overlay = CaptionOverlay()
    private var original: Int = 0
    private var repaired: Int = 0
    private var initialFocus: pid_t?
    private var gainedFocus = false

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = OverlayTest()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { gainedFocus = true }

    private func after(_ time: Double, _ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + time, execute: work)
    }

    private func check(_ success: Bool, _ name: String) {
        if !success {
            print("FAIL", name)
            exit(1)
        }
    }

    private func windows() -> [NSWindow] {
        NSApp.windows.filter { $0.level == .statusBar && $0.isVisible }
    }

    @discardableResult
    private func verify(_ label: String) -> NSWindow {
        let panels = windows()
        check(panels.count == 1, "one panel: \(label)")
        let w = panels[0]
        let id = CGWindowID(w.windowNumber)
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        let onScreen = info?.first?[kCGWindowIsOnscreen as String] as? Bool ?? false
        print(label, "id=\(id) activeSpace=\(w.isOnActiveSpace) visible=\(w.occlusionState.contains(.visible)) onScreen=\(onScreen) width=\(w.frame.width)")
        check(!gainedFocus && !w.isKeyWindow && !w.canBecomeKey && !w.canBecomeMain && w.ignoresMouseEvents, "no focus")
        check(w.isOnActiveSpace && w.occlusionState.contains(.visible) && onScreen && w.alphaValue > 0.99, "visibility")
        guard let screen = w.screen else { print("FAIL screen"); exit(1) }
        check(abs(w.frame.midX - screen.visibleFrame.midX) <= 1 && abs(w.frame.minY - screen.visibleFrame.minY - 24) <= 1, "position")
        return w
    }

    private func showTest() {
        overlay.beginListening()
        overlay.flash("浮条测试", hint: "未录音", seconds: 5)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        initialFocus = NSWorkspace.shared.frontmostApplication?.processIdentifier
        showTest()
        after(0.42) { [self] in
            original = verify("first").windowNumber
            overlay.update("浮条测试 · 检查切换桌面后的显示位置")
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
        }
        after(0.86) { [self] in
            let window = verify("healthy")
            check(window.windowNumber == original && window.frame.width > 294, "in-place update")
            // Simulate loss of visibility without touching another app or its Spaces.
            window.orderOut(nil)
        }
        after(1.32) { [self] in
            let window = verify("repaired")
            repaired = window.windowNumber
            check(repaired != original && window.frame.width > 294, "fresh window with preserved text")
            overlay.hide()
            showTest()
        }
        after(1.8) { [self] in
            let window = verify("next")
            check(window.windowNumber != repaired && window.frame.width == 294, "new session")
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: NSWorkspace.shared)
            overlay.hide()
        }
        after(2.3) { [self] in
            check(windows().isEmpty && !gainedFocus, "no resurrection or activation")
            print("PASS overlay, same frontmost app:", initialFocus == NSWorkspace.shared.frontmostApplication?.processIdentifier)
            NSApp.terminate(nil)
        }
    }
}
