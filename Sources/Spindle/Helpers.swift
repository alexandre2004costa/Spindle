import SwiftUI

struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

// MARK: Built-in artwork (standalone mode)

enum DemoArt {
    /// A generated abstract cover so the app has something to show with no player running.
    static func cover(seed: Int, size: CGFloat = 600) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            var rng = SeededRNG(seed: UInt64(seed * 7919 + 1))
            let hue = CGFloat.random(in: 0...1, using: &rng)
            let bg = NSColor(calibratedHue: hue, saturation: 0.55, brightness: 0.35, alpha: 1)
            let fg = NSColor(calibratedHue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.95, alpha: 1)
            NSGradient(starting: bg, ending: bg.blended(withFraction: 0.5, of: .black)!)!.draw(in: rect, angle: -60)
            let style = seed % 3
            for i in 0..<9 {
                let f = CGFloat(i) / 9
                fg.withAlphaComponent(0.9 - f * 0.8).setStroke()
                let p: NSBezierPath
                switch style {
                case 0:
                    let r = size * (0.08 + f * 0.42)
                    p = NSBezierPath(ovalIn: NSRect(x: size * 0.5 - r, y: size * 0.42 - r, width: r * 2, height: r * 2))
                case 1:
                    p = NSBezierPath()
                    p.move(to: NSPoint(x: 0, y: size * (0.2 + f * 0.6)))
                    p.curve(to: NSPoint(x: size, y: size * (0.3 + f * 0.5)),
                            controlPoint1: NSPoint(x: size * 0.35, y: size * (0.9 - f * 0.4)),
                            controlPoint2: NSPoint(x: size * 0.65, y: size * (0.1 + f * 0.3)))
                default:
                    let s = size * (0.1 + f * 0.7)
                    p = NSBezierPath(rect: NSRect(x: (size - s) / 2, y: (size - s) / 2, width: s, height: s))
                }
                p.lineWidth = size * 0.012
                p.stroke()
            }
            return true
        }
    }
}

/// Bundle IDs of running apps, kept up to date by launch/quit notifications instead of
/// scanning every running app on each poll (that scan was the costliest part of polling).
@MainActor
enum RunningApps {
    private static var cache: Set<String>?
    private static var observing = false

    static var bundleIDs: Set<String> {
        if let c = cache { return c }
        observe()
        let c = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        cache = c
        return c
    }

    private static func observe() {
        guard !observing else { return }
        observing = true
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { cache = nil } // rebuilt on next use
            }
        }
    }
}
