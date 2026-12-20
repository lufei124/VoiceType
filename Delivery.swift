import AppKit
import ApplicationServices

// The same gate arbitrates cloud, optional on-device and timeout callbacks.
// All transitions are made on the main queue, including focus validation.
struct DeliveryGate {
    private(set) var current: UUID?
    private(set) var recording = false

    mutating func begin() -> UUID {
        let id = UUID()
        current = id
        recording = true
        return id
    }

    mutating func release() {
        recording = false
    }

    mutating func cancel() {
        current = nil
        recording = false
    }

    mutating func claim(_ id: UUID, sameFocus: Bool) -> Bool {
        guard current == id, !recording else { return false }
        cancel()
        return sameFocus
    }
}

struct InputTarget: Equatable {
    let pid: pid_t
    let window: AXUIElement
    let field: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && CFEqual(lhs.window, rhs.window) && CFEqual(lhs.field, rhs.field)
    }

    static func capture() -> InputTarget? {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        func attribute(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success else { return nil }
            return value
        }
        guard let w = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID(),
              let f = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID()
        else { return nil }
        let field = f as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.12)
        guard let role = attribute(field, kAXRoleAttribute) as? String,
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { return nil }
        var settable: DarwinBoolean = false
        let editable = AXUIElementIsAttributeSettable(field, kAXSelectedTextRangeAttribute as CFString, &settable) == .success && settable.boolValue
        guard editable || [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else { return nil }
        return InputTarget(pid: pid, window: w as! AXUIElement, field: field)
    }
}

enum Injector {
    private static var restoration: (change: Int, items: [NSPasteboardItem])?

    static func paste(_ text: String, into target: InputTarget) -> Bool {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem]
        if let prior = restoration, prior.change == pb.changeCount {
            saved = prior.items
        } else {
            saved = pb.pasteboardItems?.map { item -> NSPasteboardItem in
                let copy = NSPasteboardItem()
                for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
                return copy
            } ?? []
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false),
              InputTarget.capture() == target else { return false }
        pb.clearContents()
        guard pb.setString(text, forType: .string) else {
            if !saved.isEmpty { pb.writeObjects(saved) }
            return false
        }
        let change = pb.changeCount
        restoration = (change, saved)
        down.flags = .maskCommand
        up.flags = .maskCommand
        // Address this process, never the global HID stream.
        down.postToPid(target.pid)
        up.postToPid(target.pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard restoration?.change == change else { return }
            restoration = nil
            guard pb.changeCount == change else { return }
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
        return true
    }
}
