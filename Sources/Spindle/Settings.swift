import Foundation
import Observation
import ServiceManagement

/// The room around the 3D turntable.
enum RoomScene: String, CaseIterable, Identifiable {
    case realFire, realRain, fireside, rainy
    var id: String { rawValue }
    /// Bundled real-video room, if this scene is one.
    var footageName: String? { self == .realFire ? "fireplace" : self == .realRain ? "rain-window" : nil }
    /// The same kind of room for the given weather (video stays video, 3D stays 3D).
    func forWeather(raining: Bool) -> RoomScene {
        switch self {
        case .realFire, .realRain: raining ? .realRain : .realFire
        case .fireside, .rainy: raining ? .rainy : .fireside
        }
    }
    var title: String {
        switch self {
        case .realFire: "Real Fireplace (Video)"
        case .realRain: "Real Rainy Window (Video)"
        case .fireside: "Fireside Room (3D)"
        case .rainy: "Rainy Day Room (3D)"
        }
    }
}

/// How close the camera is.
enum Framing: String, CaseIterable, Identifiable {
    case wide, medium, close
    var id: String { rawValue }
    var title: String {
        switch self {
        case .wide: "Wide"
        case .medium: "Medium"
        case .close: "Close-up"
        }
    }
}

/// Camera orbit around the turntable, relative to the framing's starting view.
struct CameraPose: Equatable {
    /// Radians around the deck (negative = swing to the left).
    var yaw = 0.0
    /// Radians of extra height (positive = look down from above).
    var pitch = 0.0
    /// Distance multiplier (smaller = closer).
    var zoom = 1.0

    static let yawRange = -1.4...0.9
    static let pitchRange = -0.3...0.95
    static let zoomRange = 0.5...1.7

    func clamped() -> CameraPose {
        CameraPose(yaw: min(max(yaw, Self.yawRange.lowerBound), Self.yawRange.upperBound),
                   pitch: min(max(pitch, Self.pitchRange.lowerBound), Self.pitchRange.upperBound),
                   zoom: min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound))
    }
}

/// Preset camera angles (menu); dragging in the room fine-tunes from there.
enum CameraAngle: String, CaseIterable, Identifiable {
    case front, above, side
    var id: String { rawValue }
    var pose: CameraPose {
        switch self {
        case .front: CameraPose()
        case .above: CameraPose(pitch: 0.6)
        case .side: CameraPose(yaw: -1.0, pitch: -0.05)
        }
    }
    var title: String {
        switch self {
        case .front: "Front"
        case .above: "From Above"
        case .side: "From the Side"
        }
    }
}

/// Strength of the depth-of-field blur on the background.
enum BlurLevel: String, CaseIterable, Identifiable {
    case off, light, medium, strong
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// Camera f-number: smaller = blurrier background (nil = no blur).
    var fStop: CGFloat? {
        switch self {
        case .off: nil
        case .light: 1.4
        case .medium: 0.5
        case .strong: 0.22
        }
    }
}

/// Rendering cost vs. quality.
enum Performance: String, CaseIterable, Identifiable {
    case battery, balanced, high
    var id: String { rawValue }
    var title: String {
        switch self {
        case .battery: "Battery Saver (20 fps)"
        case .balanced: "Balanced (30 fps)"
        case .high: "High Quality (60 fps)"
        }
    }
    var fps: Int { self == .battery ? 20 : self == .balanced ? 30 : 60 }
}

/// Everything that changes how the 3D room is rendered.
struct RenderOptions: Equatable {
    var framing: Framing = .wide
    var pose = CameraPose()
    var blur: BlurLevel = .medium
    var glow = true
    var vignette = true
    var grain = true
    var performance: Performance = .balanced
}

enum WindowPlacement: String, CaseIterable, Identifiable {
    case normal, floating, desktop, wallpaper
    var id: String { rawValue }
    var title: String {
        switch self {
        case .wallpaper: "Wallpaper (Full Screen, Behind Icons)"
        case .normal: "Normal Window"
        case .floating: "Always on Top"
        case .desktop: "Pinned to Desktop"
        }
    }
}

