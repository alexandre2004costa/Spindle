import AppKit
import SceneKit
import SwiftUI

let args = CommandLine.arguments

// `Spindle --navidrome-test <server> <user> <password>` prints what the server reports as now playing.
if let i = args.firstIndex(of: "--navidrome-test"), i + 3 < args.count {
    let client = NavidromeClient(config: NavidromeConfig(serverURL: args[i + 1], username: args[i + 2], password: args[i + 3]))
    Task {
        do {
            try await client.ping()
            print("ping: ok")
            if let np = try await client.nowPlaying() {
                print("now playing: \(np.title) — \(np.artist) [\(np.album)] \(Int(np.duration))s, state=\(np.state ?? "n/a"), positionMs=\(np.positionMs.map { String(Int($0)) } ?? "n/a")")
                if let u = np.coverURL, let (d, _) = try? await URLSession.shared.data(from: u) { print("cover: \(d.count) bytes, image=\(NSImage(data: d) != nil)") }
            } else {
                print("now playing: nothing for this user")
            }
        } catch { print("error: \(error.localizedDescription)") }
        exit(0)
    }
    dispatchMain()
}

// `Spindle --snapshot3d <out.png> [framing] [front|above|side] [blur=off|light|medium|strong] [rainy|footage=<path>]` renders the 3D room offscreen (used for previews).
if let i = args.firstIndex(of: "--snapshot-settings"), i + 1 < args.count {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        SettingsPreview.render(to: args[i + 1])
    }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot3d"), i + 1 < args.count {
    MainActor.assumeIsolated {
        let footage = args.first { $0.hasPrefix("footage=") }.map { URL(fileURLWithPath: String($0.dropFirst(8))) }
        let photo = args.first { $0.hasPrefix("photo=") }.flatMap { PhotoScenes.load(id: String($0.dropFirst(6))) }
        let room = FiresideScene(variant: photo.map { .photo($0.spec, $0.imageURL) }
                                 ?? footage.map { .footage($0) } ?? (args.contains("rainy") ? .rainy : .fireside))
        let framing = Framing(rawValue: args.count > i + 2 ? args[i + 2] : "wide") ?? .wide
        room.setCamera(framing, (args.compactMap { CameraAngle(rawValue: $0) }.first ?? .front).pose, animated: false)
        var opts = RenderOptions(); opts.framing = framing
        if let b = args.compactMap({ $0.hasPrefix("blur=") ? BlurLevel(rawValue: String($0.dropFirst(5))) : nil }).first { opts.blur = b }
        room.applyEffects(opts)
        if args.count > i + 2 && args[i + 2] == "fire" { // debug angle at the fireplace
            room.cameraNode.position = SCNVector3(-0.8, -0.25, -0.6)
            room.cameraNode.look(at: SCNVector3(-1.0, -0.45, -2.1))
            room.cameraNode.camera?.wantsDepthOfField = false
        }
        if args.count > i + 2 && args[i + 2] == "knob" { // debug close-up of the volume knob
            room.cameraNode.position = SCNVector3(0.15, 0.2, 0.3)
            room.cameraNode.look(at: SCNVector3(0.12, 0.075, 0.14))
            room.cameraNode.camera?.wantsDepthOfField = false
        }
        if args.count > i + 2 && args[i + 2] == "buttons" { // debug close-up of the transport buttons
            room.cameraNode.position = SCNVector3(0.083, 0.22, 0.32)
            room.cameraNode.look(at: SCNVector3(0.083, 0.075, 0.148))
            room.cameraNode.camera?.wantsDepthOfField = false
        }
        room.setArtwork(DemoArt.cover(seed: 4), labelColor: .red, title: "Slow Orbit", artist: "The Night Shift")
        func arg(_ k: String) -> Double? { args.first { $0.hasPrefix(k + "=") }.flatMap { Double($0.dropFirst(k.count + 1)) } }
        if let d = arg("daylight") { room.setDaylight(CGFloat(d)) } else { room.setDaylight(nil) }
        if let l = arg("music") { MusicReactor.shared.previewLevels = (Float(l), Float(l)); room.setReactive(true) }
        let changeAt = arg("change") // seconds into a record change
        room.setRecent((2..<7).map { DemoArt.cover(seed: $0) })
        var st = FiresideState()
        st.hasTrack = true; st.playing = true; st.duration = 240; st.position = 90; st.positionDate = .now
        st.spin.setTarget(SpinClock.speed, ramp: 0.01)
        room.update(st)
        SCNTransaction.flush()
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = room.scene
        r.pointOfView = room.cameraNode
        r.delegate = room
        r.isPlaying = true
        // Warm up particles and the arm before grabbing a frame.
        var img: NSImage?
        if footage != nil { RunLoop.main.run(until: Date().addingTimeInterval(1.5)) } // let the video start decoding
        for f in 0..<90 {
            if footage != nil { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            img = r.snapshot(atTime: Double(f) / 30, with: CGSize(width: 1920, height: 1080), antialiasingMode: .multisampling4X) }
        if let changeAt {
            // Play a record change in real time (its steps are timed on the main run loop)
            room.changeRecord()
            room.setArtwork(DemoArt.cover(seed: 9), labelColor: .red, title: "Next Song", artist: "Another Artist")
            let start = Date()
            while Date().timeIntervalSince(start) < changeAt {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 30))
                img = r.snapshot(atTime: 3 + Date().timeIntervalSince(start), with: CGSize(width: 1920, height: 1080), antialiasingMode: .multisampling4X)
            }
        }
        if let cg = img?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
        }
    }
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
