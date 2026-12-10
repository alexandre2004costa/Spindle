import AVFoundation
import SceneKit
import SwiftUI

/// Things the settings window can't do by just changing a setting (they touch the window, audio, …).
struct SettingsActions {
    var setPlacement: (WindowPlacement) -> Void
    var setClickThrough: (Bool) -> Void
    var setReactToMusic: (Bool) -> Void
    var setMatchWeather: (Bool) -> Void
    var adjustCamera: () -> Void
    var chooseBackground: () -> Void
    var navidromeChanged: () -> Void
    /// Something visible changed (refreshes the wallpaper still).
    var didChange: () -> Void
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let player: NowPlayingMonitor
    let weather: WeatherWatcher
    let navidrome: NavidromeForm
    let actions: SettingsActions

    var body: some View {
        TabView {
            RoomTab(settings: settings, actions: actions)
                .tabItem { Label("Room", systemImage: "sofa") }
            CameraTab(settings: settings, actions: actions)
                .tabItem { Label("Camera", systemImage: "camera") }
            QualityTab(settings: settings)
                .tabItem { Label("Quality", systemImage: "sparkles") }
            AtmosphereTab(settings: settings, weather: weather, actions: actions)
                .tabItem { Label("Atmosphere", systemImage: "cloud.sun") }
            WindowTab(settings: settings, actions: actions)
                .tabItem { Label("Window", systemImage: "macwindow") }
            MusicTab(player: player, form: navidrome, actions: actions)
                .tabItem { Label("Music", systemImage: "music.note") }
        }
        .frame(width: 640, height: 540)
        .onChange(of: visibleKey) { actions.didChange() }
    }

    /// Everything that changes how the room looks.
    private var visibleKey: String {
        "\(settings.scene)|\(settings.photoScene)|\(settings.backgroundPath)|\(settings.renderOptions)|\(settings.followTimeOfDay)|\(settings.showRecent)|\(settings.showTrackCard)"
    }
}

// MARK: Room

private struct RoomChoice: Identifiable, Hashable {
    enum Kind: Hashable { case room(RoomScene), photo(String), custom }
    let kind: Kind
    let title: String
    let subtitle: String
    var id: Kind { kind }
}

private struct RoomTab: View {
    @Bindable var settings: AppSettings
    let actions: SettingsActions
    private let thumbs = RoomThumbnails.shared

    private var choices: [RoomChoice] {
        var c = RoomScene.allCases.map { s in
            RoomChoice(kind: .room(s), title: s.shortTitle, subtitle: s.footageName != nil ? "Real video" : "3D room")
        }
        c += PhotoScenes.all().map { RoomChoice(kind: .photo($0.id), title: $0.spec.name, subtitle: "Photo scene") }
        if !settings.backgroundPath.isEmpty {
            c.append(RoomChoice(kind: .custom, title: URL(fileURLWithPath: settings.backgroundPath).lastPathComponent,
                                subtitle: "Your photo or video"))
        }
        return c
    }

    private var selected: RoomChoice.Kind {
        if !settings.photoScene.isEmpty { return .photo(settings.photoScene) }
        if !settings.backgroundPath.isEmpty { return .custom }
        return .room(settings.scene)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Choose the room around your turntable.").foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 14)], spacing: 14) {
                    ForEach(choices) { c in
                        RoomCard(choice: c, image: thumbs.image(for: c.kind, customPath: settings.backgroundPath),
                                 selected: selected == c.kind) { pick(c.kind) }
                    }
                }
                HStack {
                    Button("Use Your Own Photo or Video…") { actions.chooseBackground() }
                    if !settings.backgroundPath.isEmpty {
                        Button("Remove It") { settings.backgroundPath = "" }
                    }
                    Spacer()
                }
                if settings.matchWeather {
                    Label("Match Real Weather is on: the rainy or fire version of your room is shown depending on the weather.",
                          systemImage: "cloud.rain")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
    }

