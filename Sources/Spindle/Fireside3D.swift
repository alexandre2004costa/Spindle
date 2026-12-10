import AppKit
import AVFoundation
import CoreVideo
import Metal
import SceneKit
import UniformTypeIdentifiers
import SwiftUI

/// Playback state handed from the main thread to the render thread.
struct FiresideState {
    var spin = SpinClock()
    var hasTrack = false
    var position = 0.0
    var positionDate = Date()
    var playing = false
    var duration = 0.0

    func progress(at d: Date) -> Double {
        guard hasTrack, duration > 0 else { return 0 }
        let e = position + (playing ? d.timeIntervalSince(positionDate) : 0)
        return min(1, max(0, e / duration))
    }
}

/// A photoreal-ish 3D living room: turntable on a walnut console, stone fireplace behind.
/// Units are metres. The table top is at y = 0, the floor at y = -0.76.
/// Which room surrounds the turntable.
enum RoomVariant: Hashable {
    case fireside, rainy
    /// Real footage (a looping video or a photo) behind the 3D table.
    case footage(URL)
    /// A photo of a real turntable brought to life (no 3D table).
    case photo(PhotoSceneSpec, URL)

    var isFootage: Bool { if case .footage = self { true } else { false } }
    var isPhoto: Bool { if case .photo = self { true } else { false } }
    /// Footage and photo scenes use a picture filling the view instead of a 3D room.
    var usesBackdrop: Bool { isFootage || isPhoto }
}

