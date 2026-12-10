import AppKit
import SceneKit

/// While Spindle is the wallpaper, keep the real macOS desktop picture set to a still of the scene.
/// macOS briefly draws its own desktop picture when switching Spaces or leaving a full-screen app,
/// before Spindle's window is composited again; with the mirror that moment shows the same room
/// instead of the old wallpaper. The user's own wallpaper is saved first and put back afterwards.
final class WallpaperMirror {
    private weak var window: NSWindow?
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private let defaults = UserDefaults.standard
    private static let savedKey = "originalWallpaper"   // [screen name: URL string]
    private static let savedOptionsKey = "originalWallpaperOptions"

    private var folder: URL {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spindle/Wallpaper", isDirectory: true)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        return f
    }

    init(window: NSWindow) { self.window = window }

    var isActive: Bool { timer != nil }

    func start() {
        guard !isActive else { schedule(after: 2); return }
        saveOriginal()
        // Refresh now and then (new album art, camera moves…) and shortly after anything changes.
        timer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in self?.capture() }
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            // Make sure the window is drawn again right away, and that this Space's picture matches too.
            self?.window?.orderFront(nil)
            self?.window?.contentView?.needsDisplay = true
            self?.schedule(after: 1)
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.schedule(after: 2)
        })
        schedule(after: 2.5) // give a new scene/video time to show its first frame
    }

    /// Put the user's own wallpaper back.
    func stop() {
        timer?.invalidate(); timer = nil
        pending?.cancel(); pending = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        Self.restoreOriginal()
    }

    /// Capture soon (coalesces bursts of changes).
    func schedule(after delay: TimeInterval) {
        guard isActive else { return }
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.capture() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func saveOriginal() {
        guard defaults.dictionary(forKey: Self.savedKey) == nil else { return } // still saved from before (e.g. a crash)
        var urls: [String: String] = [:], opts: [String: Data] = [:]
        for s in NSScreen.screens {
            guard let u = NSWorkspace.shared.desktopImageURL(for: s), !u.path.hasPrefix(folder.path) else { continue }
            urls[s.localizedName] = u.absoluteString
            if let o = NSWorkspace.shared.desktopImageOptions(for: s) {
                opts[s.localizedName] = try? NSKeyedArchiver.archivedData(withRootObject: Self.plist(o), requiringSecureCoding: false)
            }
        }
        defaults.set(urls, forKey: Self.savedKey)
        defaults.set(opts, forKey: Self.savedOptionsKey)
    }

    /// Restores the saved wallpaper, if one was saved (also called at launch, in case Spindle didn't quit cleanly).
    static func restoreOriginal() {
        let d = UserDefaults.standard
        guard let urls = d.dictionary(forKey: savedKey) as? [String: String] else { return }
        let opts = d.dictionary(forKey: savedOptionsKey) as? [String: Data] ?? [:]
        for s in NSScreen.screens {
            guard let str = urls[s.localizedName], let u = URL(string: str) else { continue }
            var o: [NSWorkspace.DesktopImageOptionKey: Any] = [:]
            if let data = opts[s.localizedName],
               let dict = (try? NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(data)) as? [String: Any] {
                for (k, v) in dict { o[NSWorkspace.DesktopImageOptionKey(rawValue: k)] = v }
            }
            try? NSWorkspace.shared.setDesktopImageURL(u, for: s, options: o)
        }
        d.removeObject(forKey: savedKey)
        d.removeObject(forKey: savedOptionsKey)
    }

    private static func plist(_ o: [NSWorkspace.DesktopImageOptionKey: Any]) -> [String: Any] {
        var r: [String: Any] = [:]
        for (k, v) in o {
            if let c = v as? NSColor { r[k.rawValue] = c } else if let n = v as? NSNumber { r[k.rawValue] = n }
        }
        return r
    }

    private func capture() {
        guard isActive, let window, window.isVisible,
              let screen = window.screen ?? NSScreen.screens.first,
              let view = Self.sceneView(in: window.contentView) else { return }
        let img = view.snapshot()
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return }
        // A new name each time, otherwise macOS keeps showing its cached copy.
        let url = folder.appendingPathComponent("spindle-\(Int(Date().timeIntervalSince1970)).jpg")
        do {
            try jpg.write(to: url)
            try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [
                .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
                .allowClipping: NSNumber(value: true)])
        } catch { return }
        // Keep only the newest couple of stills.
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("spindle-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for f in files.dropFirst(2) { try? FileManager.default.removeItem(at: f) }
    }

    private static func sceneView(in v: NSView?) -> SCNView? {
        guard let v else { return nil }
        if let s = v as? SCNView { return s }
        for c in v.subviews { if let s = sceneView(in: c) { return s } }
        return nil
    }
}