@Observable @MainActor
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults

    var scene: RoomScene { didSet { defaults.set(scene.rawValue, forKey: "scene") } }
    var framing: Framing { didSet { defaults.set(framing.rawValue, forKey: "framing") } }
    /// Last preset picked in the menu (double-click in the room returns to it).
    var angle: CameraAngle { didSet { defaults.set(angle.rawValue, forKey: "angle") } }
    /// The actual camera position, including any dragging/zooming.
    var cameraPose: CameraPose {
        didSet {
            defaults.set(cameraPose.yaw, forKey: "cameraYaw")
            defaults.set(cameraPose.pitch, forKey: "cameraPitch")
            defaults.set(cameraPose.zoom, forKey: "cameraZoom")
        }
    }
    /// Temporarily bring the window forward so the camera can be dragged (not saved).
    var adjustingCamera = false
    var blur: BlurLevel { didSet { defaults.set(blur.rawValue, forKey: "blur") } }
    var glow: Bool { didSet { defaults.set(glow, forKey: "glow") } }
    var vignette: Bool { didSet { defaults.set(vignette, forKey: "vignette") } }
    var grain: Bool { didSet { defaults.set(grain, forKey: "grain") } }
    var performance: Performance { didSet { defaults.set(performance.rawValue, forKey: "performance") } }
    var placement: WindowPlacement { didSet { defaults.set(placement.rawValue, forKey: "placement") } }
    var clickThrough: Bool { didSet { defaults.set(clickThrough, forKey: "clickThrough") } }
    var hideArtworkWhenPaused: Bool { didSet { defaults.set(hideArtworkWhenPaused, forKey: "hideArtworkWhenPaused") } }
    /// Sleeves of recently played albums stacked on the table.
    var showRecent: Bool { didSet { defaults.set(showRecent, forKey: "showRecent") } }
    /// The floating song/controls box over the 3D room (the room has its own buttons).
    var showTrackCard: Bool { didSet { defaults.set(showTrackCard, forKey: "showTrackCard") } }
    /// Path of a user-chosen image or video shown as the room behind the turntable ("" = none).
    var backgroundPath: String { didSet { defaults.set(backgroundPath, forKey: "backgroundPath") } }
    /// Selected photo scene (folder name in Photo Scenes, "" = none); overrides `scene`.
    var photoScene: String { didSet { defaults.set(photoScene, forKey: "photoScene") } }
    /// Fire pulses and level LEDs follow the music playing on the Mac (needs audio-capture permission).
    var reactToMusic: Bool { didSet { defaults.set(reactToMusic, forKey: "reactToMusic") } }
    /// Lighting follows the local time (darker and cosier at night).
    var followTimeOfDay: Bool { didSet { defaults.set(followTimeOfDay, forKey: "followTimeOfDay") } }
    /// Show the rainy version of the room when it's raining outside (needs location permission).
    var matchWeather: Bool { didSet { defaults.set(matchWeather, forKey: "matchWeather") } }

    var renderOptions: RenderOptions {
        RenderOptions(framing: framing, pose: cameraPose, blur: blur, glow: glow, vignette: vignette, grain: grain, performance: performance)
    }

    init(defaults d: UserDefaults = .standard) {
        defaults = d
        d.register(defaults: ["showRecent": true, "showTrackCard": true, "glow": true, "vignette": true, "grain": true,
                              "followTimeOfDay": true])
        scene = RoomScene(rawValue: d.string(forKey: "scene") ?? "") ?? .realFire
        framing = Framing(rawValue: d.string(forKey: "framing") ?? "") ?? .wide
        let savedAngle = CameraAngle(rawValue: d.string(forKey: "angle") ?? "") ?? .front
        angle = savedAngle
        cameraPose = d.object(forKey: "cameraZoom") == nil ? savedAngle.pose
            : CameraPose(yaw: d.double(forKey: "cameraYaw"), pitch: d.double(forKey: "cameraPitch"), zoom: d.double(forKey: "cameraZoom"))
        blur = BlurLevel(rawValue: d.string(forKey: "blur") ?? "") ?? .medium
        glow = d.bool(forKey: "glow")
        vignette = d.bool(forKey: "vignette")
        grain = d.bool(forKey: "grain")
        performance = Performance(rawValue: d.string(forKey: "performance") ?? "") ?? .balanced
        placement = WindowPlacement(rawValue: d.string(forKey: "placement") ?? "") ?? .normal
        clickThrough = d.bool(forKey: "clickThrough")
        hideArtworkWhenPaused = d.bool(forKey: "hideArtworkWhenPaused")
        showRecent = d.bool(forKey: "showRecent")
        showTrackCard = d.bool(forKey: "showTrackCard")
        backgroundPath = d.string(forKey: "backgroundPath") ?? ""
        photoScene = d.string(forKey: "photoScene") ?? ""
        reactToMusic = d.bool(forKey: "reactToMusic")
        followTimeOfDay = d.bool(forKey: "followTimeOfDay")
        matchWeather = d.bool(forKey: "matchWeather")
    }

    /// Only works when running from the bundled .app.
    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Spindle: launch at login failed: \(error)")
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }
}