final class FiresideScene: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    let scene = SCNScene()
    let variant: RoomVariant
    private let trickles = SCNMaterial()
    let cameraNode = SCNNode()

    private let spinNode = SCNNode()
    /// The record + label: spins like the platter, but can be lifted off and swapped.
    private let discHolder = SCNNode()
    private let discSpin = SCNNode()
    private var sleeveNode: SCNNode?
    private let armNode = SCNNode()
    // Record change animation
    private var changing = false
    private var pendingArt: (() -> Void)?
    private var armHold = false // render thread: keep the arm parked at its rest while records change
    // React to music
    private var reactive = false
    private var ledMats: [SCNMaterial] = []
    private var ledNodes: [SCNNode] = []
    private var beat: CGFloat = 0, meter: CGFloat = 0
    // Time of day (0 = night, 1 = full daylight)
    private var lampLight: SCNLight?, moonLight: SCNLight?, ambientLight: SCNLight?
    private var dayLight: SCNLight?, bounceLight: SCNLight?
    private var outsideMat: SCNMaterial?
    private var daylight: CGFloat = -1
    private let fireLight = SCNNode()
    private let glowLight = SCNNode()
    private let spillLight = SCNNode()
    private let logEmbers = SCNMaterial()
    private let labelMaterial = SCNMaterial()
    private let sleeveFront = SCNMaterial()
    private var stack: [SCNMaterial] = []
    private var buttons: [(control: FiresideControl, node: SCNNode, cap: SCNMaterial)] = []
    private let knobNode = SCNNode()
    private let volumeRing = SCNMaterial()
    private var litTicks = -1
    /// Last known output volume (0…1), nil if the device has no volume control.
    private(set) var volume: Float?

    private let lock = NSLock()
    private var state = FiresideState()
    private var armAngle = FiresideScene.restAngle
    private var lastTime: TimeInterval?

    // Turntable geometry
    private static let recordCenter = SCNVector3(-0.06, 0, 0.0)
    private static let pivot = SCNVector3(0.155, 0, -0.105)
    private static let armLength: CGFloat = 0.235
    private static let restAngle: CGFloat = -.pi / 2 // pointing at the camera (+z)
    private static let deckTop: CGFloat = 0.075

    init(variant: RoomVariant = .fireside) {
        self.variant = variant
        super.init()
        buildRoom()
        switch variant {
        case .fireside: buildFireplace()
        case .rainy: buildRainyWindow()
        case .footage(let url): buildFootage(url)
        case .photo(let spec, let url): buildPhoto(spec, url)
        }
        if !variant.isPhoto {
            buildTable()
            buildTurntable()
            buildSleeves()
            buildLights()
        }
        buildCamera()
        setArtwork(nil, labelColor: NSColor(red: 0.6, green: 0.18, blue: 0.14, alpha: 1))
    }

    // MARK: Public (main thread)

    func update(_ s: FiresideState) {
        lock.lock(); state = s; lock.unlock()
    }

    /// `title` / `artist` are printed on the sleeve whenever a song is loaded.
    func setArtwork(_ image: NSImage?, labelColor: NSColor, title: String? = nil, artist: String? = nil) {
        // During a record change the new label/sleeve are put on at the right moment.
        if changing {
            pendingArt = { [weak self] in self?.setArtwork(image, labelColor: labelColor, title: title, artist: artist) }
            return
        }
        let label: Any = image ?? Tex.plainLabel(labelColor)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.4
        labelMaterial.diffuse.contents = label
        let sleeveImage = Tex.sleeve(art: image, title: title, artist: artist)
        sleeveFront.diffuse.contents = sleeveImage
        if variant.isPhoto {
            photoLabel.diffuse.contents = label
            photoSleeve.diffuse.contents = sleeveImage
        }
        SCNTransaction.commit()
    }

    func setRecent(_ images: [NSImage]) {
        for (i, m) in stack.enumerated() {
            m.diffuse.contents = i < images.count ? images[i] : Tex.solid(NSColor(calibratedRed: 0.18, green: 0.16, blue: 0.15, alpha: 1))
        }
    }

    private var cameraPlaced = false

    /// Place the camera for a distance (framing) and an angle, orbiting around the turntable.
    func setCamera(_ f: Framing, _ pose: CameraPose, animated: Bool = true) {
        let (pos, target): (SIMD3<Double>, SIMD3<Double>) = switch f {
        case .wide: ([0.5, 0.32, 0.72], [-0.35, -0.04, -0.75])
        case .medium: ([0.36, 0.27, 0.5], [-0.2, 0.0, -0.45])
        case .close: ([0.2, 0.42, 0.4], [-0.04, 0.05, -0.02])
        }
        let deck = SIMD3<Double>(-0.03, 0.05, 0)
        var p = pos - deck, t = target - deck
        // Spherical coordinates of the camera around the deck
        let r = (p * p).sum().squareRoot()
        var el = asin(p.y / r), az = atan2(p.x, p.z)
        func rotY(_ v: SIMD3<Double>, _ a: Double) -> SIMD3<Double> {
            [v.x * cos(a) + v.z * sin(a), v.y, -v.x * sin(a) + v.z * cos(a)]
        }
        let pose = pose.clamped()
        el = min(max(el + pose.pitch, 0.1), 1.3)
        az += pose.yaw
        t = rotY(t, pose.yaw)
        // The higher the camera, the more it looks down at the deck rather than across the room.
        t *= 1 - 0.7 * min(max(pose.pitch / 0.6, 0), 1)
        let rr = r * pose.zoom
        p = [rr * cos(el) * sin(az), rr * sin(el), rr * cos(el) * cos(az)]
        let camPos = deck + p, look = deck + t
        SCNTransaction.begin()
        // First placement is instant; later changes glide.
        SCNTransaction.animationDuration = cameraPlaced && animated ? 1.0 : 0
        cameraPlaced = true
        cameraNode.position = SCNVector3(camPos.x, camPos.y, camPos.z)
        cameraNode.look(at: SCNVector3(look.x, look.y, look.z))
        cameraNode.camera?.focusDistance = CGFloat(rr) // keep the turntable sharp
        SCNTransaction.commit()
    }

    /// Whether a click on the volume knob is on its right half (turn up) or left (turn down).
    func isRightOfVolumeKnob(_ w: SCNVector3) -> Bool {
        if case .photo(let spec, _) = variant, let k = spec.knob { return photoPoint(atWorld: w).x >= k.cx }
        return w.x >= Self.knobX
    }

    /// Blur and effects from the Quality menu.
    func applyEffects(_ o: RenderOptions) {
        guard let cam = cameraNode.camera else { return }
        if variant.isPhoto {
            // Show the photo exactly as it is: no depth of field, tone mapping or lens effects.
            cam.wantsHDR = false
            cam.wantsDepthOfField = false
            cam.bloomIntensity = 0; cam.vignettingIntensity = 0; cam.grainIntensity = 0
            cam.colorFringeStrength = 0; cam.colorFringeIntensity = 0
            cam.screenSpaceAmbientOcclusionIntensity = 0
            cam.contrast = 0; cam.saturation = 1
            return
        }
        cam.wantsDepthOfField = o.blur.fStop != nil
        if let f = o.blur.fStop { cam.fStop = f }
        cam.focalBlurSampleCount = o.performance == .high ? 20 : 12
        cam.bloomIntensity = o.glow ? 0.7 : 0
        cam.vignettingIntensity = o.vignette ? 0.7 : 0
        cam.grainIntensity = o.grain ? 0.06 : 0
        cam.screenSpaceAmbientOcclusionIntensity = o.performance == .battery ? 0 : 0.8
    }

    // MARK: Render loop

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        lock.lock(); let s = state; let isActive = active; let hold = armHold; let react = reactive; lock.unlock()
        guard isActive else { return }
        let now = Date()
        let dt = lastTime.map { min(0.1, max(0, time - $0)) } ?? 0
        lastTime = time

        // Record spin (clockwise seen from above)
        let spin = -CGFloat(s.spin.angle(at: now) * .pi / 180)
        spinNode.eulerAngles.y = spin
        discSpin.eulerAngles.y = spin

        // Tonearm glides to its target (parked at its rest while records are changed)
        let target = s.hasTrack && !hold ? Self.armAngle(progress: s.progress(at: now)) : Self.restAngle
        armAngle += (target - armAngle) * min(1, CGFloat(dt) * (hold ? 3.2 : 1.6))
        armNode.eulerAngles.y = armAngle

        // Music: bass punch drives the fire, loudness the level LEDs (fast attack, slower fall)
        if react {
            let l = MusicReactor.shared.levels()
            let b = CGFloat(l.bass), m = CGFloat(l.level)
            beat += (b - beat) * min(1, CGFloat(dt) * (b > beat ? 22 : 5))
            meter += (m - meter) * min(1, CGFloat(dt) * (m > meter ? 25 : 6))
            let lit = meter * CGFloat(ledMats.count)
            for (i, mat) in ledMats.enumerated() {
                let on = min(1, max(0, lit - CGFloat(i)))
                mat.emission.intensity = 0.06 + 1.6 * on
            }
        } else {
            beat = 0; meter = 0
        }

        let t = time
        if variant.usesBackdrop {
            updateFootage(renderer, time: t)
            if variant.isPhoto {
                // Spin the label art around its centre (clockwise, as seen from above).
                // (A positive texture rotation turns the image counter-clockwise on screen, hence the minus.)
                let a = -CGFloat(s.spin.angle(at: now) * .pi / 180)
                photoLabel.diffuse.contentsTransform = SCNMatrix4Mult(SCNMatrix4Mult(
                    SCNMatrix4MakeTranslation(-0.5, -0.5, 0), SCNMatrix4MakeRotation(a, 0, 0, 1)),
                    SCNMatrix4MakeTranslation(0.5, 0.5, 0))
                let fade = photoFade(at: now)
                if photoLabel.transparency != fade { photoLabel.transparency = fade; photoSleeve.transparency = fade }
            }
            return
        }
        if variant == .rainy {
            // Water trickles slowly running down the glass
            trickles.diffuse.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeScale(2, 1, 1),
                SCNMatrix4MakeTranslation(0, CGFloat(-t * 0.02).truncatingRemainder(dividingBy: 1), 0))
            return
        }
        // Fire flicker
        let f = (0.8 + 0.1 * sin(t * 7.3) + 0.07 * sin(t * 13.7 + 1.3) + 0.05 * sin(t * 23.1 + 0.4)) * (1 + 0.75 * Double(beat))
        fireLight.light?.intensity = 70 * f
        glowLight.light?.intensity = 6 * f
        spillLight.light?.intensity = 18 * f
        fireLight.position.x = -1.0 + CGFloat(sin(t * 3.1)) * 0.02
        logEmbers.emission.intensity = 0.2 + 0.25 * f
    }

    /// Y-rotation of the arm that puts the stylus `r` metres from the spindle.
    private static func armAngle(progress p: Double) -> CGFloat {
        let outer: CGFloat = 0.146, inner: CGFloat = 0.062
        let r = outer - (outer - inner) * CGFloat(p)
        let dx = recordCenter.x - pivot.x, dz = recordCenter.z - pivot.z
        let d = sqrt(dx * dx + dz * dz)
        let base = atan2(dz, dx)
        let a = acos(min(1, max(-1, (armLength * armLength + d * d - r * r) / (2 * armLength * d))))
        // Two solutions; take the one swinging in from the front (+z side).
        let dir1 = base + a, dir2 = base - a
        let pick = sin(dir1) > sin(dir2) ? dir1 : dir2
        return -pick // node rotation maps +x to (cos φ, -sin φ) in (x, z)
    }

    // MARK: Materials

    private func pbr(_ diffuse: Any, rough: Any = 0.6, metal: Any = 0.0, scale: CGFloat = 1, normalScale: Any? = nil) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = diffuse
        m.roughness.contents = rough
        m.metalness.contents = metal
        if scale != 1 {
            for p in [m.diffuse, m.roughness] {
                p.contentsTransform = SCNMatrix4MakeScale(scale, scale, 1)
                p.wrapS = .repeat; p.wrapT = .repeat
            }
        }
        return m
    }

    private func box(_ w: CGFloat, _ h: CGFloat, _ l: CGFloat, chamfer: CGFloat = 0, _ m: SCNMaterial, at p: SCNVector3, in parent: SCNNode? = nil) -> SCNNode {
        let g = SCNBox(width: w, height: h, length: l, chamferRadius: chamfer)
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.position = p
        (parent ?? scene.rootNode).addChildNode(n)
        return n
    }

    // MARK: Room

    private let floorY: CGFloat = -0.76
    private let wallZ: CGFloat = -2.3

    private func buildRoom() {
        scene.background.contents = NSColor.black
        if variant.usesBackdrop {
            // The footage is the room; only image-based light is needed here (tinted later).
            scene.lightingEnvironment.contents = Tex.environmentRainy()
            scene.lightingEnvironment.intensity = 0.25
            return
        }
        scene.lightingEnvironment.contents = variant == .rainy ? Tex.environmentRainy() : Tex.environment()
        scene.lightingEnvironment.intensity = variant == .rainy ? 0.28 : 0.18

        let floor = SCNFloor()
        floor.reflectivity = 0.04
        floor.reflectionFalloffEnd = 0.6
        let floorMat = pbr(Tex.wood(seed: 31, tone: (0.32, 0.2, 0.12), planks: 8), rough: 0.55, scale: 3)
        floor.materials = [floorMat]
        let floorNode = SCNNode(geometry: floor)
        floorNode.position.y = floorY
        scene.rootNode.addChildNode(floorNode)

        let wallMat = pbr(Tex.plaster(seed: 4, tone: (0.2, 0.16, 0.13)), rough: 0.9, scale: 2)
        wallMat.isDoubleSided = true // so walls block window light in shadows
        if variant == .fireside {
            let back = SCNPlane(width: 9, height: 4)
            back.materials = [wallMat]
            let backNode = SCNNode(geometry: back)
            backNode.position = SCNVector3(0, floorY + 2, wallZ)
            scene.rootNode.addChildNode(backNode)
        } else {
            // Back wall built around the window opening
            let o = Self.window
            let top = floorY + 4
            let pieces: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [ // minX, maxX, minY, maxY
                (-4.5, o.minX, floorY, top), (o.maxX, 4.5, floorY, top),
                (o.minX, o.maxX, o.maxY, top), (o.minX, o.maxX, floorY, o.minY)]
            for (x0, x1, y0, y1) in pieces {
                let p = SCNPlane(width: x1 - x0, height: y1 - y0)
                p.materials = [wallMat]
                let n = SCNNode(geometry: p)
                n.position = SCNVector3((x0 + x1) / 2, (y0 + y1) / 2, wallZ)
                scene.rootNode.addChildNode(n)
            }
        }

        let left = SCNPlane(width: 6, height: 4)
        left.materials = [wallMat]
        let leftNode = SCNNode(geometry: left)
        leftNode.position = SCNVector3(-2.6, floorY + 2, wallZ + 3)
        leftNode.eulerAngles.y = .pi / 2
        scene.rootNode.addChildNode(leftNode)

        // Skirting board
        let skirt = pbr(Tex.solid(NSColor(calibratedRed: 0.2, green: 0.13, blue: 0.08, alpha: 1)), rough: 0.5)
        _ = box(9, 0.12, 0.02, skirt, at: SCNVector3(0, floorY + 0.06, wallZ + 0.01))

        // A rug under the table
        let rug = SCNPlane(width: 2.6, height: 1.7)
        rug.materials = [pbr(Tex.plaster(seed: 77, tone: (0.32, 0.12, 0.08)), rough: 1, scale: 4)]
        let rugNode = SCNNode(geometry: rug)
        rugNode.eulerAngles.x = -.pi / 2
        rugNode.position = SCNVector3(-0.3, floorY + 0.004, -0.4)
        scene.rootNode.addChildNode(rugNode)
    }

    /// Window opening in the back wall (x, y in metres).
    private static let window = CGRect(x: -1.45, y: -0.33, width: 1.75, height: 1.5)

    private func buildRainyWindow() {
        let o = Self.window
        let depth: CGFloat = 0.22 // wall thickness
        let cx = o.midX

        // Reveal: the inner faces of the opening
        let plaster = pbr(Tex.plaster(seed: 6, tone: (0.5, 0.48, 0.45)), rough: 0.9)
        _ = box(o.width, 0.01, depth, plaster, at: SCNVector3(cx, o.maxY + 0.005, wallZ - depth / 2))
        _ = box(0.01, o.height, depth, plaster, at: SCNVector3(o.minX - 0.005, o.midY, wallZ - depth / 2))
        _ = box(0.01, o.height, depth, plaster, at: SCNVector3(o.maxX + 0.005, o.midY, wallZ - depth / 2))

        // Painted window frame with a centre mullion and a transom
        let paint = pbr(Tex.solid(NSColor(calibratedRed: 0.86, green: 0.84, blue: 0.8, alpha: 1)), rough: 0.5)
        let fz = wallZ - 0.12, fw: CGFloat = 0.055, fd: CGFloat = 0.07
        _ = box(o.width, fw, fd, paint, at: SCNVector3(cx, o.maxY - fw / 2, fz))
        _ = box(o.width, fw, fd, paint, at: SCNVector3(cx, o.minY + fw / 2, fz))
        _ = box(fw, o.height, fd, paint, at: SCNVector3(o.minX + fw / 2, o.midY, fz))
        _ = box(fw, o.height, fd, paint, at: SCNVector3(o.maxX - fw / 2, o.midY, fz))
        _ = box(0.04, o.height, fd, paint, at: SCNVector3(cx, o.midY, fz))
        let transomY = o.minY + o.height * 0.72
        _ = box(o.width, 0.04, fd, paint, at: SCNVector3(cx, transomY, fz))

        // Glass: faint tint, raindrops, and running trickles
        func glassLayer(_ m: SCNMaterial, z: CGFloat) {
            m.lightingModel = .constant
            m.blendMode = .alpha
            m.writesToDepthBuffer = false
            m.isDoubleSided = true
            let p = SCNPlane(width: o.width, height: o.height)
            p.materials = [m]
            let n = SCNNode(geometry: p)
            n.position = SCNVector3(cx, o.midY, z)
            n.castsShadow = false
            scene.rootNode.addChildNode(n)
        }
        let tint = SCNMaterial()
        tint.diffuse.contents = NSColor(calibratedRed: 0.6, green: 0.68, blue: 0.75, alpha: 0.12)
        glassLayer(tint, z: fz - 0.004)
        let drops = SCNMaterial()
        drops.diffuse.contents = Tex.rainDrops()
        drops.diffuse.contentsTransform = SCNMatrix4MakeScale(1.6, 1.4, 1)
        drops.diffuse.wrapS = .repeat; drops.diffuse.wrapT = .repeat
        glassLayer(drops, z: fz + 0.001)
        trickles.diffuse.contents = Tex.rainTrickles()
        trickles.diffuse.wrapS = .repeat; trickles.diffuse.wrapT = .repeat
        glassLayer(trickles, z: fz + 0.002)

        // The view outside
        let outside = SCNMaterial()
        outside.lightingModel = .constant
        outside.diffuse.contents = Tex.rainyOutside()
        outside.diffuse.intensity = 1.15
        outsideMat = outside
        let view = SCNPlane(width: 7, height: 4.2)
        view.materials = [outside]
        let viewNode = SCNNode(geometry: view)
        viewNode.position = SCNVector3(cx, o.midY + 0.6, wallZ - 2.6)
        viewNode.castsShadow = false
        scene.rootNode.addChildNode(viewNode)

        // Falling rain between the glass and the view
        let rain = SCNParticleSystem()
        rain.particleImage = Tex.softDot(size: 32)
        rain.birthRate = 2600
        rain.particleLifeSpan = 1.1
        rain.emitterShape = SCNBox(width: 3.6, height: 0.01, length: 1.6, chamferRadius: 0)
        rain.birthLocation = .volume
        rain.emittingDirection = SCNVector3(0.06, -1, 0)
        rain.spreadingAngle = 2
        rain.particleVelocity = 5.5
        rain.particleVelocityVariation = 1
        rain.particleSize = 0.007
        rain.stretchFactor = 0.03
        rain.particleColor = NSColor(calibratedRed: 0.93, green: 0.95, blue: 0.98, alpha: 0.55)
        rain.blendMode = .alpha
        rain.isLightingEnabled = false
        rain.warmupDuration = 1.5
        let rainNode = SCNNode()
        rainNode.position = SCNVector3(cx, o.maxY + 1.2, wallZ - 1.2)
        rainNode.addParticleSystem(rain)
        scene.rootNode.addChildNode(rainNode)

        // Window sill with a few things on it
        let sillWood = pbr(Tex.wood(seed: 52, tone: (0.42, 0.3, 0.2), planks: 1, seams: false), rough: 0.5)
        _ = box(o.width + 0.16, 0.035, 0.26, chamfer: 0.004, sillWood, at: SCNVector3(cx, o.minY - 0.0175, wallZ + 0.02))
        let sillTop = o.minY
        let covers: [NSColor] = [NSColor(calibratedRed: 0.55, green: 0.2, blue: 0.16, alpha: 1),
                                 NSColor(calibratedRed: 0.2, green: 0.3, blue: 0.4, alpha: 1),
                                 NSColor(calibratedRed: 0.75, green: 0.68, blue: 0.5, alpha: 1)]
        var y = sillTop
        for (i, col) in covers.enumerated() {
            let h: CGFloat = 0.028 + CGFloat(i) * 0.006
            let b = box(0.22 - CGFloat(i) * 0.02, h, 0.15, chamfer: 0.002, pbr(Tex.solid(col), rough: 0.7),
                        at: SCNVector3(o.minX + 0.3, y + h / 2, wallZ + 0.03))
            b.eulerAngles.y = CGFloat(i) * 0.12 - 0.1
            y += h
        }
        let ceramic = pbr(Tex.solid(NSColor(calibratedRed: 0.62, green: 0.6, blue: 0.56, alpha: 1)), rough: 0.35)
        let mug = SCNCylinder(radius: 0.038, height: 0.09)
        mug.materials = [ceramic]
        let mugNode = SCNNode(geometry: mug)
        mugNode.position = SCNVector3(o.minX + 0.3, y + 0.045, wallZ + 0.03)
        scene.rootNode.addChildNode(mugNode)
        let handle = SCNTorus(ringRadius: 0.024, pipeRadius: 0.006)
        handle.materials = [ceramic]
        let hn = SCNNode(geometry: handle)
        hn.eulerAngles.x = .pi / 2
        hn.position = SCNVector3(0.038, 0, 0)
        mugNode.addChildNode(hn)
        // Potted plant
        let terracotta = pbr(Tex.solid(NSColor(calibratedRed: 0.62, green: 0.33, blue: 0.22, alpha: 1)), rough: 0.85)
        let pot = SCNCone(topRadius: 0.065, bottomRadius: 0.05, height: 0.12)
        pot.materials = [terracotta]
        let potNode = SCNNode(geometry: pot)
        potNode.position = SCNVector3(o.minX + 0.62, sillTop + 0.06, wallZ + 0.03)
        scene.rootNode.addChildNode(potNode)
        let leaf = pbr(Tex.solid(NSColor(calibratedRed: 0.07, green: 0.13, blue: 0.07, alpha: 1)), rough: 0.7)
        var lrng = SeededRNG(seed: 3)
        for _ in 0..<9 {
            let h = CGFloat.random(in: 0.18...0.32, using: &lrng)
            let l = box(0.03, h, 0.005, chamfer: 0.002, leaf, at: SCNVector3(0, 0, 0), in: potNode)
            l.pivot = SCNMatrix4MakeTranslation(0, -h / 2, 0)
            l.position = SCNVector3(CGFloat.random(in: -0.03...0.03, using: &lrng), 0.05, CGFloat.random(in: -0.03...0.03, using: &lrng))
            l.eulerAngles = SCNVector3(CGFloat.random(in: -0.3...0.3, using: &lrng), CGFloat.random(in: 0...3.1, using: &lrng),
                                       CGFloat.random(in: -0.3...0.3, using: &lrng))
        }

        // Linen curtains either side
        let linen = pbr(Tex.curtain(), rough: 0.95)
        linen.isDoubleSided = true
        for side in [-1.0, 1.0] as [CGFloat] {
            let c = SCNPlane(width: 0.45, height: o.maxY - floorY + 0.25)
            c.materials = [linen]
            let n = SCNNode(geometry: c)
            let x = side < 0 ? o.minX - 0.12 : o.maxX + 0.12
            n.position = SCNVector3(x, (o.maxY + 0.25 + floorY) / 2, wallZ + 0.1)
            scene.rootNode.addChildNode(n)
        }

        // Grey daylight through the window; the walls shadow everything else.
        let day = SCNLight()
        day.type = .directional
        day.color = NSColor(calibratedRed: 0.66, green: 0.73, blue: 0.86, alpha: 1)
        day.intensity = 80
        dayLight = day
        day.castsShadow = true
        day.shadowRadius = 14
        day.shadowSampleCount = 16
        day.shadowMapSize = CGSize(width: 2048, height: 2048)
        day.shadowColor = NSColor(white: 0, alpha: 0.85)
        day.orthographicScale = 3
        day.zNear = 0.1; day.zFar = 10
        let dayNode = SCNNode()
        dayNode.light = day
        dayNode.position = SCNVector3(cx - 0.2, o.maxY + 0.9, wallZ - 1.5)
        dayNode.look(at: SCNVector3(0, -0.2, 0.2))
        scene.rootNode.addChildNode(dayNode)
        // Soft cool bounce near the window
        let bounce = SCNLight()
        bounce.type = .omni
        bounce.color = NSColor(calibratedRed: 0.62, green: 0.7, blue: 0.82, alpha: 1)
        bounce.intensity = 40
        bounceLight = bounce
        bounce.attenuationStartDistance = 0
        bounce.attenuationEndDistance = 5
        bounce.attenuationFalloffExponent = 2
        let bn = SCNNode()
        bn.light = bounce
        bn.position = SCNVector3(cx, o.midY, wallZ + 0.5)
        scene.rootNode.addChildNode(bn)
    }

    private func buildFireplace() {
        let cx: CGFloat = -1.0
        let face = wallZ + 0.02
        let stone = pbr(Tex.stone(seed: 12), rough: 0.85, scale: 1)
        stone.diffuse.contentsTransform = SCNMatrix4MakeScale(1.2, 1.2, 1)


        // Opening (dark firebox face)
        let openW: CGFloat = 0.86, openH: CGFloat = 0.7, openBottom = floorY + 0.38
        let fb = SCNPlane(width: openW, height: openH)
        let fbMat = pbr(Tex.firebox(), rough: 1)
        fb.materials = [fbMat]
        let fbNode = SCNNode(geometry: fb)
        fbNode.position = SCNVector3(cx, openBottom + openH / 2, face + 0.002)
        scene.rootNode.addChildNode(fbNode)
        let side = pbr(Tex.firebox(), rough: 1)
        for sx in [-1.0, 1.0] as [CGFloat] {
            let p = SCNPlane(width: 0.32, height: openH)
            p.materials = [side]
            let n = SCNNode(geometry: p)
            n.eulerAngles.y = sx > 0 ? -.pi / 2 : .pi / 2
            n.position = SCNVector3(cx + sx * openW / 2, openBottom + openH / 2, face + 0.16)
            scene.rootNode.addChildNode(n)
        }
        fbNode.position.z = face - 0.0
        // Firebox floor
        _ = box(openW, 0.02, 0.3, pbr(Tex.solid(NSColor(white: 0.05, alpha: 1)), rough: 1), at: SCNVector3(cx, openBottom, face + 0.12))

        // Stone surround
        let pw: CGFloat = 0.24, depth: CGFloat = 0.32
        _ = box(pw, openH + 0.16, depth, chamfer: 0.01, stone, at: SCNVector3(cx - openW / 2 - pw / 2, openBottom + (openH + 0.16) / 2 - 0.16, face + depth / 2))
        _ = box(pw, openH + 0.16, depth, chamfer: 0.01, stone, at: SCNVector3(cx + openW / 2 + pw / 2, openBottom + (openH + 0.16) / 2 - 0.16, face + depth / 2))
        _ = box(openW + pw * 2, 0.22, depth, chamfer: 0.01, stone, at: SCNVector3(cx, openBottom + openH + 0.11, face + depth / 2))

        // Oak mantel shelf
        let oak = pbr(Tex.wood(seed: 51, tone: (0.36, 0.22, 0.12), planks: 1, seams: false), rough: 0.45)
        _ = box(1.55, 0.07, 0.42, chamfer: 0.008, oak, at: SCNVector3(cx, openBottom + openH + 0.255, face + 0.2))

        // Hearth slab
        // Raised stone hearth that lifts the fire into view above the table
        let plinthH = openBottom - floorY
        _ = box(1.5, plinthH, 0.55, chamfer: 0.005, pbr(Tex.stone(seed: 99), rough: 0.7, scale: 1), at: SCNVector3(cx, floorY + plinthH / 2, face + 0.27))

        // Logs
        let bark = pbr(Tex.wood(seed: 61, tone: (0.05, 0.03, 0.02), planks: 1, seams: false, grain: 0.6), rough: 0.95)
        logEmbers.lightingModel = .physicallyBased
        logEmbers.diffuse.contents = bark.diffuse.contents
        logEmbers.roughness.contents = 0.95
        logEmbers.emission.contents = Tex.embers()
        let logs: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(-0.12, 0.045, 0.15, 0.25), (0.12, 0.045, 0.13, -0.3), (0.0, 0.11, 0.17, 0.05)]
        for (dx, dy, dz, yaw) in logs {
            let c = SCNCylinder(radius: 0.048, height: 0.5)
            c.materials = [logEmbers, bark, bark]
            let n = SCNNode(geometry: c)
            n.eulerAngles = SCNVector3(0, yaw, CGFloat.pi / 2)
            n.position = SCNVector3(cx + dx, openBottom + dy, face + dz)
            scene.rootNode.addChildNode(n)
        }

        // Fire
        let fire = SCNParticleSystem()
        fire.particleImage = Tex.softDot()
        fire.birthRate = 600
        fire.particleLifeSpan = 0.6
        fire.particleLifeSpanVariation = 0.25
        fire.emitterShape = SCNBox(width: 0.36, height: 0.02, length: 0.1, chamferRadius: 0)
        fire.birthLocation = .volume
        fire.emittingDirection = SCNVector3(0, 1, 0)
        fire.spreadingAngle = 10
        fire.particleVelocity = 0.3
        fire.particleVelocityVariation = 0.12
        fire.acceleration = SCNVector3(0, 0.55, 0)
        fire.particleSize = 0.04
        fire.particleSizeVariation = 0.015
        fire.blendMode = .additive
        fire.isLightingEnabled = false
        fire.sortingMode = .none
        fire.particleColor = NSColor(calibratedRed: 1, green: 0.55, blue: 0.15, alpha: 1)
        let colorAnim = CAKeyframeAnimation()
        colorAnim.values = [NSColor(calibratedRed: 1, green: 0.8, blue: 0.4, alpha: 0.8),
                            NSColor(calibratedRed: 1, green: 0.45, blue: 0.08, alpha: 0.6),
                            NSColor(calibratedRed: 0.8, green: 0.16, blue: 0.02, alpha: 0.25),
                            NSColor(calibratedRed: 0.3, green: 0.05, blue: 0.0, alpha: 0)]
        colorAnim.keyTimes = [0, 0.3, 0.7, 1]
        fire.propertyControllers = [
            .color: SCNParticlePropertyController(animation: colorAnim),
            .size: SCNParticlePropertyController(animation: {
                let a = CAKeyframeAnimation(); a.values = [1.0, 1.2, 0.35]; a.keyTimes = [0, 0.25, 1]; return a
            }()),
        ]
        let fireNode = SCNNode()
        fireNode.position = SCNVector3(cx, openBottom + 0.12, face + 0.15)
        fireNode.addParticleSystem(fire)
        scene.rootNode.addChildNode(fireNode)

        // Sparks
        let sparks = SCNParticleSystem()
        sparks.particleImage = Tex.softDot(size: 32)
        sparks.birthRate = 6
        sparks.particleLifeSpan = 1.6
        sparks.emitterShape = SCNBox(width: 0.3, height: 0.01, length: 0.1, chamferRadius: 0)
        sparks.birthLocation = .volume
        sparks.emittingDirection = SCNVector3(0, 1, 0)
        sparks.spreadingAngle = 20
        sparks.particleVelocity = 0.35
        sparks.particleSize = 0.006
        sparks.blendMode = .additive
        sparks.particleColor = NSColor(calibratedRed: 1, green: 0.7, blue: 0.3, alpha: 1)
        sparks.isLightingEnabled = false
        let sparkNode = SCNNode()
        sparkNode.position = SCNVector3(cx, openBottom + 0.18, face + 0.15)
        sparkNode.addParticleSystem(sparks)
        scene.rootNode.addChildNode(sparkNode)

        // Fire light
        let l = SCNLight()
        l.type = .omni
        l.color = NSColor(calibratedRed: 1, green: 0.45, blue: 0.15, alpha: 1)
        l.intensity = 200
        l.attenuationStartDistance = 0
        l.attenuationEndDistance = 6
        l.attenuationFalloffExponent = 2
        fireLight.light = l
        fireLight.position = SCNVector3(cx, openBottom + 0.22, face + 0.06)
        scene.rootNode.addChildNode(fireLight)

        // Softer firelight spilling out of the opening into the room
        let sp = SCNLight()
        sp.type = .omni
        sp.color = NSColor(calibratedRed: 1, green: 0.5, blue: 0.2, alpha: 1)
        sp.attenuationStartDistance = 0
        sp.attenuationEndDistance = 7
        sp.attenuationFalloffExponent = 2
        spillLight.light = sp
        spillLight.position = SCNVector3(cx, openBottom + 0.35, face + 0.75)
        scene.rootNode.addChildNode(spillLight)

        // Glow inside the firebox
        let g = SCNLight()
        g.type = .omni
        g.color = NSColor(calibratedRed: 1, green: 0.45, blue: 0.15, alpha: 1)
        g.intensity = 6
        g.attenuationStartDistance = 0.2
        g.attenuationEndDistance = 0.6
        glowLight.light = g
        glowLight.position = SCNVector3(cx, openBottom + 0.2, face + 0.1)
        scene.rootNode.addChildNode(glowLight)

        // Things on the mantel: a couple of candles and a small frame
        let wax = pbr(Tex.solid(NSColor(calibratedRed: 0.92, green: 0.88, blue: 0.8, alpha: 1)), rough: 0.6)
        let mantelTop = openBottom + openH + 0.29
        for (i, h) in [0.18, 0.12].enumerated() {
            let c = SCNCylinder(radius: 0.028, height: h)
            c.materials = [wax]
            let n = SCNNode(geometry: c)
            n.position = SCNVector3(cx + 0.45 + CGFloat(i) * 0.08, mantelTop + h / 2, face + 0.2)
            scene.rootNode.addChildNode(n)
        }
        let frame = pbr(Tex.solid(NSColor(white: 0.1, alpha: 1)), rough: 0.4)
        let fn = box(0.22, 0.28, 0.02, frame, at: SCNVector3(cx - 0.45, mantelTop + 0.14, face + 0.08))
        fn.eulerAngles.x = -0.12
    }

    private func buildTable() {
        let walnut = pbr(Tex.wood(seed: 7, tone: (0.26, 0.15, 0.08), planks: 3, grain: 0.5), rough: 0.42)
        _ = box(1.9, 0.045, 0.62, chamfer: 0.006, walnut, at: SCNVector3(0.15, -0.0225, -0.08))
        // Cabinet body below the top
        let body = pbr(Tex.wood(seed: 8, tone: (0.2, 0.12, 0.07), planks: 2, grain: 0.5), rough: 0.5)
        _ = box(1.8, 0.62, 0.56, chamfer: 0.004, body, at: SCNVector3(0.15, -0.045 - 0.31, -0.08))
        // Drawer lines
        let line = pbr(Tex.solid(NSColor(white: 0.02, alpha: 1)), rough: 1)
        _ = box(0.004, 0.6, 0.002, line, at: SCNVector3(0.15, -0.35, 0.2))
        _ = box(0.004, 0.6, 0.002, line, at: SCNVector3(-0.45, -0.35, 0.2))
        _ = box(0.004, 0.6, 0.002, line, at: SCNVector3(0.75, -0.35, 0.2))
    }

    // MARK: Turntable

    private func buildTurntable() {
        let deck = SCNNode()
        scene.rootNode.addChildNode(deck)

        let wood = pbr(Tex.wood(seed: 17, tone: (0.34, 0.2, 0.11), planks: 1, seams: false, grain: 0.45), rough: 0.35)
        let alu = pbr(Tex.solid(NSColor(white: 0.82, alpha: 1)), rough: 0.28, metal: 1.0)
        let blackMetal = pbr(Tex.solid(NSColor(white: 0.04, alpha: 1)), rough: 0.35, metal: 0.6)
        let rubber = pbr(Tex.solid(NSColor(white: 0.03, alpha: 1)), rough: 0.9)

        // Plinth with feet
        _ = box(0.45, 0.06, 0.36, chamfer: 0.006, wood, at: SCNVector3(0, 0.045, 0), in: deck)
        for (x, z) in [(-0.19, -0.15), (0.19, -0.15), (-0.19, 0.15), (0.19, 0.15)] as [(CGFloat, CGFloat)] {
            let f = SCNCylinder(radius: 0.02, height: 0.015)
            f.materials = [alu]
            let n = SCNNode(geometry: f)
            n.position = SCNVector3(x, 0.0075, z)
            deck.addChildNode(n)
        }
        // Top plate
        _ = box(0.445, 0.002, 0.355, blackMetal, at: SCNVector3(0, Self.deckTop + 0.001, 0), in: deck)

        // Spinning platter + record
        spinNode.position = SCNVector3(Self.recordCenter.x, Self.deckTop, Self.recordCenter.z)
        deck.addChildNode(spinNode)

        let platter = SCNCylinder(radius: 0.152, height: 0.014)
        platter.materials = [alu, alu, alu]
        let platterNode = SCNNode(geometry: platter)
        platterNode.position.y = 0.009
        spinNode.addChildNode(platterNode)

        // Mat
        let mat = SCNCylinder(radius: 0.149, height: 0.002)
        mat.materials = [rubber]
        let matNode = SCNNode(geometry: mat)
        matNode.position.y = 0.017
        spinNode.addChildNode(matNode)

        // Vinyl
        let vinylTop = SCNMaterial()
        vinylTop.lightingModel = .physicallyBased
        vinylTop.diffuse.contents = NSColor(white: 0.015, alpha: 1)
        vinylTop.roughness.contents = Tex.grooves()
        vinylTop.metalness.contents = 0.0
        let vinylSide = pbr(Tex.solid(NSColor(white: 0.02, alpha: 1)), rough: 0.3)
        let record = SCNCylinder(radius: 0.1515, height: 0.0022)
        record.materials = [vinylSide, vinylTop, vinylSide]
        let recordNode = SCNNode(geometry: record)
        recordNode.position.y = 0.0192
        discHolder.position = spinNode.position
        deck.addChildNode(discHolder)
        discHolder.addChildNode(discSpin)
        discSpin.addChildNode(recordNode)

        // Label
        labelMaterial.lightingModel = .physicallyBased
        labelMaterial.roughness.contents = 0.7
        let label = SCNCylinder(radius: 0.05, height: 0.0006)
        label.materials = [vinylSide, labelMaterial, vinylSide]
        let labelNode = SCNNode(geometry: label)
        labelNode.position.y = 0.0206
        discSpin.addChildNode(labelNode)

        // Spindle
        let sp = SCNCylinder(radius: 0.0035, height: 0.018)
        sp.materials = [alu]
        let spNode = SCNNode(geometry: sp)
        spNode.position.y = 0.024
        spinNode.addChildNode(spNode)

        // Tonearm base
        let base = SCNCylinder(radius: 0.03, height: 0.02)
        base.materials = [blackMetal]
        let baseNode = SCNNode(geometry: base)
        baseNode.position = SCNVector3(Self.pivot.x, Self.deckTop + 0.01, Self.pivot.z)
        deck.addChildNode(baseNode)

        armNode.position = SCNVector3(Self.pivot.x, Self.deckTop + 0.042, Self.pivot.z)
        deck.addChildNode(armNode)
        let L = Self.armLength
        // Bearing post
        let post = SCNCylinder(radius: 0.009, height: 0.03)
        post.materials = [alu]
        let postNode = SCNNode(geometry: post)
        postNode.position.y = -0.012
        armNode.addChildNode(postNode)
        // Arm tube along +x
        let tube = SCNCylinder(radius: 0.0035, height: L)
        tube.materials = [alu]
        let tubeNode = SCNNode(geometry: tube)
        tubeNode.eulerAngles.z = .pi / 2
        tubeNode.position = SCNVector3(L / 2 - 0.01, 0, 0)
        armNode.addChildNode(tubeNode)
        // Counterweight
        let cw = SCNCylinder(radius: 0.014, height: 0.03)
        cw.materials = [alu]
        let cwNode = SCNNode(geometry: cw)
        cwNode.eulerAngles.z = .pi / 2
        cwNode.position = SCNVector3(-0.045, 0, 0)
        armNode.addChildNode(cwNode)
        // Headshell + cartridge, offset angle, dropping to the record
        let head = SCNNode()
        head.position = SCNVector3(L - 0.01, -0.008, 0)
        head.eulerAngles.y = 0.38
        armNode.addChildNode(head)
        _ = box(0.034, 0.004, 0.018, chamfer: 0.001, blackMetal, at: SCNVector3(0.012, 0, 0), in: head)
        let cart = pbr(Tex.solid(NSColor(calibratedRed: 0.55, green: 0.1, blue: 0.08, alpha: 1)), rough: 0.4)
        _ = box(0.018, 0.012, 0.014, chamfer: 0.001, cart, at: SCNVector3(0.012, -0.008, 0), in: head)
        _ = box(0.014, 0.002, 0.004, alu, at: SCNVector3(0.034, 0.001, 0), in: head) // finger lift

        // Arm rest
        let rest = SCNCylinder(radius: 0.005, height: 0.03)
        rest.materials = [blackMetal]
        let restNode = SCNNode(geometry: rest)
        restNode.position = SCNVector3(Self.pivot.x, Self.deckTop + 0.015, Self.pivot.z + L - 0.04)
        deck.addChildNode(restNode)

        // Volume knob with a ring of tick lights around it
        let ring = SCNPlane(width: Self.ringRadius * 2, height: Self.ringRadius * 2)
        volumeRing.lightingModel = .physicallyBased
        volumeRing.roughness.contents = 0.6
        volumeRing.transparencyMode = .aOne
        volumeRing.writesToDepthBuffer = false
        ring.materials = [volumeRing]
        let ringNode = SCNNode(geometry: ring)
        ringNode.eulerAngles.x = -.pi / 2
        ringNode.position = SCNVector3(Self.knobX, Self.deckTop + 0.0025, Self.knobZ)
        deck.addChildNode(ringNode)

        let knob = SCNCylinder(radius: 0.015, height: 0.016)
        let knurl = pbr(Tex.solid(NSColor(white: 0.6, alpha: 1)), rough: 0.45, metal: 1.0)
        let knobTop = pbr(Tex.solid(NSColor(white: 0.1, alpha: 1)), rough: 0.35, metal: 0.5)
        knob.materials = [knurl, knobTop, knurl]
        knobNode.geometry = knob
        knobNode.position = SCNVector3(Self.knobX, Self.deckTop + 0.008, Self.knobZ)
        deck.addChildNode(knobNode)
        // Pointer line on top, at 12 o'clock when the knob isn't turned
        let pointer = pbr(Tex.solid(.white), rough: 0.4)
        pointer.emission.contents = NSColor(calibratedRed: 1, green: 0.8, blue: 0.6, alpha: 1)
        pointer.emission.intensity = 0.5
        _ = box(0.0022, 0.0008, 0.009, pointer, at: SCNVector3(0, 0.0084, -0.0068), in: knobNode)
        setVolume(SystemVolume.get())

        // Transport buttons along the front-right edge: previous, play/pause, next
        for (i, ctl) in [FiresideControl.previous, .playPause, .next].enumerated() {
            let cap = SCNMaterial()
            cap.lightingModel = .physicallyBased
            cap.diffuse.contents = Tex.buttonCap(i)
            cap.metalness.contents = 0.5
            cap.roughness.contents = 0.45
            cap.emission.contents = Tex.buttonCap(i, glow: true)
            cap.emission.intensity = Self.idleGlow
            let b = SCNCylinder(radius: Self.buttonRadius, height: 0.008)
            b.materials = [alu, cap, alu]
            let n = SCNNode(geometry: b)
            n.position = SCNVector3(Self.buttonXs[i], Self.deckTop + 0.004, Self.buttonZ)
            // Turn the cap so its symbol reads left-to-right from the front.
            n.eulerAngles.y = -.pi / 2
            deck.addChildNode(n)
            // Dark collar the button sinks into
            let collar = SCNCylinder(radius: Self.buttonRadius + 0.003, height: 0.003)
            collar.materials = [blackMetal]
            let cn = SCNNode(geometry: collar)
            cn.position = SCNVector3(Self.buttonXs[i], Self.deckTop + 0.0015, Self.buttonZ)
            deck.addChildNode(cn)
            buttons.append((ctl, n, cap))
        }
        buildLevelMeter(in: deck)
    }

    /// Level meter: a row of small LEDs on the front of the plinth (shown with React to Music).
    private func buildLevelMeter(in deck: SCNNode) {
        let count = 12
        for i in 0..<count {
            let f = CGFloat(i) / CGFloat(count - 1)
            let color = f < 0.6 ? NSColor(calibratedRed: 0.35, green: 1, blue: 0.45, alpha: 1)
                : f < 0.85 ? NSColor(calibratedRed: 1, green: 0.72, blue: 0.2, alpha: 1)
                : NSColor(calibratedRed: 1, green: 0.25, blue: 0.18, alpha: 1)
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = NSColor(white: 0.05, alpha: 1)
            m.roughness.contents = 0.25
            m.emission.contents = color
            m.emission.intensity = 0.06
            let led = SCNBox(width: 0.0075, height: 0.0045, length: 0.0012, chamferRadius: 0.0006)
            led.materials = [m]
            let n = SCNNode(geometry: led)
            n.position = SCNVector3(-0.205 + CGFloat(i) * 0.0105, 0.047, 0.1806)
            n.isHidden = true
            deck.addChildNode(n)
            ledMats.append(m)
            ledNodes.append(n)
        }
    }

    /// Turn the music-following effects on or off (the level LEDs show only while on).
    func setReactive(_ on: Bool) {
        lock.lock(); reactive = on; lock.unlock()
        for n in ledNodes { n.isHidden = !on }
    }

    // MARK: Record change

    private static let sleevePosition = SCNVector3(0.36, 0.155, -0.3)

    /// The song changed: lift the arm, put the record away, bring the new sleeve and record, play.
    func changeRecord() {
        lock.lock(); let isActive = active; lock.unlock()
        guard isActive, !changing else { return }
        if variant.isPhoto { changePhotoRecord(); return }
        changing = true
        let lift: CGFloat = 0.012
        let home = discHolder.position
        let sleeveHome = Self.sleevePosition
        let away = SCNVector3(sleeveHome.x - 0.01, sleeveHome.y + 0.01, sleeveHome.z - 0.006)
        // Upright, lined up with the sleeve, to slide into it
        let upright = SCNVector3(.pi / 2 - 0.14, -0.35, 0)
        func ease(_ a: SCNAction) -> SCNAction { a.timingMode = .easeInEaseOut; return a }

        // 1. Arm lifts and swings back to its rest
        lock.lock(); armHold = true; lock.unlock()
        armNode.runAction(ease(.moveBy(x: 0, y: lift, z: 0, duration: 0.25)))
        // 2. Record rises off the platter, turns upright above the old sleeve and slides down into it;
        //    then the old sleeve slips away
        let above = SCNVector3(away.x, away.y + 0.3, away.z)
        discHolder.runAction(.sequence([
            .wait(duration: 0.75),
            ease(.moveBy(x: 0, y: 0.05, z: 0, duration: 0.3)),
            .group([ease(.move(to: above, duration: 0.5)),
                    ease(.rotateTo(x: upright.x, y: upright.y, z: upright.z, duration: 0.45, usesShortestUnitArc: true))]),
            .group([ease(.move(to: away, duration: 0.4)), .sequence([.wait(duration: 0.15), .fadeOut(duration: 0.25)])]),
        ]))
        sleeveNode?.runAction(.sequence([
            .wait(duration: 1.95),
            .group([ease(.moveBy(x: 0.12, y: -0.04, z: 0.05, duration: 0.35)), .fadeOut(duration: 0.35)]),
        ]))
        // 3. New cover and label go on; the new sleeve slides in, its record comes out of the top
        //    and settles onto the platter
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.3) { [weak self] in
            guard let self else { return }
            self.changing = false
            if let apply = self.pendingArt { self.pendingArt = nil; apply() }
            self.changing = true
            if let sleeve = self.sleeveNode {
                sleeve.removeAllActions()
                sleeve.position = SCNVector3(sleeveHome.x + 0.12, sleeveHome.y - 0.04, sleeveHome.z + 0.05)
                sleeve.runAction(.group([ease(.move(to: sleeveHome, duration: 0.4)), .fadeIn(duration: 0.3)]))
            }
            self.discHolder.removeAllActions()
            self.discHolder.position = away
            self.discHolder.eulerAngles = upright
            self.discHolder.runAction(.sequence([
                .wait(duration: 0.35),
                .group([ease(.move(to: above, duration: 0.4)), .sequence([.wait(duration: 0.05), .fadeIn(duration: 0.2)])]),
                .group([ease(.move(to: SCNVector3(home.x, home.y + 0.05, home.z), duration: 0.6)),
                        ease(.rotateTo(x: 0, y: 0, z: 0, duration: 0.5, usesShortestUnitArc: true))]),
                ease(.move(to: home, duration: 0.3)),
            ]))
        }
        // 4. Arm swings back over the record and lowers onto it
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.armHold = false; self.lock.unlock()
            self.armNode.runAction(.sequence([.wait(duration: 0.8), ease(.moveBy(x: 0, y: -lift, z: 0, duration: 0.3))]))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.8) { [weak self] in
            guard let self else { return }
            self.changing = false
            if let apply = self.pendingArt { self.pendingArt = nil; apply() } // art that arrived late
            // Make sure everything is back in place even if an animation was cut short (e.g. paused)
            self.discHolder.removeAllActions(); self.discHolder.position = home; self.discHolder.opacity = 1
            self.discHolder.eulerAngles = SCNVector3(0, 0, 0)
            self.sleeveNode?.removeAllActions(); self.sleeveNode?.position = sleeveHome; self.sleeveNode?.opacity = 1
            self.armNode.removeAllActions(); self.armNode.position.y = Self.deckTop + 0.042
        }
    }

    /// Photo scenes: the label and sleeve fade over to the new album.
    private func changePhotoRecord() {
        changing = true
        lock.lock(); photoFadeStart = Date(); lock.unlock()
        // Swap the art while it's faded out (the fade itself runs in the render loop)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.photoFadeOut) { [weak self] in
            guard let self else { return }
            self.changing = false
            if let apply = self.pendingArt { self.pendingArt = nil; apply() }
        }
    }

    private var photoFadeStart: Date?
    private static let photoFadeOut = 0.45, photoFadeIn = 0.6

    /// Opacity of the photo's label and sleeve during a change (render thread).
    private func photoFade(at now: Date) -> CGFloat {
        lock.lock(); let start = photoFadeStart; lock.unlock()
        guard let start else { return 1 }
        let t = now.timeIntervalSince(start)
        if t < Self.photoFadeOut { return CGFloat(1 - t / Self.photoFadeOut) }
        if t < Self.photoFadeOut + 0.05 { return 0 }
        let u = (t - Self.photoFadeOut - 0.05) / Self.photoFadeIn
        if u >= 1 { lock.lock(); photoFadeStart = nil; lock.unlock(); return 1 }
        return CGFloat(u)
    }

    // MARK: Time of day

    /// 0 at night … 1 in full daylight, from the local clock.
    static func daylight(at date: Date = Date()) -> CGFloat {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        let h = Double(c.hour ?? 12) + Double(c.minute ?? 0) / 60
        func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
        return CGFloat(smooth(6.5, 9, h) * (1 - smooth(17.5, 20.5, h)))
    }

    /// Light the room for the time of day. `nil` keeps each room's original look.
    func setDaylight(_ d: CGFloat?) {
        let d = d ?? (variant == .rainy ? 1 : 0)
        guard abs(d - daylight) > 0.01, !variant.usesBackdrop else { return }
        let first = daylight < 0
        daylight = d
        SCNTransaction.begin()
        SCNTransaction.animationDuration = first ? 0 : 3
        if variant == .rainy {
            // Grey daylight by day; a dark window and a warmer lamp at night
            outsideMat?.diffuse.intensity = 1.15 * (0.14 + 0.86 * d)
            dayLight?.intensity = 80 * (0.1 + 0.9 * d)
            bounceLight?.intensity = 40 * (0.12 + 0.88 * d)
            scene.lightingEnvironment.intensity = 0.28 * (0.4 + 0.6 * d)
            lampLight?.intensity = 80 * (1.8 - 0.8 * d)
        } else if variant == .fireside {
            // Night is the original firelit look; by day soft daylight fills the room
            moonLight?.intensity = 18 + 2500 * d
            moonLight?.color = NSColor(calibratedRed: 0.55 + 0.45 * d, green: 0.65 + 0.3 * d, blue: 0.9 - 0.04 * d, alpha: 1)
            ambientLight?.intensity = 12 + 160 * d
            ambientLight?.color = NSColor(calibratedRed: 0.3 + 0.25 * d, green: 0.22 + 0.27 * d, blue: 0.17 + 0.3 * d, alpha: 1)
            scene.lightingEnvironment.intensity = 0.18 + 0.9 * d
            lampLight?.intensity = 160 - 70 * d
        }
        SCNTransaction.commit()
    }

    // MARK: Interaction

    static let knobX: CGFloat = 0.19
    static let knobZ: CGFloat = 0.14
    private static let ringRadius: CGFloat = 0.026

    /// Turn the knob and light the ring to match a volume (nil = device has no volume control).
    func setVolume(_ v: Float?) {
        volume = v
        let level = CGFloat(v ?? 0)
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.15
        knobNode.eulerAngles.y = -(-135 + 270 * level) * .pi / 180
        SCNTransaction.commit()
        let lit = v == nil ? 0 : Int((level * CGFloat(Tex.volumeTicks - 1)).rounded()) + (level > 0.001 ? 1 : 0)
        if variant.isPhoto {
            // The pointer turns clockwise as seen from above (negative texture rotation, as with the label).
            let a = -(-135 + 270 * level) * .pi / 180
            photoPointer.diffuse.contentsTransform = SCNMatrix4Mult(SCNMatrix4Mult(
                SCNMatrix4MakeTranslation(-0.5, -0.5, 0), SCNMatrix4MakeRotation(a, 0, 0, 1)),
                SCNMatrix4MakeTranslation(0.5, 0.5, 0))
            photoPointer.transparency = v == nil ? 0 : 1
        }
        if lit != litTicks {
            litTicks = lit
            photoRing.diffuse.contents = Tex.volumeRing(lit: lit, glow: false)
            photoRingGlow.diffuse.contents = Tex.volumeRing(lit: lit, glow: true)
            volumeRing.diffuse.contents = Tex.volumeRing(lit: lit, glow: false)
            volumeRing.emission.contents = Tex.volumeRing(lit: lit, glow: true)
            volumeRing.emission.intensity = 0.9
        }
    }

    private static let buttonXs: [CGFloat] = [0.03, 0.074, 0.118]
    private static let buttonZ: CGFloat = 0.148
    private static let buttonRadius: CGFloat = 0.018
    private static let idleGlow: CGFloat = 0.35

    /// Which control (if any) sits at a world-space point found by a hit test.
    /// The tolerance is a bit larger than the buttons so they're easy to hit from afar.
    func control(atWorld w: SCNVector3) -> FiresideControl? {
        if case .photo(let spec, _) = variant {
            let p = photoPoint(atWorld: w)
            if let k = spec.knob, k.contains(p, margin: 1.5) { return .volume }
            if let r = spec.volumeRing, r.contains(p) { return .volume }
            let ctls: [FiresideControl] = [.previous, .playPause, .next]
            for (i, b) in (spec.buttons ?? []).prefix(3).enumerated() where b.contains(p, margin: 1.3) { return ctls[i] }
            if spec.record.contains(p) { return .playPause }
            if let q = spec.sleeve, Homography.contains(q, p) { return .next }
            return nil
        }
        guard w.y > Self.deckTop - 0.01 && w.y < Self.deckTop + 0.05 else { return nil }
        for (i, b) in buttons.enumerated() where hypot(w.x - Self.buttonXs[i], w.z - Self.buttonZ) < Self.buttonRadius + 0.012 {
            return b.control
        }
        if hypot(w.x - Self.knobX, w.z - Self.knobZ) < Self.ringRadius + 0.004 { return .volume }
        // Clicking the record itself toggles play/pause.
        if hypot(w.x - Self.recordCenter.x, w.z - Self.recordCenter.z) < 0.153 && w.y > Self.deckTop + 0.005 { return .playPause }
        return nil
    }

    private var lastPress = Date.distantPast

    /// Animate a button for a change that happened elsewhere (media keys, the music app…),
    /// unless a button was just clicked here and already animated.
    func pressForExternalChange(_ c: FiresideControl) {
        guard Date().timeIntervalSince(lastPress) > 3 else { return }
        press(c)
    }

    /// Push the button down and flash its symbol.
    func press(_ c: FiresideControl) {
        if variant.isPhoto { pressPhotoButton(c); return }
        guard let b = buttons.first(where: { $0.control == c }) else { return }
        lastPress = Date()
        b.node.removeAllActions()
        b.node.position.y = Self.deckTop + 0.004
        b.node.runAction(.sequence([.moveBy(x: 0, y: -0.003, z: 0, duration: 0.05),
                                    .wait(duration: 0.08),
                                    .moveBy(x: 0, y: 0.003, z: 0, duration: 0.18)]))
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.05
        b.cap.emission.intensity = 1.6
        SCNTransaction.completionBlock = {
            SCNTransaction.begin(); SCNTransaction.animationDuration = 0.7
            b.cap.emission.intensity = Self.idleGlow
            SCNTransaction.commit()
        }
        SCNTransaction.commit()
    }

    // MARK: Sleeves

    private func buildSleeves() {
        let edge = pbr(Tex.solid(NSColor(white: 0.85, alpha: 1)), rough: 0.8)
        sleeveFront.lightingModel = .physicallyBased
        sleeveFront.roughness.contents = 0.75
        sleeveFront.diffuse.intensity = 0.75
        // Now-playing sleeve leaning against the wall behind the deck
        let s = SCNBox(width: 0.31, height: 0.31, length: 0.004, chamferRadius: 0.001)
        s.materials = [sleeveFront, edge, edge, edge, edge, edge]
        let n = SCNNode(geometry: s)
        n.position = Self.sleevePosition
        n.eulerAngles = SCNVector3(-0.14, -0.35, 0)
        scene.rootNode.addChildNode(n)
        sleeveNode = n

        // Recently played: a loose stack on the table
        var rng = SeededRNG(seed: 4)
        for i in 0..<5 {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.roughness.contents = 0.55
            stack.append(m)
            let b = SCNBox(width: 0.31, height: 0.004, length: 0.31, chamferRadius: 0.001)
            b.materials = [edge, edge, edge, edge, m, edge]
            let node = SCNNode(geometry: b)
            node.position = SCNVector3(-0.52 + CGFloat.random(in: -0.015...0.015, using: &rng),
                                       0.002 + CGFloat(4 - i) * 0.0042,
                                       -0.02 + CGFloat.random(in: -0.015...0.015, using: &rng))
            node.eulerAngles.y = CGFloat.random(in: -0.12...0.12, using: &rng) + 0.2
            scene.rootNode.addChildNode(node)
        }
    }

    // MARK: Lights & camera

    private func buildLights() {
        // Warm reading lamp above-right: the key light, with soft shadows
        let lamp = SCNLight()
        lamp.type = .spot
        lamp.color = NSColor(calibratedRed: 1, green: 0.82, blue: 0.62, alpha: 1)
        lamp.intensity = variant == .fireside ? 160 : 80
        lampLight = lamp
        lamp.spotInnerAngle = 25
        lamp.spotOuterAngle = 75
        lamp.castsShadow = true
        lamp.shadowRadius = 8
        lamp.shadowSampleCount = 16
        lamp.shadowMapSize = CGSize(width: 2048, height: 2048)
        lamp.shadowColor = NSColor(white: 0, alpha: 0.6)
        lamp.attenuationEndDistance = 4
        lamp.attenuationFalloffExponent = 2
        let lampNode = SCNNode()
        lampNode.light = lamp
        lampNode.position = SCNVector3(0.55, 1.1, 0.25)
        lampNode.look(at: SCNVector3(-0.05, 0, -0.02))
        scene.rootNode.addChildNode(lampNode)

        // Cool moonlight from a window on the right
        let moon = SCNLight()
        moon.type = .directional
        moon.color = NSColor(calibratedRed: 0.55, green: 0.65, blue: 0.9, alpha: 1)
        moon.intensity = 18
        moonLight = moon
        let moonNode = SCNNode()
        moonNode.light = moon
        moonNode.eulerAngles = SCNVector3(-0.6, 0.9, 0)
        scene.rootNode.addChildNode(moonNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.color = NSColor(calibratedRed: 0.3, green: 0.22, blue: 0.17, alpha: 1)
        ambient.intensity = 12
        ambientLight = ambient
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)
    }

    // MARK: Photo scene

    private let photoLabel = SCNMaterial()
    private let photoSleeve = SCNMaterial()
    private let photoRing = SCNMaterial()
    private let photoRingGlow = SCNMaterial()
    private let photoPointer = SCNMaterial()
    private var photoButtons: [(control: FiresideControl, node: SCNNode, glow: SCNNode)] = []

    /// Button flash + a small dip, like the 3D buttons being pushed.
    private func pressPhotoButton(_ c: FiresideControl) {
        guard let b = photoButtons.first(where: { $0.control == c }) else { return }
        lastPress = Date()
        for n in [b.node, b.glow] {
            n.removeAllActions(); n.scale = SCNVector3(1, 1, 1)
            n.runAction(.sequence([.scale(to: 0.88, duration: 0.05), .wait(duration: 0.08), .scale(to: 1, duration: 0.18)]))
        }
        b.glow.removeAction(forKey: "flash")
        b.glow.opacity = 1
        b.glow.runAction(.sequence([.wait(duration: 0.12), .fadeOpacity(to: 0.4, duration: 0.7)]), forKey: "flash")
    }
    private var photoSize = CGSize(width: 1, height: 1)

    /// Position on the backdrop (its local unit square) for a point in photo pixels.
    private func photoLocal(_ x: Double, _ y: Double, z: CGFloat) -> SCNVector3 {
        SCNVector3(CGFloat(x) / photoSize.width - 0.5, 0.5 - CGFloat(y) / photoSize.height, z)
    }

    /// Photo pixel under a world-space point (from a hit test).
    private func photoPoint(atWorld w: SCNVector3) -> PhotoSceneSpec.Point {
        let l = footageNode.convertPosition(w, from: nil)
        return .init(x: Double((l.x + 0.5) * photoSize.width), y: Double((0.5 - l.y) * photoSize.height))
    }

    private func buildPhoto(_ spec: PhotoSceneSpec, _ url: URL) {
        buildFootage(url)
        footageLight.removeFromParentNode() // nothing 3D to light
        if let rep = NSImage(contentsOf: url)?.representations.first, rep.pixelsWide > 0 {
            photoSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            mediaAspect = photoSize.width / photoSize.height
        }
        @discardableResult func overlay(_ m: SCNMaterial, _ geo: SCNGeometry, at p: SCNVector3) -> SCNNode {
            m.lightingModel = .constant
            m.writesToDepthBuffer = false
            geo.materials = [m]
            let n = SCNNode(geometry: geo)
            n.position = p
            n.castsShadow = false
            footageNode.addChildNode(n)
            return n
        }
        // Spinning album-art label, masked to a disc and squashed to the label's ellipse
        let L = spec.label
        photoLabel.diffuse.wrapS = .clamp; photoLabel.diffuse.wrapT = .clamp
        photoLabel.transparent.contents = Tex.discMask()
        photoLabel.transparencyMode = .aOne
        overlay(photoLabel, SCNPlane(width: CGFloat(2 * L.rx) / photoSize.width, height: CGFloat(2 * L.ry) / photoSize.height),
                at: photoLocal(L.cx, L.cy, z: 0.001))
        // Fixed light and shade on top of it
        let shade = SCNMaterial()
        shade.diffuse.contents = Tex.labelShade()
        overlay(shade, SCNPlane(width: CGFloat(2 * L.rx) / photoSize.width, height: CGFloat(2 * L.ry) / photoSize.height),
                at: photoLocal(L.cx, L.cy, z: 0.002))
        // Spindle pin (doesn't spin)
        let pin = SCNMaterial()
        pin.diffuse.contents = Tex.spindlePin()
        let pinH = L.ry * 0.62
        overlay(pin, SCNPlane(width: CGFloat(pinH * 0.4) / photoSize.width, height: CGFloat(pinH) / photoSize.height),
                at: photoLocal(spec.spindle.x, spec.spindle.y - pinH * 0.3, z: 0.003))
        // Volume scale around the knob, then the knob itself redrawn from the photo on top of it
        if let R = spec.volumeRing {
            let geo = { SCNPlane(width: CGFloat(2 * R.rx) / self.photoSize.width, height: CGFloat(2 * R.ry) / self.photoSize.height) }
            overlay(photoRing, geo(), at: photoLocal(R.cx, R.cy, z: 0.004))
            photoRingGlow.blendMode = .add
            overlay(photoRingGlow, geo(), at: photoLocal(R.cx, R.cy, z: 0.0045)).opacity = 0.7
            if let K = spec.knob {
                // Cut-out of the knob from the photo (slightly larger than its top, to include its body)
                let kx = K.rx * 1.25, ky = K.ry * 2.0, cy = K.cy + K.ry * 0.7
                let patch = SCNMaterial()
                patch.diffuse.contents = footageMaterial.diffuse.contents
                patch.diffuse.contentsTransform = SCNMatrix4Mult(
                    SCNMatrix4MakeScale(CGFloat(2 * kx) / photoSize.width, CGFloat(2 * ky) / photoSize.height, 1),
                    SCNMatrix4MakeTranslation(CGFloat(K.cx - kx) / photoSize.width, CGFloat(cy - ky) / photoSize.height, 0))
                patch.transparent.contents = Tex.discMask()
                patch.transparencyMode = .aOne
                overlay(patch, SCNPlane(width: CGFloat(2 * kx) / photoSize.width, height: CGFloat(2 * ky) / photoSize.height),
                        at: photoLocal(K.cx, cy, z: 0.005))
            }
        }
        // Turning pointer on top of the knob
        if let K = spec.knob {
            photoPointer.diffuse.contents = Tex.knobPointer()
            photoPointer.diffuse.wrapS = .clamp; photoPointer.diffuse.wrapT = .clamp
            photoPointer.transparencyMode = .aOne
            overlay(photoPointer, SCNPlane(width: CGFloat(2 * K.rx) / photoSize.width, height: CGFloat(2 * K.ry) / photoSize.height),
                    at: photoLocal(K.cx, K.cy, z: 0.006))
        }
        // Transport buttons: brushed caps with glowing symbols
        let ctls: [FiresideControl] = [.previous, .playPause, .next]
        for (i, B) in (spec.buttons ?? []).prefix(3).enumerated() {
            let size = { SCNPlane(width: CGFloat(2 * B.rx) / self.photoSize.width, height: CGFloat(2 * B.ry) / self.photoSize.height) }
            // A dark collar, slightly larger, that the cap sits in
            let collar = SCNMaterial()
            collar.diffuse.contents = NSColor(white: 0.02, alpha: 0.9)
            collar.transparent.contents = Tex.discMask(); collar.transparencyMode = .aOne
            overlay(collar, SCNPlane(width: CGFloat(2.5 * B.rx) / photoSize.width, height: CGFloat(2.5 * B.ry) / photoSize.height),
                    at: photoLocal(B.cx, B.cy, z: 0.004))
            let cap = SCNMaterial()
            cap.diffuse.contents = Tex.buttonCap(i)
            cap.multiply.contents = Tex.sleeveLight()
            cap.transparent.contents = Tex.discMask(); cap.transparencyMode = .aOne
            let capNode = overlay(cap, size(), at: photoLocal(B.cx, B.cy, z: 0.005))
            let glow = SCNMaterial()
            glow.diffuse.contents = Tex.buttonCap(i, glow: true)
            glow.blendMode = .add
            let g = overlay(glow, size(), at: photoLocal(B.cx, B.cy, z: 0.0055))
            g.opacity = 0.4
            photoButtons.append((ctls[i], capNode, g))
        }
        setVolume(SystemVolume.get())
        // Album sleeve, warped onto the sleeve in the photo
        if let q = spec.sleeve, q.count == 4 {
            photoSleeve.multiply.contents = Tex.sleeveLight()
            overlay(photoSleeve, quadGrid(q), at: SCNVector3(0, 0, 0.001))
        }
    }

    /// A finely subdivided quad following the perspective of `q`, so the texture isn't bent.
    private func quadGrid(_ q: [PhotoSceneSpec.Point], n: Int = 16) -> SCNGeometry {
        let H = Homography(q)
        var verts: [SCNVector3] = [], uvs: [CGPoint] = [], idx: [Int32] = []
        for j in 0...n {
            for i in 0...n {
                let s = Double(i) / Double(n), t = Double(j) / Double(n)
                let p = H.map(s, t)
                verts.append(photoLocal(p.x, p.y, z: 0))
                uvs.append(CGPoint(x: s, y: t))
            }
        }
        for j in 0..<n {
            for i in 0..<n {
                let a = Int32(j * (n + 1) + i), b = a + 1, c = a + Int32(n + 1), d = c + 1
                idx += [a, c, b, b, c, d]
            }
        }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: uvs)],
                           elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    }

    // MARK: Real footage backdrop

    private let footageNode = SCNNode()
    private let footageLight = SCNNode()
    private var footagePlayer: AVPlayer?

    /// Pause/resume things that run on their own when the view stops drawing (the background video).
    func setActive(_ on: Bool) {
        lock.lock(); active = on; if on { lastTime = nil }; lock.unlock()
        if on { footagePlayer?.play() } else { footagePlayer?.pause() }
    }
    /// While false, the per-frame updates stop. They change the scene every frame, which on its own
    /// makes SceneKit keep drawing new frames.
    private var active = true
    private var videoOutput: AVPlayerItemVideoOutput?
    private let footageMaterial = SCNMaterial()
    private var textureCache: CVMetalTextureCache?
    private var currentFrame: CVMetalTexture? // keeps the GPU texture alive while it's displayed
    private var mediaAspect: CGFloat = 16 / 9
    private var lastSample: TimeInterval = 0
    private var lightLevel: CGFloat = 0.3
    private var tinted = false
    /// How far behind the camera's focus the footage sits; the depth of field blurs it naturally.
    private static let footageDistance: CGFloat = 2.6

    private func buildFootage(_ url: URL) {
        let m = footageMaterial
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.black
        let type = UTType(filenameExtension: url.pathExtension)
        let isVideo = type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
        if isVideo {
            let item = AVPlayerItem(url: url)
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(out)
            videoOutput = out
            let p = AVPlayer(playerItem: item)
            p.isMuted = true
            p.actionAtItemEnd = .none
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak p] _ in
                p?.seek(to: .zero); p?.play()
            }
            p.play()
            footagePlayer = p
            Task { [weak self] in
                guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                      let size = try? await track.load(.naturalSize), size.height > 0 else { return }
                self?.mediaAspect = size.width / size.height
            }
        } else if let img = NSImage(contentsOf: url) {
            m.diffuse.contents = img
            if img.size.height > 0 { mediaAspect = img.size.width / img.size.height }
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil), let (c, lum) = Self.average(cg) {
                applyFootageTint(c); lightLevel = lum
            }
        }
        footageNode.geometry = SCNPlane(width: 1, height: 1)
        footageNode.geometry?.materials = [m]
        footageNode.castsShadow = false
        footageNode.position = SCNVector3(0, 0, -Self.footageDistance)
        cameraNode.addChildNode(footageNode)

        // Light spilling from the footage onto the table and turntable (follows the video).
        let l = SCNLight()
        l.type = .directional
        l.castsShadow = true
        l.shadowRadius = 10
        l.shadowSampleCount = 16
        l.shadowMapSize = CGSize(width: 2048, height: 2048)
        l.shadowColor = NSColor(white: 0, alpha: 0.7)
        l.orthographicScale = 2.5
        l.intensity = 0
        footageLight.light = l
        footageLight.position = SCNVector3(-0.4, 1.0, -2.0)
        footageLight.look(at: SCNVector3(0, 0, 0.1))
        scene.rootNode.addChildNode(footageLight)
    }

    /// Keep the footage filling the view, and let its brightness and colour light the room.
    private func updateFootage(_ renderer: SCNSceneRenderer, time: TimeInterval) {
        let vp = renderer.currentViewport
        if vp.height > 0, let fov = cameraNode.camera?.fieldOfView {
            let h = 2 * Self.footageDistance * tan(fov * .pi / 360)
            let w = h * vp.width / vp.height
            let H = max(h, w / mediaAspect) * 1.03
            footageNode.scale = SCNVector3(H * mediaAspect, H, 1)
        }
        if let out = videoOutput {
            let t = out.itemTime(forHostTime: CACurrentMediaTime())
            if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                // Show the frame: wrap the decoded pixels as a Metal texture (no copy).
                if textureCache == nil, let dev = renderer.device {
                    CVMetalTextureCacheCreate(nil, nil, dev, nil, &textureCache)
                }
                if let cache = textureCache {
                    var cv: CVMetalTexture?
                    CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm_srgb,
                                                              CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cv)
                    if let cv, let tex = CVMetalTextureGetTexture(cv) {
                        currentFrame = cv
                        footageMaterial.diffuse.contents = tex
                    }
                }
                // Let the footage light the room ~10 times a second.
                if time - lastSample > 0.1, let (c, lum) = Self.average(pb) {
                    lastSample = time
                    lightLevel += (lum - lightLevel) * 0.6
                    if !tinted { tinted = true; DispatchQueue.main.async { self.applyFootageTint(c) } }
                    footageLight.light?.color = c
                }
            }
        }
        footageLight.light?.intensity = 40 + lightLevel * 700
    }

    private func applyFootageTint(_ c: NSColor) {
        footageLight.light?.color = c
        scene.lightingEnvironment.contents = c.withAlphaComponent(1)
        scene.lightingEnvironment.intensity = 0.12
    }

    /// Average colour (normalised so its brightest channel is 1) and mean luminance of an image.
    private static func average(_ pb: CVPixelBuffer) -> (NSColor, CGFloat)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var r = 0.0, g = 0.0, b = 0.0, n = 0.0
        for y in stride(from: 0, to: h, by: 24) {
            for x in stride(from: 0, to: w, by: 24) {
                let o = y * row + x * 4 // BGRA
                b += Double(p[o]); g += Double(p[o + 1]); r += Double(p[o + 2]); n += 1
            }
        }
        return normalised(r / n / 255, g / n / 255, b / n / 255)
    }

    private static func average(_ cg: CGImage) -> (NSColor, CGFloat)? {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let d = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return normalised(Double(d[0]) / 255, Double(d[1]) / 255, Double(d[2]) / 255)
    }

    private static func normalised(_ r: Double, _ g: Double, _ b: Double) -> (NSColor, CGFloat) {
        let m = max(r, g, b, 0.001)
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return (NSColor(calibratedRed: r / m, green: g / m, blue: b / m, alpha: 1), CGFloat(lum))
    }

    private func buildCamera() {
        let cam = SCNCamera()
        cam.fieldOfView = 42
        cam.zNear = 0.02
        cam.zFar = 20
        cam.wantsHDR = true
        cam.wantsExposureAdaptation = false
        cam.exposureOffset = -0.5
        cam.bloomIntensity = 0.7
        cam.bloomThreshold = 0.9
        cam.bloomBlurRadius = 14
        cam.wantsDepthOfField = true
        cam.fStop = 0.5
        cam.apertureBladeCount = 7
        cam.focalBlurSampleCount = 12
        cam.vignettingIntensity = 0.7
        cam.vignettingPower = 0.9
        cam.grainIntensity = 0.06
        cam.grainScale = 1
        cam.colorFringeStrength = 0.4
        cam.colorFringeIntensity = 0.6
        cam.screenSpaceAmbientOcclusionIntensity = 0.8
        cam.screenSpaceAmbientOcclusionRadius = 0.08
        cam.contrast = 0.1
        cam.saturation = 1.05
        cameraNode.camera = cam
        scene.rootNode.addChildNode(cameraNode)
        setCamera(.wide, CameraPose())
    }
}