    private func pick(_ k: RoomChoice.Kind) {
        switch k {
        case .room(let s): settings.scene = s; settings.photoScene = ""; settings.backgroundPath = ""
        case .photo(let id): settings.photoScene = id; settings.backgroundPath = ""
        case .custom: settings.photoScene = ""
        }
    }
}

private struct RoomCard: View {
    let choice: RoomChoice
    let image: NSImage?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    Rectangle().fill(.black.opacity(0.85))
                    if let image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3))
                HStack(spacing: 4) {
                    if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) }
                    Text(choice.title).font(.callout.weight(.medium)).lineLimit(1)
                }
                Text(choice.subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Small preview pictures of each room, made once in the background.
@Observable @MainActor
final class RoomThumbnails {
    static let shared = RoomThumbnails()
    private var cache: [String: NSImage] = [:]
    @ObservationIgnored private var pending: Set<String> = []

    fileprivate func image(for kind: RoomChoice.Kind, customPath: String) -> NSImage? {
        let key: String
        switch kind {
        case .room(let s): key = "room:" + s.rawValue
        case .photo(let id): key = "photo:" + id
        case .custom: key = "custom:" + customPath
        }
        if let i = cache[key] { return i }
        guard !pending.contains(key) else { return nil }
        pending.insert(key)
        let size = CGSize(width: 400, height: 225)
        DispatchQueue.global(qos: .utility).async {
            let img: NSImage?
            switch kind {
            case .room(let s):
                if let name = s.footageName,
                   let url = Bundle.main.url(forResource: name, withExtension: "mp4", subdirectory: "Footage") {
                    img = Self.frame(of: url)
                } else {
                    img = Self.render(s == .rainy ? .rainy : .fireside, size: size)
                }
            case .photo(let id):
                img = PhotoScenes.load(id: id).flatMap { NSImage(contentsOf: $0.imageURL) }
            case .custom:
                let url = URL(fileURLWithPath: customPath)
                img = NSImage(contentsOf: url) ?? Self.frame(of: url)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.pending.remove(key)
                    if let img { self.cache[key] = img }
                }
            }
        }
        return nil
    }

    nonisolated private static func frame(of url: URL) -> NSImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 270)
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: 2, preferredTimescale: 600), actualTime: nil) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }

    nonisolated private static func render(_ v: RoomVariant, size: CGSize) -> NSImage? {
        let room = FiresideScene(variant: v)
        room.setCamera(.wide, CameraPose(), animated: false)
        room.setArtwork(DemoArt.cover(seed: 4), labelColor: .red, title: "Spindle", artist: "")
        room.setDaylight(nil)
        SCNTransaction.flush()
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = room.scene
        r.pointOfView = room.cameraNode
        r.delegate = room
        r.isPlaying = true
        var img: NSImage?
        for f in 0..<24 { img = r.snapshot(atTime: Double(f) / 12, with: size, antialiasingMode: .multisampling2X) }
        return img
    }
}

// MARK: Camera

private struct CameraTab: View {
    @Bindable var settings: AppSettings
    let actions: SettingsActions

    private func pose(_ k: WritableKeyPath<CameraPose, Double>) -> Binding<Double> {
        Binding(get: { settings.cameraPose[keyPath: k] },
                set: { var p = settings.cameraPose; p[keyPath: k] = $0; settings.cameraPose = p.clamped() })
    }

