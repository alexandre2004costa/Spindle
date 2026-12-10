import AppKit
import CoreGraphics

/// Procedurally generated textures for the 3D room (no bundled assets needed).
enum Tex {
    private static func make(_ w: Int, _ h: Int, gray: Bool = false, _ draw: (CGContext) -> Void) -> CGImage {
        let cs = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let info = gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
        draw(ctx)
        return ctx.makeImage()!
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    // MARK: Wood

    /// Planks running along X. `tone` is the base RGB.
    static func wood(seed: UInt64, tone: (CGFloat, CGFloat, CGFloat), planks: Int, size: Int = 1024, seams: Bool = true, grain: CGFloat = 1) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: seed)
            let S = CGFloat(size)
            c.setFillColor(rgb(tone.0, tone.1, tone.2)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            let ph = S / CGFloat(planks)
            for p in 0..<planks {
                let y0 = CGFloat(p) * ph
                let shade = CGFloat.random(in: -0.12...0.1, using: &rng)
                c.setFillColor(shade > 0 ? rgb(1, 0.85, 0.6, shade * 0.6) : rgb(0, 0, 0, -shade))
                c.fill(CGRect(x: 0, y: y0, width: S, height: ph))
                // grain
                for _ in 0..<Int(ph * 0.9) {
                    let gy = y0 + CGFloat.random(in: 0...ph, using: &rng)
                    let amp = CGFloat.random(in: 0.3...3, using: &rng)
                    let period = CGFloat.random(in: 60...380, using: &rng)
                    let phase = CGFloat.random(in: 0...6.28, using: &rng)
                    c.beginPath()
                    c.move(to: CGPoint(x: 0, y: gy + amp * sin(phase)))
                    var x: CGFloat = 0
                    while x < S { x += 12; c.addLine(to: CGPoint(x: x, y: gy + amp * sin(x / period + phase))) }
                    let dark = Bool.random(using: &rng)
                    c.setStrokeColor(dark ? rgb(0.05, 0.02, 0, .random(in: 0.06...0.3, using: &rng) * grain)
                                          : rgb(1, 0.85, 0.65, .random(in: 0.03...0.1, using: &rng) * grain))
                    c.setLineWidth(.random(in: 0.4...2.2, using: &rng))
                    c.strokePath()
                }
                // a knot now and then
                if Double.random(in: 0...1, using: &rng) < 0.35 {
                    let kx = CGFloat.random(in: 0...S, using: &rng), ky = y0 + ph / 2
                    for i in 0..<6 {
                        let r = CGFloat(i) * 3 + 3
                        c.setStrokeColor(rgb(0.08, 0.04, 0.01, 0.25))
                        c.setLineWidth(1.2)
                        c.strokeEllipse(in: CGRect(x: kx - r * 2.4, y: ky - r, width: r * 4.8, height: r * 2))
                    }
                }
                if seams {
                    c.setFillColor(rgb(0, 0, 0, 0.55)); c.fill(CGRect(x: 0, y: y0, width: S, height: 2))
                    // staggered butt joints
                    let jx = CGFloat.random(in: 0...S, using: &rng)
                    c.fill(CGRect(x: jx, y: y0, width: 2, height: ph))
                }
            }
        }
    }

    // MARK: Stone, plaster, soot

    static func stone(seed: UInt64, size: Int = 1024) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: seed)
            let S = CGFloat(size)
            c.setFillColor(rgb(0.09, 0.08, 0.07)); c.fill(CGRect(x: 0, y: 0, width: S, height: S)) // mortar
            let rows = 6
            let rh = S / CGFloat(rows)
            for r in 0..<rows {
                var x = -CGFloat.random(in: 0...rh, using: &rng)
                while x < S {
                    let w = CGFloat.random(in: rh * 1.0...rh * 2.1, using: &rng)
                    let rect = CGRect(x: x + 5, y: CGFloat(r) * rh + 5, width: w - 10, height: rh - 10)
                    let t = CGFloat.random(in: 0...1, using: &rng)
                    c.setFillColor(rgb(0.2 + t * 0.09, 0.175 + t * 0.07, 0.155 + t * 0.06))
                    c.addPath(CGPath(roundedRect: rect, cornerWidth: rh * 0.22, cornerHeight: rh * 0.22, transform: nil))
                    c.fillPath()
                    // surface variation
                    for _ in 0..<40 {
                        let p = CGPoint(x: .random(in: rect.minX...rect.maxX, using: &rng), y: .random(in: rect.minY...rect.maxY, using: &rng))
                        let s = CGFloat.random(in: 4...28, using: &rng)
                        c.setFillColor(Bool.random(using: &rng) ? rgb(0, 0, 0, 0.08) : rgb(1, 0.95, 0.9, 0.05))
                        c.fillEllipse(in: CGRect(x: p.x - s, y: p.y - s / 2, width: s * 2, height: s))
                    }
                    x += w
                }
            }
            speckle(c, S, &rng, count: 6000, alpha: 0.12)
        }
    }

    static func plaster(seed: UInt64, tone: (CGFloat, CGFloat, CGFloat), size: Int = 1024) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: seed)
            let S = CGFloat(size)
            c.setFillColor(rgb(tone.0, tone.1, tone.2)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            for _ in 0..<300 {
                let p = CGPoint(x: .random(in: 0...S, using: &rng), y: .random(in: 0...S, using: &rng))
                let s = CGFloat.random(in: 20...140, using: &rng)
                c.setFillColor(Bool.random(using: &rng) ? rgb(0, 0, 0, 0.035) : rgb(1, 1, 1, 0.025))
                c.fillEllipse(in: CGRect(x: p.x - s, y: p.y - s, width: s * 2, height: s * 2))
            }
            speckle(c, S, &rng, count: 20000, alpha: 0.06)
        }
    }

    /// Dark sooty firebox back with faint firebricks.
    static func firebox(size: Int = 512) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: 3)
            let S = CGFloat(size)
            c.setFillColor(rgb(0.07, 0.045, 0.035)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            let bh = S / 10
            for r in 0..<10 {
                var x: CGFloat = r % 2 == 0 ? 0 : -bh
                while x < S {
                    c.setFillColor(rgb(0.16, 0.08, 0.05, .random(in: 0.3...0.7, using: &rng)))
                    c.fill(CGRect(x: x + 2, y: CGFloat(r) * bh + 2, width: bh * 2 - 4, height: bh - 4))
                    x += bh * 2
                }
            }
            // soot: darker towards the top (CG origin is bottom-left)
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [rgb(0, 0, 0, 0), rgb(0, 0, 0, 0.85)] as CFArray, locations: [0, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: S * 0.3), end: CGPoint(x: 0, y: S), options: [])
        }
    }

    // MARK: Record

    /// Roughness map for the record top: concentric grooves, smoother gaps between tracks.
    static func grooves(size: Int = 1024) -> CGImage {
        make(size, size, gray: true) { c in
            var rng = SeededRNG(seed: 42)
            let S = CGFloat(size), ctr = CGPoint(x: S / 2, y: S / 2)
            c.setFillColor(gray: 0.35, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            let inner = S / 2 * 0.36, outer = S / 2 * 0.97
            let gaps: [CGFloat] = [0.2, 0.41, 0.6, 0.78].map { inner + $0 * (outer - inner) }
            var r = inner
            while r < outer {
                let inGap = gaps.contains { abs($0 - r) < 2.5 }
                c.setStrokeColor(gray: inGap ? 0.12 : .random(in: 0.22...0.55, using: &rng), alpha: 1)
                c.setLineWidth(0.9)
                c.strokeEllipse(in: CGRect(x: ctr.x - r, y: ctr.y - r, width: r * 2, height: r * 2))
                r += 1.1
            }
        }
    }

    static func solid(_ color: NSColor) -> CGImage {
        make(8, 8) { c in c.setFillColor(color.cgColor); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
    }

    /// Transport button cap: 0 = previous, 1 = play/pause, 2 = next.
    /// `glow` draws only the symbol (white on black) for use as an emission map.
    static func buttonCap(_ kind: Int, glow: Bool = false) -> CGImage {
        make(256, 256) { c in
            let S: CGFloat = 256
            if glow {
                c.setFillColor(rgb(0, 0, 0)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            } else {
                // Brushed aluminium: concentric fine rings
                c.setFillColor(rgb(0.07, 0.07, 0.075)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
                var rng = SeededRNG(seed: UInt64(40 + kind))
                var r: CGFloat = 2
                while r < S * 0.72 {
                    let v = CGFloat.random(in: 0.04...0.12, using: &rng)
                    c.setStrokeColor(rgb(v, v, v + 0.02, 0.5)); c.setLineWidth(1)
                    c.strokeEllipse(in: CGRect(x: S / 2 - r, y: S / 2 - r, width: r * 2, height: r * 2))
                    r += 1.3
                }
            }
            c.setFillColor(glow ? rgb(1, 0.72, 0.4) : rgb(0.85, 0.82, 0.78))
            let cy = S / 2, h: CGFloat = 70
            func tri(_ x: CGFloat, _ dir: CGFloat) { // dir +1 points right
                c.beginPath()
                c.move(to: CGPoint(x: x, y: cy - h / 2)); c.addLine(to: CGPoint(x: x, y: cy + h / 2))
                c.addLine(to: CGPoint(x: x + dir * h * 0.8, y: cy)); c.closePath(); c.fillPath()
            }
            switch kind {
            case 0:
                c.fill(CGRect(x: 52, y: cy - h / 2, width: 12, height: h))
                tri(122, -1); tri(178, -1)
            case 2:
                c.fill(CGRect(x: 192, y: cy - h / 2, width: 12, height: h))
                tri(134, 1); tri(78, 1)
            default:
                tri(50, 1)
                c.fill(CGRect(x: 140, y: cy - h / 2, width: 16, height: h))
                c.fill(CGRect(x: 168, y: cy - h / 2, width: 16, height: h))
            }
        }
    }

    /// Front of the displayed album sleeve: the cover art (or a plain dark sleeve)
    /// with the song title and artist printed in a band along the bottom.
    static func sleeve(art: NSImage?, title: String?, artist: String?) -> NSImage {
        let S: CGFloat = 1024
        return NSImage(size: NSSize(width: S, height: S), flipped: false) { r in
            if let art {
                art.draw(in: r, from: .zero, operation: .copy, fraction: 1)
            } else {
                NSColor(white: 0.12, alpha: 1).setFill(); r.fill()
            }
            let title = title?.trimmingCharacters(in: .whitespaces) ?? ""
            let artist = artist?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !title.isEmpty || !artist.isEmpty else { return true }

            // Darkening band so the text reads on any cover
            let band = NSRect(x: 0, y: 0, width: S, height: S * 0.4)
            NSGradient(colors: [NSColor(white: 0, alpha: 0.82), NSColor(white: 0, alpha: 0.6), NSColor(white: 0, alpha: 0)],
                       atLocations: [0, 0.55, 1], colorSpace: .sRGB)?.draw(in: band, angle: 90)

            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            let pad: CGFloat = 60
            let width = S - pad * 2
            func line(_ s: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, y: CGFloat) {
                let a = NSAttributedString(string: s, attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: weight),
                    .foregroundColor: NSColor(white: 1, alpha: alpha),
                    .paragraphStyle: para,
                ])
                a.draw(with: NSRect(x: pad, y: y, width: width, height: size * 1.3),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            if !artist.isEmpty { line(artist, size: 70, weight: .semibold, alpha: 0.85, y: pad) }
            if !title.isEmpty { line(title, size: 108, weight: .heavy, alpha: 1, y: pad + (artist.isEmpty ? 0 : 90)) }
            return true
        }
    }

    /// Ring of tick marks around the volume knob, seen from above (top of image = back of deck).
    /// Ticks sweep clockwise from 7:30 to 4:30. `lit` = how many ticks glow; `glow` draws only those.
    static let volumeTicks = 21
    static func volumeRing(lit: Int, glow: Bool) -> CGImage {
        make(256, 256) { c in
            let S: CGFloat = 256, ctr = CGPoint(x: S / 2, y: S / 2)
            c.clear(CGRect(x: 0, y: 0, width: S, height: S))
            if glow { c.setFillColor(rgb(0, 0, 0)); c.fill(CGRect(x: 0, y: 0, width: S, height: S)) }
            c.setLineCap(.round)
            for i in 0..<volumeTicks {
                let on = i < lit
                if glow && !on { continue }
                let f = CGFloat(i) / CGFloat(volumeTicks - 1)
                let th = (-135 + 270 * f) * .pi / 180 // clockwise from 12 o'clock
                let dir = CGPoint(x: sin(th), y: cos(th))
                let r0: CGFloat = S * 0.36, r1: CGFloat = S * (i % 5 == 0 ? 0.48 : 0.45)
                c.setStrokeColor(glow ? rgb(1, 0.62, 0.25) : (on ? rgb(1, 0.75, 0.45) : rgb(0.42, 0.42, 0.44)))
                c.setLineWidth(i % 5 == 0 ? 7 : 5)
                c.move(to: CGPoint(x: ctr.x + dir.x * r0, y: ctr.y + dir.y * r0))
                c.addLine(to: CGPoint(x: ctr.x + dir.x * r1, y: ctr.y + dir.y * r1))
                c.strokePath()
            }
        }
    }

    /// Label used when there's no artwork.
    static func plainLabel(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { r in
            color.setFill(); r.fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 44, weight: .heavy),
                                                        .foregroundColor: NSColor.black.withAlphaComponent(0.55), .kern: 10]
            let s = NSAttributedString(string: "SPINDLE", attributes: attrs)
            let sz = s.size()
            s.draw(at: NSPoint(x: (512 - sz.width) / 2, y: 330))
            let small = NSAttributedString(string: "33⅓ RPM · SIDE A", attributes: [.font: NSFont.systemFont(ofSize: 22, weight: .semibold),
                                                                                     .foregroundColor: NSColor.black.withAlphaComponent(0.5), .kern: 3])
            small.draw(at: NSPoint(x: (512 - small.size().width) / 2, y: 150))
            return true
        }
    }

    // MARK: Fire

    static func softDot(size: Int = 128) -> CGImage {
        make(size, size) { c in
            let S = CGFloat(size)
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [rgb(1, 1, 1, 1), rgb(1, 1, 1, 0.35), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 0.4, 1])!
            c.drawRadialGradient(g, startCenter: CGPoint(x: S / 2, y: S / 2), startRadius: 0,
                                 endCenter: CGPoint(x: S / 2, y: S / 2), endRadius: S / 2, options: [])
        }
    }

    /// Emission map for glowing logs: orange cracks and specks on black.
    static func embers(size: Int = 512) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: 8)
            let S = CGFloat(size)
            c.setFillColor(rgb(0, 0, 0)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            for _ in 0..<160 {
                let p = CGPoint(x: .random(in: 0...S, using: &rng), y: .random(in: 0...S * 0.45, using: &rng))
                let w = CGFloat.random(in: 4...40, using: &rng)
                c.setFillColor(rgb(1, .random(in: 0.25...0.55, using: &rng), 0.05, .random(in: 0.4...1, using: &rng)))
                c.fillEllipse(in: CGRect(x: p.x - w / 2, y: p.y - 1.5, width: w, height: 3))
            }
        }
    }

    // MARK: Environment

    /// Equirectangular lighting environment: a dark warm room with a bright fire on one side.
    static func environment() -> CGImage {
        make(1024, 512) { c in
            let cs = CGColorSpaceCreateDeviceRGB()
            let g = CGGradient(colorsSpace: cs, colors: [rgb(0.06, 0.04, 0.03), rgb(0.12, 0.08, 0.05), rgb(0.03, 0.02, 0.015)] as CFArray,
                               locations: [0, 0.5, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: 512), end: CGPoint(x: 0, y: 0), options: [])
            let fire = CGGradient(colorsSpace: cs, colors: [rgb(1, 0.6, 0.25, 1), rgb(1, 0.4, 0.1, 0.4), rgb(1, 0.3, 0.1, 0)] as CFArray,
                                  locations: [0, 0.3, 1])!
            c.drawRadialGradient(fire, startCenter: CGPoint(x: 330, y: 230), startRadius: 0, endCenter: CGPoint(x: 330, y: 230), endRadius: 160, options: [])
            let window = CGGradient(colorsSpace: cs, colors: [rgb(0.4, 0.5, 0.7, 0.5), rgb(0.3, 0.4, 0.6, 0)] as CFArray, locations: [0, 1])!
            c.drawRadialGradient(window, startCenter: CGPoint(x: 820, y: 300), startRadius: 0, endCenter: CGPoint(x: 820, y: 300), endRadius: 140, options: [])
        }
    }

    // MARK: Rainy day

    /// Soft, misty view out of the window: overcast sky, distant buildings with a few lit
    /// windows, and tree silhouettes. Drawn small so texture filtering makes it look out of focus.
    static func rainyOutside() -> CGImage {
        make(480, 320) { c in
            var rng = SeededRNG(seed: 21)
            let W: CGFloat = 480, H: CGFloat = 320
            let cs = CGColorSpaceCreateDeviceRGB()
            let sky = CGGradient(colorsSpace: cs, colors: [rgb(0.64, 0.68, 0.72), rgb(0.76, 0.79, 0.82), rgb(0.8, 0.82, 0.84)] as CFArray,
                                 locations: [0, 0.6, 1])!
            c.drawLinearGradient(sky, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: H * 0.25), options: [.drawsAfterEndLocation])
            // Distant buildings, two misty layers
            for (layer, tone, alpha) in [(0, 0.6, 0.55), (1, 0.48, 0.75)] as [(Int, CGFloat, CGFloat)] {
                var x: CGFloat = -10
                while x < W {
                    let w = CGFloat.random(in: 18...46, using: &rng)
                    let h = CGFloat.random(in: 40...(layer == 0 ? 150 : 110), using: &rng) + (layer == 0 ? 60 : 40)
                    c.setFillColor(rgb(tone - 0.04, tone, tone + 0.05, alpha))
                    c.fill(CGRect(x: x, y: 0, width: w, height: h))
                    // A few warm lit windows
                    if layer == 1 {
                        for _ in 0..<Int.random(in: 0...4, using: &rng) {
                            let wx = x + CGFloat.random(in: 3...(w - 6), using: &rng)
                            let wy = CGFloat.random(in: 50...(h - 8), using: &rng)
                            c.setFillColor(rgb(1, 0.82, 0.55, 0.55))
                            c.fill(CGRect(x: wx, y: wy, width: 3, height: 4))
                        }
                    }
                    x += w + CGFloat.random(in: 0...8, using: &rng)
                }
            }
            // Trees in front
            for _ in 0..<70 {
                let x = CGFloat.random(in: -20...W + 20, using: &rng)
                let r = CGFloat.random(in: 14...34, using: &rng)
                let y = CGFloat.random(in: 10...70, using: &rng)
                let v = CGFloat.random(in: 0.28...0.36, using: &rng)
                c.setFillColor(rgb(v - 0.03, v + 0.02, v + 0.02, 0.85))
                c.fillEllipse(in: CGRect(x: x - r, y: y - r * 0.6, width: r * 2, height: r * 1.9))
            }
            c.setFillColor(rgb(0.26, 0.3, 0.31)); c.fill(CGRect(x: 0, y: 0, width: W, height: 30))
            // Mist
            let fog = CGGradient(colorsSpace: cs, colors: [rgb(0.8, 0.82, 0.85, 0.6), rgb(0.8, 0.82, 0.85, 0)] as CFArray, locations: [0, 1])!
            c.drawLinearGradient(fog, start: CGPoint(x: 0, y: 30), end: CGPoint(x: 0, y: 240), options: [])
        }
    }

    /// Raindrops clinging to the glass (transparent background).
    static func rainDrops(seed: UInt64 = 5, size: Int = 1024) -> CGImage {
        make(size, size) { c in
            var rng = SeededRNG(seed: seed)
            let S = CGFloat(size)
            c.clear(CGRect(x: 0, y: 0, width: S, height: S))
            for i in 0..<1400 {
                let big = i % 9 == 0
                let r = big ? CGFloat.random(in: 4...9, using: &rng) : CGFloat.random(in: 1.2...3.5, using: &rng)
                let p = CGPoint(x: .random(in: 0...S, using: &rng), y: .random(in: 0...S, using: &rng))
                let rect = CGRect(x: p.x - r, y: p.y - r * 1.1, width: r * 2, height: r * 2.2)
                c.setFillColor(rgb(0.78, 0.82, 0.86, 0.3)); c.fillEllipse(in: rect)
                c.setStrokeColor(rgb(0.15, 0.18, 0.22, 0.45)); c.setLineWidth(max(0.8, r * 0.28))
                c.strokeEllipse(in: rect.insetBy(dx: r * 0.12, dy: r * 0.12))
                c.setFillColor(rgb(1, 1, 1, 0.75))
                c.fillEllipse(in: CGRect(x: p.x - r * 0.45, y: p.y + r * 0.3, width: r * 0.5, height: r * 0.5))
            }
        }
    }

    /// Water trickles running down the glass; tiles vertically so it can scroll forever.
    static func rainTrickles(seed: UInt64 = 9) -> CGImage {
        make(512, 1024) { c in
            var rng = SeededRNG(seed: seed)
            let W: CGFloat = 512, H: CGFloat = 1024
            c.clear(CGRect(x: 0, y: 0, width: W, height: H))
            c.setLineCap(.round)
            for _ in 0..<14 {
                let x0 = CGFloat.random(in: 10...W - 10, using: &rng)
                let amp = CGFloat.random(in: 1.5...6, using: &rng)
                let cycles = CGFloat(Int.random(in: 2...5, using: &rng))
                let phase = CGFloat.random(in: 0...6.3, using: &rng)
                let w = CGFloat.random(in: 1.2...2.4, using: &rng)
                let path = CGMutablePath()
                for i in 0...128 {
                    let y = H * CGFloat(i) / 128
                    let x = x0 + amp * sin(phase + cycles * 2 * .pi * y / H) // periodic in H → seamless
                    i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
                }
                c.addPath(path); c.setStrokeColor(rgb(0.3, 0.34, 0.38, 0.16)); c.setLineWidth(w + 1); c.strokePath()
                c.addPath(path); c.setStrokeColor(rgb(0.92, 0.95, 0.98, 0.35)); c.setLineWidth(w * 0.45); c.strokePath()
            }
        }
    }

    /// Linen curtain with soft vertical folds.
    static func curtain() -> CGImage {
        make(512, 64) { c in
            for x in 0..<512 {
                let f = CGFloat(x) / 512
                let fold = 0.5 + 0.5 * sin(f * .pi * 2 * 7) * 0.8 + 0.2 * sin(f * .pi * 2 * 17 + 1)
                let v = 0.5 + 0.22 * fold
                c.setFillColor(rgb(v * 0.98, v * 0.93, v * 0.85))
                c.fill(CGRect(x: CGFloat(x), y: 0, width: 1, height: 64))
            }
        }
    }

    /// Cool daylight environment for image-based lighting, brightest toward the window.
    static func environmentRainy() -> CGImage {
        make(1024, 512) { c in
            let cs = CGColorSpaceCreateDeviceRGB()
            let g = CGGradient(colorsSpace: cs, colors: [rgb(0.08, 0.08, 0.09), rgb(0.16, 0.17, 0.19), rgb(0.05, 0.05, 0.06)] as CFArray,
                               locations: [0, 0.5, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: 512), end: CGPoint(x: 0, y: 0), options: [])
            let win = CGGradient(colorsSpace: cs, colors: [rgb(0.75, 0.8, 0.88, 1), rgb(0.6, 0.66, 0.75, 0.4), rgb(0.5, 0.55, 0.65, 0)] as CFArray,
                                 locations: [0, 0.4, 1])!
            c.drawRadialGradient(win, startCenter: CGPoint(x: 380, y: 280), startRadius: 0, endCenter: CGPoint(x: 380, y: 280), endRadius: 240, options: [])
        }
    }

    // MARK: Photo scenes

    /// Opaque disc on transparent: masks a square image to a round label.
    static func discMask() -> CGImage {
        make(512, 512) { c in
            c.clear(CGRect(x: 0, y: 0, width: 512, height: 512))
            c.setFillColor(rgb(1, 1, 1)); c.fillEllipse(in: CGRect(x: 2, y: 2, width: 508, height: 508))
        }
    }

    /// Fixed lighting over the spinning label: a soft sheen top-left, a darker rim and a warm tint,
    /// so the new label sits in the photo's sunlight instead of looking pasted on.
    static func labelShade() -> CGImage {
        make(512, 512) { c in
            let S: CGFloat = 512, cs = CGColorSpaceCreateDeviceRGB()
            c.clear(CGRect(x: 0, y: 0, width: S, height: S))
            c.addEllipse(in: CGRect(x: 2, y: 2, width: S - 4, height: S - 4)); c.clip()
            c.setFillColor(rgb(1, 0.8, 0.55, 0.05)); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
            let sheen = CGGradient(colorsSpace: cs, colors: [rgb(1, 0.97, 0.9, 0.14), rgb(1, 0.95, 0.85, 0)] as CFArray, locations: [0, 1])!
            c.drawRadialGradient(sheen, startCenter: CGPoint(x: S * 0.35, y: S * 0.68), startRadius: 0,
                                 endCenter: CGPoint(x: S * 0.35, y: S * 0.68), endRadius: S * 0.55, options: [])
            let rim = CGGradient(colorsSpace: cs, colors: [rgb(0, 0, 0, 0), rgb(0.08, 0.04, 0, 0.35)] as CFArray, locations: [0.86, 1])!
            c.drawRadialGradient(rim, startCenter: CGPoint(x: S / 2, y: S / 2), startRadius: 0,
                                 endCenter: CGPoint(x: S / 2, y: S / 2), endRadius: S / 2, options: [])
        }
    }

    /// The spindle pin seen from the photo's angle: a small metal capsule.
    static func spindlePin() -> CGImage {
        make(32, 80) { c in
            c.clear(CGRect(x: 0, y: 0, width: 32, height: 80))
            let path = CGPath(roundedRect: CGRect(x: 6, y: 4, width: 20, height: 72), cornerWidth: 10, cornerHeight: 10, transform: nil)
            c.addPath(path); c.clip()
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [rgb(0.35, 0.33, 0.3), rgb(0.97, 0.95, 0.9), rgb(0.6, 0.57, 0.52), rgb(0.25, 0.23, 0.2)] as CFArray,
                               locations: [0, 0.35, 0.6, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 6, y: 0), end: CGPoint(x: 26, y: 0), options: [])
        }
    }

    /// A short amber pointer from the centre to the 12 o'clock edge (rotated by the texture transform).
    static func knobPointer() -> CGImage {
        make(256, 256) { c in
            c.clear(CGRect(x: 0, y: 0, width: 256, height: 256))
            c.setLineCap(.round)
            c.setStrokeColor(rgb(1, 0.72, 0.4)); c.setLineWidth(20)
            c.move(to: CGPoint(x: 128, y: 170)); c.addLine(to: CGPoint(x: 128, y: 230)); c.strokePath()
        }
    }

    /// Light falloff across the sleeve (sunlit top-left, a little shade bottom-right), used as a multiply map.
    static func sleeveLight() -> CGImage {
        make(256, 256) { c in
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [rgb(1, 0.98, 0.94), rgb(0.93, 0.9, 0.86), rgb(0.8, 0.77, 0.74)] as CFArray, locations: [0, 0.55, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: 256), end: CGPoint(x: 256, y: 0), options: [])
        }
    }

    private static func speckle(_ c: CGContext, _ S: CGFloat, _ rng: inout SeededRNG, count: Int, alpha: CGFloat) {
        for _ in 0..<count {
            let p = CGPoint(x: .random(in: 0...S, using: &rng), y: .random(in: 0...S, using: &rng))
            c.setFillColor(Bool.random(using: &rng) ? rgb(0, 0, 0, alpha) : rgb(1, 1, 1, alpha * 0.6))
            c.fill(CGRect(x: p.x, y: p.y, width: 1.5, height: 1.5))
        }
    }
}
