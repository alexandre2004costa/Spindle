import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Borderless (wallpaper) windows can't normally become key; this one can, for "Adjust Camera".
final class SpindleWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = AppSettings()
    let player = NowPlayingMonitor()
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private var navidromeWindow: NSWindow?
    private var windowedFrame: NSRect?
    private var mirror: WallpaperMirror!
    let weather = WeatherWatcher()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        player.start()
        buildWindow()
        mirror = WallpaperMirror(window: window)
        if settings.reactToMusic { MusicReactor.shared.start() }
        weather.setEnabled(settings.matchWeather)
        watchTrack()
        buildStatusItem()
        applyWindowStyle()
        showWindow()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyWindowStyle() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        mirror?.stop() // give the user their own wallpaper back
    }

    /// Refresh the wallpaper still when the song (and so the album art) changes.
    private func watchTrack() {
        withObservationTracking {
            _ = player.track?.id
            _ = player.artwork
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.mirror?.schedule(after: 3)
                    self?.watchTrack()
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    // MARK: Window

    private func buildWindow() {
        window = SpindleWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Spindle"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 260)
        window.contentView = DraggableHostingView(rootView: RootView(settings: settings, player: player, weather: weather, endAdjust: { [weak self] in self?.setAdjustingCamera(false) }))
        window.center()
        window.setFrameAutosaveName("SpindleMainWindow")
    }

    @objc func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private static let windowedStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    private static var desktopLevel: NSWindow.Level { NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1) }

    private func applyWindowStyle() {
        // Full-screen wallpaper needs a borderless window; everything else uses the normal one.
        if settings.placement == .wallpaper {
            if window.styleMask.contains(.titled) {
                windowedFrame = window.frame
                window.styleMask = [.borderless]
            }
            if let screen = NSScreen.screens.first { window.setFrame(screen.frame, display: true) }
            window.isMovable = false
        } else if !window.styleMask.contains(.titled) {
            window.styleMask = Self.windowedStyle
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovable = true
            if let f = windowedFrame { window.setFrame(f, display: true) } else { window.setContentSize(NSSize(width: 1060, height: 600)); window.center() }
        }
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = true
        for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(b)?.isHidden = settings.placement == .desktop || settings.placement == .wallpaper
        }
        switch settings.placement {
        case .normal:
            window.level = .normal
            window.collectionBehavior = []
        case .floating:
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        case .desktop, .wallpaper:
            window.level = Self.desktopLevel
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        }
        window.ignoresMouseEvents = settings.clickThrough && settings.placement != .normal
        if settings.adjustingCamera {
            // Temporarily in front and clickable so the camera can be dragged.
            window.ignoresMouseEvents = false
            if settings.placement == .desktop || settings.placement == .wallpaper { window.level = .floating }
        }
        window.invalidateShadow()
        // Wallpaper mode: mirror the scene into the macOS desktop picture (see WallpaperMirror).
        if settings.placement == .wallpaper {
            if !settings.adjustingCamera { mirror?.start() }
        } else {
            mirror?.stop()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        mirror?.schedule(after: 3) // scene, camera or quality may have changed
    }

    // MARK: Menus

    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit Spindle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Spindle")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if let t = player.track {
            let head = NSMenuItem(title: "\(t.title) — \(t.artist)", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            menu.addItem(item(player.isPlaying ? "Pause" : "Play", #selector(togglePlay)))
            menu.addItem(item("Next Track", #selector(nextTrack)))
            menu.addItem(item("Previous Track", #selector(previousTrack)))
        } else {
            let head = NSMenuItem(title: "Nothing playing", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
        }
        menu.addItem(.separator())
        menu.addItem(item("Show Turntable", #selector(showWindow)))
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Scene"))
        let usingOwn = !settings.backgroundPath.isEmpty || !settings.photoScene.isEmpty
        for s in RoomScene.allCases {
            menu.addItem(item(s.title, #selector(pickScene(_:)), on: settings.scene == s && !usingOwn, tag: s.rawValue))
        }
        for e in PhotoScenes.all() {
            menu.addItem(item("Photo: " + e.spec.name, #selector(pickPhotoScene(_:)), on: settings.photoScene == e.id, tag: e.id))
        }
        menu.addItem(item("Custom Photo or Video…", #selector(chooseBackground), on: !settings.backgroundPath.isEmpty))
        if !settings.backgroundPath.isEmpty {
            menu.addItem(item("Remove Custom Background", #selector(clearBackground)))
        }
        menu.addItem(.separator())

        // Camera: distance and angle
        let camera = NSMenu()
        camera.addItem(.sectionHeader(title: "Distance"))
        for f in Framing.allCases {
            camera.addItem(item(f.title, #selector(pickFraming(_:)), on: settings.framing == f, tag: f.rawValue))
        }
        camera.addItem(.sectionHeader(title: "Angle"))
        for a in CameraAngle.allCases {
            camera.addItem(item(a.title, #selector(pickAngle(_:)), on: settings.cameraPose == a.pose, tag: a.rawValue))
        }
        camera.addItem(.separator())
        let reset = item("Reset Camera", #selector(resetCamera), on: false)
        reset.toolTip = "Back to the original view: wide, from the front"
        camera.addItem(reset)
        let adjust = item("Adjust Camera…", #selector(toggleAdjustCamera), on: settings.adjustingCamera)
        adjust.toolTip = "Drag in the room to turn the camera, scroll to zoom"
        camera.addItem(adjust)
        menu.addItem(submenu("Camera", camera))

        // Quality: blur, effects, performance
        let quality = NSMenu()
        quality.addItem(.sectionHeader(title: "Background Blur"))
        for b in BlurLevel.allCases {
            quality.addItem(item(b.title, #selector(pickBlur(_:)), on: settings.blur == b, tag: b.rawValue))
        }
        quality.addItem(.sectionHeader(title: "Effects"))
        quality.addItem(item("Glow", #selector(toggleGlow), on: settings.glow))
        quality.addItem(item("Vignette (Darker Edges)", #selector(toggleVignette), on: settings.vignette))
        quality.addItem(item("Film Grain", #selector(toggleGrain), on: settings.grain))
        quality.addItem(.sectionHeader(title: "Performance"))
        for p in Performance.allCases {
            quality.addItem(item(p.title, #selector(pickPerformance(_:)), on: settings.performance == p, tag: p.rawValue))
        }
        menu.addItem(submenu("Quality", quality))

        let atmosphere = NSMenu()
        let react = item("React to Music", #selector(toggleReactToMusic), on: settings.reactToMusic)
        react.toolTip = "The fire pulses and level lights on the turntable dance to what your Mac is playing"
        atmosphere.addItem(react)
        let tod = item("Follow Time of Day", #selector(toggleTimeOfDay), on: settings.followTimeOfDay)
        tod.toolTip = "Brighter rooms in the daytime, darker and cosier at night"
        atmosphere.addItem(tod)
        let wx = item("Match Real Weather", #selector(toggleMatchWeather), on: settings.matchWeather)
        wx.toolTip = "Show the rainy version of your room when it's raining where you are"
        atmosphere.addItem(wx)
        if settings.matchWeather {
            let st = NSMenuItem(title: "   " + weather.status, action: nil, keyEquivalent: "")
            st.isEnabled = false
            atmosphere.addItem(st)
        }
        menu.addItem(submenu("Atmosphere", atmosphere))

        let placement = NSMenu()
        for p in WindowPlacement.allCases {
            placement.addItem(item(p.title, #selector(pickPlacement(_:)), on: settings.placement == p, tag: p.rawValue))
        }
        placement.addItem(.separator())
        let ct = item("Click-Through", #selector(toggleClickThrough), on: settings.clickThrough)
        ct.toolTip = "Ignore mouse clicks when on top or pinned to the desktop"
        placement.addItem(ct)
        menu.addItem(submenu("Window", placement))

        menu.addItem(.separator())
        menu.addItem(item("Show Song Info Box", #selector(toggleTrackCard), on: settings.showTrackCard))
        menu.addItem(item("Hide Artwork When Paused", #selector(toggleHideArt), on: settings.hideArtworkWhenPaused))
        menu.addItem(item("Show Recently Played", #selector(toggleRecent), on: settings.showRecent))
        menu.addItem(item("Launch at Login", #selector(toggleLogin), on: settings.launchAtLogin))
        menu.addItem(.separator())
        menu.addItem(item("Navidrome…", #selector(showNavidrome), on: player.navidromeStatus == "Connected"))
        menu.addItem(.separator())
        menu.addItem(item("Quit Spindle", #selector(quit)))
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = sub
        return i
    }

    private func item(_ title: String, _ action: Selector, on: Bool = false, tag: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        i.representedObject = tag
        return i
    }

    @objc private func togglePlay() { player.playPause() }
    @objc private func nextTrack() { player.nextTrack() }
    @objc private func previousTrack() { player.previousTrack() }
    @objc private func pickScene(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = RoomScene(rawValue: v) {
            settings.scene = x; settings.backgroundPath = ""; settings.photoScene = ""
        }
    }
    @objc private func pickPhotoScene(_ s: NSMenuItem) {
        if let v = s.representedObject as? String { settings.photoScene = v; settings.backgroundPath = "" }
    }
    @objc private func pickFraming(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = Framing(rawValue: v) { settings.framing = x }
    }
    @objc private func pickPlacement(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = WindowPlacement(rawValue: v) {
            // A wallpaper should let clicks through to the desktop by default.
            if x == .wallpaper && settings.placement != .wallpaper { settings.clickThrough = true }
            settings.placement = x
        }
        applyWindowStyle()
        window.orderFront(nil)
    }
    @objc private func pickAngle(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = CameraAngle(rawValue: v) { settings.angle = x; settings.cameraPose = x.pose }
    }
    @objc private func pickBlur(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = BlurLevel(rawValue: v) { settings.blur = x }
    }
    @objc private func pickPerformance(_ s: NSMenuItem) {
        if let v = s.representedObject as? String, let x = Performance(rawValue: v) { settings.performance = x }
    }
    @objc private func resetCamera() {
        settings.framing = .wide
        settings.angle = .front
        settings.cameraPose = CameraPose()
    }
    @objc private func toggleAdjustCamera() { setAdjustingCamera(!settings.adjustingCamera) }

    func setAdjustingCamera(_ on: Bool) {
        settings.adjustingCamera = on
        applyWindowStyle()
        if on {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else if settings.placement == .desktop || settings.placement == .wallpaper {
            window.orderFront(nil)
        }
    }
    @objc private func toggleGlow() { settings.glow.toggle() }
    @objc private func toggleVignette() { settings.vignette.toggle() }
    @objc private func toggleGrain() { settings.grain.toggle() }
    @objc private func toggleReactToMusic() {
        settings.reactToMusic.toggle()
        if settings.reactToMusic { MusicReactor.shared.start() } else { MusicReactor.shared.stop() }
    }
    @objc private func toggleTimeOfDay() { settings.followTimeOfDay.toggle() }
    @objc private func toggleMatchWeather() {
        settings.matchWeather.toggle()
        weather.setEnabled(settings.matchWeather)
    }
    @objc private func chooseBackground() {
        let panel = NSOpenPanel()
        panel.title = "Choose a photo or video for the background"
        panel.allowedContentTypes = [.image, .movie]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { settings.backgroundPath = url.path; settings.photoScene = "" }
    }
    @objc private func clearBackground() { settings.backgroundPath = "" }
    @objc private func toggleClickThrough() { settings.clickThrough.toggle(); applyWindowStyle() }
    @objc private func toggleHideArt() { settings.hideArtworkWhenPaused.toggle() }
    @objc private func toggleRecent() { settings.showRecent.toggle() }
    @objc private func toggleTrackCard() { settings.showTrackCard.toggle() }
    @objc private func toggleLogin() { settings.launchAtLogin.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showNavidrome() {
        if navidromeWindow == nil {
            let view = NavidromeSettingsView(form: NavidromeForm()) { [weak self] in self?.player.configureNavidrome() }
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "Navidrome"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            navidromeWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        navidromeWindow?.makeKeyAndOrderFront(nil)
    }
}