    var body: some View {
        Form {
            Section("Distance") {
                Picker("Distance", selection: $settings.framing) {
                    ForEach(Framing.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            Section("Angle") {
                HStack {
                    ForEach(CameraAngle.allCases) { a in
                        Button { settings.angle = a; settings.cameraPose = a.pose } label: {
                            Label(a.title, systemImage: settings.cameraPose == a.pose ? "checkmark.circle.fill" : "circle")
                        }
                    }
                }
                LabeledContent("Turn") {
                    Slider(value: pose(\.yaw), in: CameraPose.yawRange) { Text("Turn") } minimumValueLabel: {
                        Image(systemName: "arrow.uturn.left")
                    } maximumValueLabel: { Image(systemName: "arrow.uturn.right") }.labelsHidden()
                }
                LabeledContent("Height") {
                    Slider(value: pose(\.pitch), in: CameraPose.pitchRange) { Text("Height") } minimumValueLabel: {
                        Image(systemName: "arrow.down")
                    } maximumValueLabel: { Image(systemName: "arrow.up") }.labelsHidden()
                }
                LabeledContent("Zoom") {
                    // Slider right = closer
                    Slider(value: Binding(get: { CameraPose.zoomRange.upperBound + CameraPose.zoomRange.lowerBound - settings.cameraPose.zoom },
                                          set: { v in pose(\.zoom).wrappedValue = CameraPose.zoomRange.upperBound + CameraPose.zoomRange.lowerBound - v }),
                           in: CameraPose.zoomRange) { Text("Zoom") } minimumValueLabel: {
                        Image(systemName: "minus.magnifyingglass")
                    } maximumValueLabel: { Image(systemName: "plus.magnifyingglass") }.labelsHidden()
                }
            }
            Section {
                HStack {
                    Button("Reset Camera") {
                        settings.framing = .wide; settings.angle = .front; settings.cameraPose = CameraPose()
                    }
                    Button("Adjust Camera With the Mouse…") { actions.adjustCamera() }
                    Spacer()
                }
                Text("You can also drag in the room to turn the camera, scroll to zoom and double-click to reset. In wallpaper mode use Adjust Camera first.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Quality

private struct QualityTab: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section("Background blur") {
                Picker("Blur", selection: $settings.blur) {
                    ForEach(BlurLevel.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                Text("Softens what's behind the turntable, like a camera lens.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Effects") {
                Toggle("Glow around lights", isOn: $settings.glow)
                Toggle("Vignette (darker edges)", isOn: $settings.vignette)
                Toggle("Film grain", isOn: $settings.grain)
            }
            Section("Performance") {
                Picker("Frame rate", selection: $settings.performance) {
                    ForEach(Performance.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup).labelsHidden()
                Text("Spindle pauses by itself whenever the room can't be seen, so this only matters while it's visible.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Atmosphere

private struct AtmosphereTab: View {
    @Bindable var settings: AppSettings
    let weather: WeatherWatcher
    let actions: SettingsActions

    var body: some View {
        Form {
            Section {
                Toggle("React to music", isOn: Binding(get: { settings.reactToMusic }, set: { actions.setReactToMusic($0) }))
                Text("The fire pulses with the bass and the level lights on the front of the turntable follow the music. macOS asks once for permission to capture audio; nothing is recorded.")
                    .font(.callout).foregroundStyle(.secondary)
                if settings.reactToMusic { LevelMeter() }
            }
            Section {
                Toggle("Follow time of day", isOn: $settings.followTimeOfDay)
                Text("The 3D rooms are brighter in the daytime and darker and cosier at night.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Match real weather", isOn: Binding(get: { settings.matchWeather }, set: { actions.setMatchWeather($0) }))
                Text("Shows the rainy version of your room while it's raining where you are. macOS asks once for your location; it's rounded to about 1 km and sent to Open-Meteo every 15 minutes.")
                    .font(.callout).foregroundStyle(.secondary)
                if settings.matchWeather {
                    Label(weather.status, systemImage: weather.isRaining == true ? "cloud.rain.fill" : weather.isRaining == false ? "sun.max.fill" : "location")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Live loudness and bass, to show the music is being heard.
private struct LevelMeter: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { _ in
            let l = MusicReactor.shared.levels()
            VStack(alignment: .leading, spacing: 6) {
                bar("Level", CGFloat(l.level))
                bar("Bass", CGFloat(l.bass))
                if l.level < 0.01 {
                    Text("Not hearing anything yet. Play some music, and check System Settings › Privacy & Security › Audio Capture if it stays silent.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func bar(_ name: String, _ v: CGFloat) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 40, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, g.size.width * v))
                }
            }
            .frame(height: 8)
        }
    }
}

// MARK: Window

private struct WindowTab: View {
    @Bindable var settings: AppSettings
    let actions: SettingsActions

    var body: some View {
        Form {
            Section("Where the turntable appears") {
                Picker("Placement", selection: Binding(get: { settings.placement }, set: { actions.setPlacement($0) })) {
                    ForEach(WindowPlacement.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup).labelsHidden()
                Toggle("Click-through", isOn: Binding(get: { settings.clickThrough }, set: { actions.setClickThrough($0) }))
                    .disabled(settings.placement == .normal)
                Text("Click-through lets clicks pass to whatever is behind. In wallpaper mode the buttons, knob and record still work.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("In the room") {
                Toggle("Show the song info box", isOn: $settings.showTrackCard)
                Toggle("Show recently played albums", isOn: $settings.showRecent)
                Toggle("Hide the album art while paused", isOn: $settings.hideArtworkWhenPaused)
            }
            Section {
                Toggle("Open Spindle when you log in", isOn: $settings.launchAtLogin)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Music

private struct MusicTab: View {
    let player: NowPlayingMonitor
    let form: NavidromeForm
    let actions: SettingsActions

    var body: some View {
        Form {
            Section("Now playing") {
                if let t = player.track {
                    LabeledContent("Song", value: "\(t.title) — \(t.artist)")
                    LabeledContent("From", value: t.source.displayName)
                } else {
                    Text("Nothing playing right now.").foregroundStyle(.secondary)
                }
                Text("Spotify and Apple Music are followed automatically.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Navidrome") {
                NavidromeSettingsView(form: form, onSave: actions.navidromeChanged, embedded: true)
                if let s = player.navidromeStatus {
                    Label(s, systemImage: s == "Connected" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(s == "Connected" ? .green : .orange)
                }
            }
        }
        .formStyle(.grouped)
    }
}

extension RoomScene {
    var shortTitle: String {
        switch self {
        case .realFire: "Real Fireplace"
        case .realRain: "Real Rainy Window"
        case .fireside: "Fireside Room"
        case .rainy: "Rainy Day Room"
        }
    }
}

// MARK: Preview (debug)

enum SettingsPreview {
    /// `Spindle --snapshot-settings <dir>`: renders each tab to PNGs (used to check the layout).
    @MainActor
    static func render(to dir: String) {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "spindle.preview")!)
        let player = NowPlayingMonitor()
        let weather = WeatherWatcher()
        let a = SettingsActions(setPlacement: { settings.placement = $0 }, setClickThrough: { settings.clickThrough = $0 },
                                setReactToMusic: { settings.reactToMusic = $0 }, setMatchWeather: { settings.matchWeather = $0 },
                                adjustCamera: {}, chooseBackground: {}, navidromeChanged: {}, didChange: {})
        let tabs: [(String, AnyView)] = [
            ("room", AnyView(RoomTab(settings: settings, actions: a))),
            ("camera", AnyView(CameraTab(settings: settings, actions: a))),
            ("quality", AnyView(QualityTab(settings: settings))),
            ("atmosphere", AnyView(AtmosphereTab(settings: settings, weather: weather, actions: a))),
            ("window", AnyView(WindowTab(settings: settings, actions: a))),
            ("music", AnyView(MusicTab(player: player, form: NavidromeForm(), actions: a))),
            ("full", AnyView(SettingsView(settings: settings, player: player, weather: weather, navidrome: NavidromeForm(), actions: a))),
        ]
        for (name, view) in tabs {
            let host = NSHostingView(rootView: view.frame(width: 640, height: 540).background(Color(nsColor: .windowBackgroundColor)))
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
            w.contentView = host
            w.orderFrontRegardless()
            w.setFrameOrigin(NSPoint(x: -3000, y: -3000)) // off screen
            RunLoop.main.run(until: Date().addingTimeInterval(name == "room" ? 6 : 0.6)) // room thumbnails render in the background
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
            }
            w.orderOut(nil)
        }
    }
}