// MARK: Clickable view

enum FiresideControl { case previous, playPause, next, volume }

/// SCNView that turns clicks on the 3D transport buttons into playback commands.
/// When the window lets clicks through (wallpaper mode) it can't receive them directly,
/// so it watches clicks system-wide and reacts only to ones that land on bare desktop.
final class FiresideSCNView: SCNView {
    var room: FiresideScene?
    var onControl: ((FiresideControl) -> Void)?
    var onVolume: ((Float) -> Void)?
    private var monitor: Any?
    /// An in-progress click or drag on the volume knob.
    private var knobGrab: (start: NSPoint, volume: Float, rightSide: Bool, moved: Bool)?

    // Camera dragging (only when the window takes mouse events itself)
    var framing: Framing = .wide
    var pose = CameraPose()
    var resetPose = CameraPose()
    var onCameraChange: ((CameraPose) -> Void)?
    /// The pose most recently applied by dragging, so SwiftUI updates don't re-animate it.
    private(set) var livePose: CameraPose?
    var isOrbiting: Bool { orbitStart != nil }
    // Drags in the room turn the camera; they never move the window.
    override var mouseDownCanMoveWindow: Bool { false }
    private var orbitStart: (point: NSPoint, pose: CameraPose)?
    private var zoomSave: DispatchWorkItem?

