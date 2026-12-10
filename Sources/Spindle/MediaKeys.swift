import AppKit
import ApplicationServices

/// Simulates the keyboard's media keys (⏮ ⏯ ⏭). macOS routes them to whatever is the current
/// "Now Playing" app, e.g. the browser tab running Navidrome's web player.
/// Posting key events needs Accessibility permission.
enum MediaKey: Int32 {
    case playPause = 16 // NX_KEYTYPE_PLAY
    case next = 17      // NX_KEYTYPE_NEXT
    case previous = 18  // NX_KEYTYPE_PREVIOUS

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends the user to Accessibility settings.
    static func requestAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Returns false if Accessibility permission is missing.
    @discardableResult
    func press() -> Bool {
        guard Self.isTrusted else {
            Self.requestAccess()
            return false
        }
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((rawValue << 16) | ((down ? 0xA : 0xB) << 8))
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: data1, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
        return true
    }
}
