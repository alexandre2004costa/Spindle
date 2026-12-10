import AppKit
import CoreImage
import Observation

enum PlayerSource: String, Codable, CaseIterable {
    case music, spotify, navidrome
    var bundleID: String {
        switch self {
        case .spotify: "com.spotify.client"
        case .music: "com.apple.Music"
        case .navidrome: ""
        }
    }
    var displayName: String {
        switch self {
        case .spotify: "Spotify"
        case .music: "Music"
        case .navidrome: "Navidrome"
        }
    }
    /// Desktop apps we can query and control with AppleScript.
    var isScriptable: Bool { self != .navidrome }
}

struct Track: Equatable, Codable, Sendable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var source: PlayerSource
}

struct RecentItem: Codable, Identifiable {
    var track: Track
    var artwork: Data?
    var id: String { track.source.rawValue + track.id }
}

/// Record rotation as a pure function of time, with motor spin-up / spin-down ramps.
struct SpinClock {
    static let speed: Double = 200 // 33⅓ rpm in degrees per second
    private var startAngle = 0.0, startDate = Date(), v0 = 0.0, v1 = 0.0, ramp = 0.001

    func velocity(at d: Date) -> Double {
        let t = max(0, d.timeIntervalSince(startDate))
        return t >= ramp ? v1 : v0 + (v1 - v0) * t / ramp
    }

    func angle(at d: Date) -> Double {
        let t = max(0, d.timeIntervalSince(startDate))
        if t < ramp { return startAngle + v0 * t + (v1 - v0) * t * t / (2 * ramp) }
        return startAngle + v0 * ramp + (v1 - v0) * ramp / 2 + v1 * (t - ramp)
    }

    mutating func setTarget(_ target: Double, ramp r: Double, now: Date = .now) {
        let a = angle(at: now).truncatingRemainder(dividingBy: 360)
        let v = velocity(at: now)
        startAngle = a; v0 = v; v1 = target; ramp = r; startDate = now
    }
}

private struct Snapshot {
    var source: PlayerSource
    var playing: Bool
    var track: Track?
    var position: Double
    var artworkURL: String?
}

private enum Scripts {
    // Fields are separated by ASCII 31 (unit separator).
    static let spotify = """
    tell application id "com.spotify.client"
        set sep to character id 31
        set pstate to player state as string
        if pstate is "stopped" then return pstate
        try
            set t to current track
            return pstate & sep & (name of t) & sep & (artist of t) & sep & (album of t) & sep & ((duration of t) as string) & sep & ((player position) as string) & sep & (artwork url of t) & sep & (id of t)
        on error
            return "stopped"
        end try
    end tell
    """

    static let music = """
    tell application id "com.apple.Music"
        set sep to character id 31
        set pstate to player state as string
        if pstate is "stopped" then return pstate
        try
            set t to current track
            return pstate & sep & (name of t) & sep & (artist of t) & sep & (album of t) & sep & ((duration of t) as string) & sep & ((player position) as string) & sep & "" & sep & (persistent ID of t)
        on error
            return "stopped"
        end try
    end tell
    """

    static let musicArtwork = """
    tell application id "com.apple.Music"
        try
            return raw data of artwork 1 of current track
        end try
    end tell
    """
}

@Observable @MainActor
final class NowPlayingMonitor {
    private(set) var track: Track?
    private(set) var artwork: NSImage?
    private(set) var tint = NSColor(calibratedRed: 0.45, green: 0.35, blue: 0.75, alpha: 1)
    private(set) var isPlaying = false
    private(set) var isSpinning = false
    private(set) var recent: [RecentItem] = []
    private(set) var authorizationNeeded: PlayerSource?
    private(set) var spin = SpinClock()

    @ObservationIgnored private var position = 0.0
    @ObservationIgnored private var positionDate = Date()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var scripts: [PlayerSource: NSAppleScript] = [:]
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var spinDownTask: Task<Void, Never>?

    /// Last result from the Navidrome server, if configured.
    private(set) var navidromeStatus: String?
    @ObservationIgnored private var navidromeSnap: Snapshot?
    /// Position anchor: `position` seconds at `date`, advancing while `playing`.
    @ObservationIgnored private var navidromeAnchor: (id: String, position: Double, date: Date, playing: Bool)?
    @ObservationIgnored private var navidromeTask: Task<Void, Never>?
    @ObservationIgnored private var navidromeClient: NavidromeClient?
    /// Play/pause toggled from Spindle. The web player doesn't always tell the server when it
    /// pauses, so we track it locally until the server reports something different.
    @ObservationIgnored private var navidromeOverride: (id: String, serverState: String?, vanished: Bool)?
    @ObservationIgnored private var lastNavidromeState: String?
    @ObservationIgnored private var browser: BrowserBridge?
    /// Why the Navidrome browser tab can't be read/controlled, if it can't.
    private(set) var browserProblem: BrowserBridge.Problem?
    /// Set when a media-key press failed for lack of Accessibility permission.
    private(set) var accessibilityNeeded = false