    private func applyPose(_ p: CameraPose, save: Bool) {
        let p = p.clamped()
        pose = p
        livePose = p
        room?.setCamera(framing, p, animated: false)
        if save { onCameraChange?(p) }
    }

    // MARK: Pause when nobody can see it (battery)

    private var visibilityObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var coverageTimer: Timer?
    private var screensAsleep = false
    private var screenLocked = false
    private var coveredByWindows = false
    /// Whether the scene is currently being drawn.
    private(set) var isRenderingActive = true
    /// Frame rate while visible (from the Performance setting).
    var activeFPS = 30 { didSet { if isRenderingActive { preferredFramesPerSecond = activeFPS } } }

    private func observeVisibility() {
        for (c, o) in visibilityObservers { c.removeObserver(o) }
        visibilityObservers = []
        coverageTimer?.invalidate(); coverageTimer = nil
        guard let window else { return }
        func on(_ c: NotificationCenter, _ name: Notification.Name, object: Any? = nil, _ f: @escaping (FiresideSCNView) -> Void) {
            let o = c.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { f(self); self.updateRendering() } }
            }
            visibilityObservers.append((c, o))
        }
        let ws = NSWorkspace.shared.notificationCenter
        let dn = DistributedNotificationCenter.default()
        on(.default, NSWindow.didChangeOcclusionStateNotification, object: window) { _ in }
        on(ws, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        on(ws, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.screenLocked = true }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.screenLocked = false }
        on(dn, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        on(dn, Notification.Name("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
        on(ws, NSWorkspace.activeSpaceDidChangeNotification) { $0.checkCoverage() }
        // macOS counts the window as visible while any sliver shows (e.g. behind the translucent menu bar),
        // so also check once a second whether other windows cover all of it.
        coverageTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkCoverage() }
        }
        coverageTimer?.tolerance = 0.3
        updateRendering()
    }

    private func checkCoverage() {
        guard let window else { return }
        let covered = window.occlusionState.contains(.visible) && Self.isCovered(window)
        if covered != coveredByWindows { coveredByWindows = covered; updateRendering() }
    }

    private func updateRendering() {
        let visible = (window?.isVisible ?? false) && (window?.occlusionState.contains(.visible) ?? false)
            && !screensAsleep && !screenLocked && !coveredByWindows
        guard visible != isRenderingActive else { return }
        isRenderingActive = visible
        rendersContinuously = visible
        isPlaying = visible
        scene?.isPaused = !visible // particles and actions too
        // SceneKit's frame timer can keep running regardless; at 1 fps that costs next to nothing.
        preferredFramesPerSecond = visible ? activeFPS : 1
        room?.setActive(visible)
        if visible { needsDisplay = true }
    }

    /// Whether normal app windows in front of `window` cover all of its usable area
    /// (menu bar and Dock excluded: what shows through them is blurred anyway).
    static func isCovered(_ window: NSWindow) -> Bool {
        guard let screen = window.screen, let primary = NSScreen.screens.first else { return false }
        let region = window.frame.intersection(screen.visibleFrame)
        guard region.width > 1, region.height > 1 else { return false }
        // Quartz window bounds use a top-left origin on the primary screen.
        let r = CGRect(x: region.minX, y: primary.frame.maxY - region.maxY, width: region.width, height: region.height)
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        var rects: [CGRect] = []
        for info in list { // front to back
            if (info[kCGWindowNumber as String] as? Int) == window.windowNumber { break } // the rest are behind us
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.95,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b), rect.intersects(r) else { continue }
            rects.append(rect)
        }
        guard !rects.isEmpty else { return false }
        let nx = 48, ny = 30
        for j in 0..<ny {
            for i in 0..<nx {
                let p = CGPoint(x: r.minX + (CGFloat(i) + 0.5) * r.width / CGFloat(nx),
                                y: r.minY + (CGFloat(j) + 0.5) * r.height / CGFloat(ny))
                if !rects.contains(where: { $0.contains(p) }) { return false }
            }
        }
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeVisibility()
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        guard window != nil else { return }
        Self.debugLog("monitor installed")
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch e.type {
                case .leftMouseDown: self.handleDesktopClick()
                case .leftMouseDragged: if self.knobGrab != nil { self.knobDragged(to: NSEvent.mouseLocation) }
                case .leftMouseUp: if self.knobGrab != nil { self.knobReleased() }
                case .scrollWheel: self.handleDesktopScroll(e)
                default: break
                }
            }
        }
    }

    // Normal window (not click-through): events arrive directly.
    override func mouseDown(with event: NSEvent) {
        if trigger(at: convert(event.locationInWindow, from: nil)) { return }
        if event.clickCount == 2 && room?.variant.isPhoto != true {
            // Double-click: back to the angle picked in the menu (gliding there).
            livePose = nil
            onCameraChange?(resetPose)
            return
        }
        if room?.variant.isPhoto != true { orbitStart = (NSEvent.mouseLocation, pose) } // a photo has a fixed view
    }
    override func mouseDragged(with event: NSEvent) {
        if knobGrab != nil { knobDragged(to: NSEvent.mouseLocation); return }
        guard let o = orbitStart else { return super.mouseDragged(with: event) }
        let pt = NSEvent.mouseLocation
        // Drag right → camera swings left around the deck (like turning the table); drag up → look from higher.
        var p = o.pose
        p.yaw = o.pose.yaw - Double(pt.x - o.point.x) * 0.005
        p.pitch = o.pose.pitch - Double(pt.y - o.point.y) * 0.004
        applyPose(p, save: false)
    }
    override func mouseUp(with event: NSEvent) {
        if knobGrab != nil { knobReleased(); return }
        if orbitStart != nil {
            orbitStart = nil
            applyPose(pose, save: true)
            return
        }
        super.mouseUp(with: event)
    }
    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if scroll(event, at: p) { return }
        if room?.variant.isPhoto == true { return }
        // Zoom the camera
        var d = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { d = -d }
        var np = pose
        np.zoom = pose.zoom * exp(-Double(d) * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04))
        applyPose(np, save: false)
        // Save once scrolling settles
        zoomSave?.cancel()
        let w = DispatchWorkItem { [weak self] in guard let self else { return }; self.applyPose(self.pose, save: true) }
        zoomSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func worldHit(_ p: CGPoint) -> SCNVector3? {
        hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue]).first?.worldCoordinates
    }

    @discardableResult
    private func trigger(at p: CGPoint) -> Bool {
        guard let room, let w = worldHit(p), let ctl = room.control(atWorld: w) else { return false }
        if ctl == .volume {
            knobGrab = (NSEvent.mouseLocation, room.volume ?? SystemVolume.get() ?? 0.5, room.isRightOfVolumeKnob(w), false)
            return true
        }
        room.press(ctl)
        onControl?(ctl)
        return true
    }

    // MARK: Volume knob

    /// Dragging up or right turns it up.
    var isAdjustingVolume: Bool { knobGrab != nil }

    private func knobDragged(to pt: NSPoint) {
        guard var g = knobGrab else { return }
        let dx = pt.x - g.start.x, dy = pt.y - g.start.y
        if abs(dx) + abs(dy) > 4 { g.moved = true }
        knobGrab = g
        if g.moved { setVolume(g.volume + Float((dx + dy) / 250)) }
    }

    /// A click without dragging steps 10%: right half louder, left half quieter.
    private func knobReleased() {
        guard let g = knobGrab else { return }
        knobGrab = nil
        if !g.moved { setVolume(g.volume + (g.rightSide ? 0.1 : -0.1)) }
    }

    @discardableResult
    private func scroll(_ e: NSEvent, at p: CGPoint) -> Bool {
        guard let room, let w = worldHit(p), room.control(atWorld: w) == .volume else { return false }
        var d = e.scrollingDeltaY
        if e.isDirectionInvertedFromDevice { d = -d } // so pushing up is louder either way
        setVolume((room.volume ?? 0.5) + Float(d * (e.hasPreciseScrollingDeltas ? 0.004 : 0.04)))
        return true
    }

    private func setVolume(_ v: Float) {
        let v = min(1, max(0, v))
        room?.setVolume(v)
        onVolume?(v)
    }

    private func handleDesktopScroll(_ e: NSEvent) {
        guard isRenderingActive, let window, window.ignoresMouseEvents, window.isVisible else { return }
        let pt = NSEvent.mouseLocation
        guard window.frame.contains(pt) else { return }
        let p = convert(window.convertPoint(fromScreen: pt), from: nil)
        // Cheap 3D check first; only then ask the window server what's on top.
        guard let room, let w = worldHit(p), room.control(atWorld: w) == .volume, Self.onlyDesktopUnder(pt) else { return }
        scroll(e, at: p)
    }

    private func handleDesktopClick() {
        let pt = NSEvent.mouseLocation
        guard let window else { return Self.debugLog("click \(pt): no window") }
        guard window.ignoresMouseEvents, window.isVisible else { return Self.debugLog("click \(pt): window takes clicks itself / hidden") }
        guard window.frame.contains(pt) else { return Self.debugLog("click \(pt): outside window \(window.frame)") }
        guard Self.onlyDesktopUnder(pt) else { return Self.debugLog("click \(pt): covered by another window") }
        let p = convert(window.convertPoint(fromScreen: pt), from: nil)
        let hit = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue]).first
        Self.debugLog("click \(pt) view \(p) bounds \(bounds.size) hit \(hit.map { "\($0.worldCoordinates)" } ?? "none")")
        trigger(at: p)
    }

    /// Click diagnostics, off unless enabled with
    /// `defaults write app.spindle.turntable debugClicks -bool true` → ~/Library/Logs/Spindle-clicks.log
    static func debugLog(_ s: String) {
        guard UserDefaults.standard.bool(forKey: "debugClicks") else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Spindle-clicks.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// True when no app window, menu bar or Dock covers this screen point.
    private static func onlyDesktopUnder(_ pt: NSPoint) -> Bool {
        guard let primary = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        let q = CGPoint(x: pt.x, y: primary.frame.maxY - pt.y) // window bounds use a top-left origin
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer > iconLevel,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { continue }
            if r.contains(q) {
                debugLog("  covered by \(info[kCGWindowOwnerName as String] ?? "?") layer \(layer) bounds \(r)")
                return false
            }
        }
        return true
    }
}

