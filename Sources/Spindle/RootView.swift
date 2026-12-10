import SwiftUI

/// The 3D room with the turntable, plus the optional floating song box.
struct RootView: View {
    let settings: AppSettings
    let player: NowPlayingMonitor
    var weather: WeatherWatcher?
    /// Ends "Adjust Camera" mode (restores the window's normal placement).
    var endAdjust: () -> Void = {}

    private var isWallpaper: Bool { settings.placement == .wallpaper }

    private var roomVariant: RoomVariant {
        if !settings.photoScene.isEmpty, let e = PhotoScenes.load(id: settings.photoScene) {
            return .photo(e.spec, e.imageURL)
        }
        if !settings.backgroundPath.isEmpty { return .footage(URL(fileURLWithPath: settings.backgroundPath)) }
        // Match Real Weather: the rainy or the fire version of the chosen room
        var scene = settings.scene
        if settings.matchWeather, let raining = weather?.isRaining { scene = scene.forWeather(raining: raining) }
        if let name = scene.footageName,
           let url = Bundle.main.url(forResource: name, withExtension: "mp4", subdirectory: "Footage") {
            return .footage(url)
        }
        return scene == .rainy ? .rainy : .fireside
    }

    var body: some View {
        ZStack {
            // A custom photo/video (or a bundled real video) becomes the room behind the turntable.
            Fireside3DView(player: player, variant: roomVariant, options: settings.renderOptions,
                           onCameraChange: { settings.cameraPose = $0 }, resetPose: settings.angle.pose,
                           showArtwork: !(settings.hideArtworkWhenPaused && player.track != nil && !player.isPlaying),
                           showRecent: settings.showRecent,
                           labelColor: NSColor(calibratedRed: 0.6, green: 0.18, blue: 0.14, alpha: 1),
                           reactToMusic: settings.reactToMusic,
                           followTimeOfDay: settings.followTimeOfDay)
                .id(roomVariant) // a fresh 3D room when switching rooms
            if settings.showTrackCard {
                NowPlayingCard(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(isWallpaper ? 64 : 24)
                    .transition(.opacity)
            }
            if settings.adjustingCamera {
                AdjustCameraBar(done: endAdjust)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 40)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.4), value: settings.showTrackCard)
        .animation(.easeInOut(duration: 0.3), value: settings.adjustingCamera)
    }
}

/// Shown while the camera can be adjusted over the desktop.
struct AdjustCameraBar: View {
    let done: () -> Void
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "camera.rotate").font(.system(size: 16))
            Text("Drag to turn the camera · Scroll to zoom · Double-click to reset")
                .font(.system(size: 13, weight: .medium))
            Button("Done", action: done).keyboardShortcut(.defaultAction)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.4), radius: 16, y: 6)
    }
}

/// Compact glass card with the current track, used over the 3D room.
struct NowPlayingCard: View {
    let player: NowPlayingMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Group {
                    if let art = player.artwork {
                        Image(nsImage: art).resizable().scaledToFill()
                    } else {
                        Color(hex: 0x2A2420).overlay(Image(systemName: "music.note").foregroundStyle(.white.opacity(0.4)))
                    }
                }
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(player.track?.title ?? "Nothing playing")
                        .font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(player.track?.artist ?? "Play something in Spotify, Music or Navidrome")
                        .font(.system(size: 13)).opacity(0.75).lineLimit(1)
                }
            }
            if player.track != nil {
                ProgressRow(player: player)
                Transport(player: player)
            }
            if let src = player.authorizationNeeded { PermissionHint(source: src) }
            if let p = player.browserProblem, player.track?.source == .navidrome { BrowserHint(problem: p) }
            else if player.accessibilityNeeded { AccessibilityHint() }
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 340, alignment: .leading)
        .background(.ultraThinMaterial.opacity(0.85), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
    }
}

struct ProgressRow: View {
    let player: NowPlayingMonitor

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let p = player.progress(at: ctx.date)
            let e = player.elapsed(at: ctx.date)
            let d = player.track?.duration ?? 0
            VStack(spacing: 5) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(Color.white.opacity(0.85)).frame(width: max(4, g.size.width * p))
                    }
                }
                .frame(height: 4)
                HStack {
                    Text(Self.format(e))
                    Spacer()
                    Text("-" + Self.format(max(0, d - e)))
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .opacity(0.65)
            }
        }
    }

    static func format(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct Transport: View {
    let player: NowPlayingMonitor
    var body: some View {
        HStack(spacing: 26) {
            button("backward.fill", 16) { player.previousTrack() }
            button(player.isPlaying ? "pause.fill" : "play.fill", 22) { player.playPause() }
            button("forward.fill", 16) { player.nextTrack() }
            Spacer()
            if let src = player.track?.source {
                Text(src.displayName.uppercased()).font(.system(size: 9, weight: .bold)).tracking(1.5).opacity(0.45)
            }
        }
    }

    private func button(_ symbol: String, _ size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PermissionHint: View {
    let source: PlayerSource
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Spindle needs permission to read \(source.displayName).")
                .font(.system(size: 12, weight: .semibold))
            Button("Open Automation Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct BrowserHint: View {
    let problem: BrowserBridge.Problem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch problem {
            case .javaScriptDisabled(let b):
                Text("To control Navidrome in \(b.name), turn on “Allow JavaScript from Apple Events”.")
                    .font(.system(size: 12, weight: .semibold))
                Text(b == .safari
                     ? "Safari › Settings › Advanced › Show features for web developers, then Develop › Developer Settings…"
                     : "Chrome › View › Developer › Allow JavaScript from Apple Events")
                    .font(.system(size: 11)).opacity(0.8)
            case .notAuthorized(let b):
                Text("Spindle needs permission to control \(b.name).")
                    .font(.system(size: 12, weight: .semibold))
                Button("Open Automation Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                }
                .controlSize(.small)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct AccessibilityHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("To control Navidrome, allow Spindle in Accessibility settings.")
                .font(.system(size: 12, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Accessibility Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