    /// Snapshot of playback for the 3D renderer.
    var fireside: FiresideState {
        FiresideState(spin: spin, hasTrack: track != nil, position: position, positionDate: positionDate,
                      playing: isPlaying, duration: track?.duration ?? 0)
    }

    // MARK: Time

    func elapsed(at date: Date) -> Double {
        guard let track else { return 0 }
        let e = position + (isPlaying ? date.timeIntervalSince(positionDate) : 0)
        return track.duration > 0 ? min(max(0, e), track.duration) : max(0, e)
    }

    func progress(at date: Date) -> Double {
        guard let track, track.duration > 0 else { return 0 }
        return elapsed(at: date) / track.duration
    }

    // MARK: Lifecycle

    func start() {
        loadRecent()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        let dnc = DistributedNotificationCenter.default()
        for name in ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"] {
            dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.poll() }
            }
        }
        configureNavidrome()
        poll()
    }

    /// (Re)starts polling the Navidrome server with the saved settings.
    func configureNavidrome() {
        navidromeTask?.cancel()
        navidromeSnap = nil
        navidromeAnchor = nil
        navidromeOverride = nil
        let config = NavidromeConfig.load()
        guard config.isComplete else { navidromeStatus = nil; navidromeClient = nil; browser = nil; browserProblem = nil; return }
        navidromeClient = NavidromeClient(config: config)
        browser = BrowserBridge(serverURL: config.serverURL)
        navidromeTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fetchNavidrome()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func fetchNavidrome() async {
        guard let client = navidromeClient else { return }
        do {
            let np = try await client.nowPlaying()
            updateNavidrome(np)
            navidromeStatus = "Connected"
        } catch {
            navidromeSnap = nil
            navidromeStatus = error.localizedDescription
        }
        poll()
    }

    private func updateNavidrome(_ np: NavidromeClient.NowPlaying?) {
        guard let np else {
            // A paused track drops out of the server's now-playing list after a while; keep showing it.
            if navidromeOverride != nil, navidromeAnchor?.playing == false {
                navidromeOverride?.vanished = true
                return
            }
            navidromeSnap = nil; navidromeAnchor = nil; navidromeOverride = nil
            return
        }
        let now = Date()
        if let o = navidromeOverride {
            let serverChangedState = np.state != nil && np.state != o.serverState
            let serverMoved = np.positionMs.map { abs($0 / 1000 - (navidromeAnchor?.position ?? 0)) > 3 } ?? false
                && navidromeAnchor?.playing == false
            if o.id != np.id || serverChangedState || o.vanished || serverMoved {
                navidromeOverride = nil // the server knows better now
            } else {
                lastNavidromeState = np.state
                return // keep our locally tracked play/pause
            }
        }
        lastNavidromeState = np.state
        if let ms = np.positionMs {
            // Navidrome 0.58+: real position and play/pause state.
            navidromeAnchor = (np.id, ms / 1000, now, np.state.map { $0 == "playing" } ?? true)
        } else if navidromeAnchor?.id != np.id {
            // Older servers only say "minutes ago": estimate from when the track first appeared.
            navidromeAnchor = (np.id, Double(np.minutesAgo) * 60, now, true)
        }
        let track = Track(id: np.id, title: np.title, artist: np.artist, album: np.album, duration: np.duration, source: .navidrome)
        navidromeSnap = Snapshot(source: .navidrome, playing: true, track: track, position: 0,
                                 artworkURL: np.coverURL?.absoluteString)
    }

    func poll() {
        recheckAccessibility()
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var snaps: [Snapshot] = []
        for src in PlayerSource.allCases where src.isScriptable && running.contains(src.bundleID) {
            if let s = query(src) { snaps.append(s) }
        }
        if let n = navidromeSnap {
            var n = n
            if let st = browser?.state() {
                // Real state straight from the web player tab.
                n.playing = !st.paused
                n.position = st.time
                navidromeOverride = nil
                navidromeAnchor = navidromeAnchor.map { ($0.id, st.time, Date(), !st.paused) }
            } else if let a = navidromeAnchor, n.track?.id == a.id {
                // Re-derive the estimated position each poll.
                let pos = a.position + (a.playing ? Date().timeIntervalSince(a.date) : 0)
                let d = n.track?.duration ?? 0
                n.position = d > 0 ? min(pos, d) : pos
                n.playing = a.playing && (d == 0 || pos < d + 5)
            }
            snaps.append(n)
        }
        if browserProblem != browser?.problem { browserProblem = browser?.problem }
        let chosen = snaps.first { $0.playing && $0.track != nil }
            ?? snaps.first { $0.track != nil && $0.source == track?.source }
            ?? snaps.first { $0.track != nil }
        apply(chosen)
    }

    // MARK: Transport

    func playPause() { send("playpause", key: .playPause) }
    func nextTrack() { send("next track", key: .next) }
    func previousTrack() { send("previous track", key: .previous) }

    /// Navidrome's web player can't be scripted, so press the media key instead and
    /// re-check the server once the player has had time to report the change.
    private func pressMediaKey(_ key: MediaKey) {
        // Best: click the web player's own button in the browser tab.
        let action: BrowserBridge.Action = key == .playPause ? .playPause : key == .next ? .next : .previous
        let done = browser?.perform(action) ?? false
        if let browser, done {
            accessibilityNeeded = false
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(0.3))
                self?.poll()
                for delay in [0.8, 2.0] {
                    try? await Task.sleep(for: .seconds(delay))
                    await self?.fetchNavidrome()
                }
            }
            return
        }
        browserProblem = browser?.problem
        accessibilityNeeded = !key.press()
        guard !accessibilityNeeded else { return }
        if key == .playPause, let a = navidromeAnchor {
            let now = Date()
            let pos = a.position + (a.playing ? now.timeIntervalSince(a.date) : 0)
            navidromeAnchor = (a.id, pos, now, !a.playing)
            navidromeOverride = (a.id, lastNavidromeState, false)
            poll()
        }
        Task { [weak self] in
            for delay in [0.8, 2.0] {
                try? await Task.sleep(for: .seconds(delay))
                await self?.fetchNavidrome()
            }
        }
    }

    func recheckAccessibility() {
        if accessibilityNeeded && MediaKey.isTrusted { accessibilityNeeded = false }
    }

    private func send(_ command: String, key: MediaKey) {
        guard let src = track?.source else { return }
        guard src.isScriptable else { pressMediaKey(key); return }
        var err: NSDictionary?
        NSAppleScript(source: "tell application id \"\(src.bundleID)\" to \(command)")?.executeAndReturnError(&err)
        poll()
    }

    // MARK: Internals

    private func apply(_ s: Snapshot?) {
        let now = Date()
        let newTrack = s?.track
        let playing = (s?.playing ?? false) && newTrack != nil

        if newTrack?.id != track?.id || newTrack?.source != track?.source {
            track = newTrack
            position = s?.position ?? 0
            positionDate = now
            artwork = nil
            if let s, let t = newTrack { loadArtwork(for: t, url: s.artworkURL) }
        } else if newTrack != track {
            track = newTrack
        }

        if let s, newTrack != nil {
            if abs(elapsed(at: now) - s.position) > 1.5 || playing != isPlaying {
                position = s.position
                positionDate = now
            }
        }

        if playing != isPlaying {
            isPlaying = playing
            spinDownTask?.cancel()
            if playing {
                isSpinning = true
                spin.setTarget(SpinClock.speed, ramp: 0.7, now: now)
            } else {
                spin.setTarget(0, ramp: 1.4, now: now)
                spinDownTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.6))
                    guard let self, !Task.isCancelled, !self.isPlaying else { return }
                    self.isSpinning = false
                }
            }
        }
    }

    private func script(for src: PlayerSource) -> NSAppleScript? {
        if let s = scripts[src] { return s }
        guard let s = NSAppleScript(source: src == .spotify ? Scripts.spotify : Scripts.music) else { return nil }
        var err: NSDictionary?
        guard s.compileAndReturnError(&err) else {
            NSLog("Spindle: failed to compile \(src.displayName) script: \(String(describing: err))")
            return nil
        }
        scripts[src] = s
        return s
    }

    private func query(_ src: PlayerSource) -> Snapshot? {
        guard let script = script(for: src) else { return nil }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            NSLog("Spindle: \(src.displayName) query failed: \(err)")
            if (err[NSAppleScript.errorNumber] as? Int) == -1743 { authorizationNeeded = src }
            return nil
        }
        if authorizationNeeded == src { authorizationNeeded = nil }

        let parts = (out.stringValue ?? "").components(separatedBy: "\u{1F}")
        guard parts.count >= 8 else {
            return Snapshot(source: src, playing: false, track: nil, position: 0, artworkURL: nil)
        }
        func num(_ s: String) -> Double { Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        var duration = num(parts[4])
        if src == .spotify { duration /= 1000 } // Spotify reports milliseconds
        let id = parts[7].isEmpty ? parts[1] + "|" + parts[2] : parts[7]
        let t = Track(id: id, title: parts[1], artist: parts[2], album: parts[3], duration: duration, source: src)
        return Snapshot(source: src, playing: parts[0] == "playing", track: t,
                        position: num(parts[5]), artworkURL: parts[6].isEmpty ? nil : parts[6])
    }

    private func loadArtwork(for t: Track, url: String?) {
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            var data: Data?
            if let url, let u = URL(string: url) {
                data = try? await URLSession.shared.data(from: u).0
            } else if t.source == .music {
                var err: NSDictionary?
                data = NSAppleScript(source: Scripts.musicArtwork)?.executeAndReturnError(&err).data
                if let d = data, NSImage(data: d) == nil { data = nil }
            }
            if data == nil { data = await Self.storeArtwork(for: t) }
            guard let self, !Task.isCancelled, self.track?.id == t.id else { return }
            self.setArtwork(data, for: t)
        }
    }

    /// Fallback for streamed tracks without embedded artwork: public iTunes Search API.
    nonisolated private static func storeArtwork(for t: Track) async -> Data? {
        var c = URLComponents(string: "https://itunes.apple.com/search")!
        let useAlbum = !t.album.isEmpty
        c.queryItems = [
            .init(name: "term", value: "\(t.artist) \(useAlbum ? t.album : t.title)"),
            .init(name: "entity", value: useAlbum ? "album" : "song"),
            .init(name: "limit", value: "1"),
        ]
        guard let url = c.url,
              let (d, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let first = (json["results"] as? [[String: Any]])?.first,
              let art = first["artworkUrl100"] as? String,
              let big = URL(string: art.replacingOccurrences(of: "100x100bb", with: "600x600bb"))
        else { return nil }
        return try? await URLSession.shared.data(from: big).0
    }

    private func setArtwork(_ data: Data?, for t: Track) {
        if let data, let img = NSImage(data: data) {
            artwork = img
            if let c = Self.averageColor(img) { tint = c }
            addRecent(t, image: img)
        } else {
            artwork = nil
            addRecent(t, image: nil)
        }
    }

    // MARK: Recently played

    private var recentURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spindle", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("recent.json")
    }

    private func loadRecent() {
        if let d = try? Data(contentsOf: recentURL), let items = try? JSONDecoder().decode([RecentItem].self, from: d) {
            recent = items
        }
    }

    private func addRecent(_ t: Track, image: NSImage?) {
        let key = { (x: Track) in x.album.isEmpty ? x.id : x.artist + "|" + x.album }
        recent.removeAll { key($0.track) == key(t) }
        recent.insert(RecentItem(track: t, artwork: image.flatMap { Self.jpegThumbnail($0) }), at: 0)
        if recent.count > 10 { recent.removeLast(recent.count - 10) }
        if let d = try? JSONEncoder().encode(recent) { try? d.write(to: recentURL) }
    }

    // MARK: Image helpers

    static func jpegThumbnail(_ img: NSImage, size: Int = 256) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    static func averageColor(_ img: NSImage) -> NSColor? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let ci = CIImage(cgImage: cg)
        guard let f = CIFilter(name: "CIAreaAverage",
                               parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)]),
              let out = f.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let c = NSColor(calibratedRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        // Lift dark / dull covers so the ambient glow stays visible.
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(calibratedHue: h, saturation: min(1, s * 1.25), brightness: max(b, 0.55), alpha: 1)
    }

    // MARK: Debug

    /// Fake playback state for `--snapshot` renders.
    func loadDemo(artwork img: NSImage) {
        track = Track(id: "demo", title: "Slow Orbit", artist: "The Night Shift", album: "Late Signals",
                      duration: 241, source: .music)
        position = 96; positionDate = .now
        artwork = img
        if let c = Self.averageColor(img) { tint = c }
        isPlaying = true; isSpinning = true
        recent = (0..<6).map { i in
            RecentItem(track: Track(id: "r\(i)", title: "Track \(i)", artist: "Artist", album: "Album \(i)", duration: 200, source: .music),
                       artwork: Self.jpegThumbnail(DemoArt.cover(seed: i + 2)))
        }
    }
}