// MARK: SwiftUI bridge

struct Fireside3DView: NSViewRepresentable {
    let player: NowPlayingMonitor
    var variant: RoomVariant = .fireside
    let options: RenderOptions
    /// Called when the user drags/zooms the camera (save it).
    var onCameraChange: (CameraPose) -> Void = { _ in }
    /// Pose a double-click returns to.
    var resetPose = CameraPose()
    let showArtwork: Bool
    var showRecent = true
    let labelColor: NSColor
    /// Fire and level LEDs follow the music.
    var reactToMusic = false
    /// Light the room for the local time of day.
    var followTimeOfDay = false

    final class Coordinator {
        let room: FiresideScene
        init(variant: RoomVariant) { room = FiresideScene(variant: variant) }
        var timer: Timer?
        var followTimeOfDay = false
        var artworkKey: ObjectIdentifier?
        var caption: String?
        // Last seen playback, to animate buttons when it changes from outside (e.g. media keys)
        var seenPlayback = false
        var lastTrackKey: String?
        var lastPlaying = false
        var lastState = FiresideState()
        var trackHistory: [String] = []
        var shownArtwork = true
        var recentIDs: [String] = []
        var options: RenderOptions?
        weak var view: FiresideSCNView?
    }

    func makeCoordinator() -> Coordinator { Coordinator(variant: variant) }

    func makeNSView(context: Context) -> FiresideSCNView {
        let v = FiresideSCNView(frame: .zero)
        v.room = context.coordinator.room
        let pl = player
        v.onControl = { ctl in
            switch ctl {
            case .previous: pl.previousTrack()
            case .playPause: pl.playPause()
            case .next: pl.nextTrack()
            case .volume: break
            }
        }
        v.onVolume = { SystemVolume.set($0) }
        v.pose = options.pose
        v.onCameraChange = onCameraChange
        context.coordinator.view = v
        v.scene = context.coordinator.room.scene
        v.pointOfView = context.coordinator.room.cameraNode
        v.delegate = context.coordinator.room
        v.rendersContinuously = true
        v.isPlaying = true
        v.activeFPS = ProcessInfo.processInfo.isLowPowerModeEnabled ? 20 : 30
        v.antialiasingMode = .multisampling4X
        v.backgroundColor = .black
        v.allowsCameraControl = false
        // Keep the render state in sync with playback (position drift isn't observable).
        let c = context.coordinator
        let p = player
        c.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                let st = p.fireside
                c.room.update(st)
                Self.animateExternalChanges(c, player: p, state: st)
                // Follow volume changes made elsewhere (keyboard keys, Control Center…)
                if c.view?.isAdjustingVolume != true && c.view?.isRenderingActive != false { c.room.setVolume(SystemVolume.get()) }
                if c.followTimeOfDay { c.room.setDaylight(FiresideScene.daylight()) }
            }
        }
        return v
    }

    func updateNSView(_ v: FiresideSCNView, context: Context) {
        let c = context.coordinator
        c.room.setReactive(reactToMusic)
        c.followTimeOfDay = followTimeOfDay
        c.room.setDaylight(followTimeOfDay ? FiresideScene.daylight() : nil)
        let st = player.fireside
        c.room.update(st)
        Self.animateExternalChanges(c, player: player, state: st)
        if c.options?.framing != options.framing || c.options?.pose != options.pose {
            // Changes made by dragging are already applied live; menu changes glide.
            c.room.setCamera(options.framing, options.pose, animated: c.options?.framing != options.framing || c.view?.livePose != options.pose)
        }
        v.framing = options.framing
        v.resetPose = resetPose
        if !v.isOrbiting { v.pose = options.pose }
        if c.options != options {
            c.options = options
            c.room.applyEffects(options)
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            v.activeFPS = lowPower ? min(20, options.performance.fps) : options.performance.fps
            v.antialiasingMode = options.performance == .battery ? .multisampling2X : .multisampling4X
        }
        let art = showArtwork ? player.artwork : nil
        let key = art.map(ObjectIdentifier.init)
        let t = player.track
        let caption = t.map { $0.title + "\u{1F}" + $0.artist }
        if key != c.artworkKey || c.shownArtwork != showArtwork || caption != c.caption {
            c.artworkKey = key
            c.shownArtwork = showArtwork
            c.caption = caption
            c.room.setArtwork(art, labelColor: labelColor, title: t?.title, artist: t?.artist)
        }
        let recent = showRecent ? Array(player.recent.dropFirst(player.track == nil ? 0 : 1).prefix(5)) : []
        if recent.map(\.id) != c.recentIDs {
            c.recentIDs = recent.map(\.id)
            c.room.setRecent(recent.compactMap { $0.artwork.flatMap(NSImage.init(data:)) })
        }
    }

    /// Press the matching 3D button when playback changes without a click here.
    @MainActor
    private static func animateExternalChanges(_ c: Coordinator, player: NowPlayingMonitor, state st: FiresideState) {
        let key = player.track.map { $0.source.rawValue + "|" + $0.id }
        defer { c.lastTrackKey = key; c.lastPlaying = st.playing; c.lastState = st; c.seenPlayback = true }
        guard c.seenPlayback else { if let key { c.trackHistory = [key] }; return }

        if key != c.lastTrackKey {
            guard let key else { return }
            if c.lastTrackKey != nil {
                c.room.changeRecord()
                // A song that simply ran to its end isn't a button press.
                let endedNaturally = c.lastState.duration > 0
                    && c.lastState.duration * (1 - c.lastState.progress(at: .now)) < 4
                let wentBack = c.trackHistory.count >= 2 && c.trackHistory[c.trackHistory.count - 2] == key
                if wentBack {
                    c.room.pressForExternalChange(.previous)
                    c.trackHistory.removeLast()
                } else {
                    if !endedNaturally { c.room.pressForExternalChange(.next) }
                    if c.trackHistory.last != key { c.trackHistory.append(key) }
                }
            } else {
                c.trackHistory.append(key)
            }
            if c.trackHistory.count > 50 { c.trackHistory.removeFirst(c.trackHistory.count - 50) }
        } else if key != nil && st.playing != c.lastPlaying {
            c.room.pressForExternalChange(.playPause)
        } else if key != nil {
            // Same song jumped back to the start: "previous" restarted it.
            let now = Date()
            let was = c.lastState.position + (c.lastState.playing ? now.timeIntervalSince(c.lastState.positionDate) : 0)
            let isNow = st.position + (st.playing ? now.timeIntervalSince(st.positionDate) : 0)
            let nearEnd = c.lastState.duration > 0 && c.lastState.duration - was < 4 // a repeat, not a press
            if was > 5 && isNow < 3 && !nearEnd { c.room.pressForExternalChange(.previous) }
        }
    }

    static func dismantleNSView(_ v: FiresideSCNView, coordinator: Coordinator) {
        coordinator.timer?.invalidate()
    }
}
