import AppKit

/// A photo of a real turntable that Spindle brings to life: the record label spins with the
/// current album art, the album sleeve shows the current cover, and parts of the photo are clickable.
/// All positions are in the photo's own pixels (origin top-left, y down).
struct PhotoSceneSpec: Codable, Hashable {
    struct Point: Codable, Hashable { var x: Double; var y: Double }
    struct Ellipse: Codable, Hashable {
        var cx: Double, cy: Double, rx: Double, ry: Double
        func contains(_ p: Point, margin: Double = 1) -> Bool {
            let dx = (p.x - cx) / (rx * margin), dy = (p.y - cy) / (ry * margin)
            return dx * dx + dy * dy <= 1
        }
    }

    var name: String
    /// Image file name, next to scene.json.
    var image: String
    /// Top surface of the record (click = play/pause).
    var record: Ellipse
    /// The record's centre label (replaced by the spinning album art).
    var label: Ellipse
    /// The spindle pin, drawn over the label so it doesn't spin.
    var spindle: Point
    /// Top face of a knob on the turntable (click/drag/scroll = volume); gets a turning pointer.
    var knob: Ellipse?
    /// Lit volume scale drawn on the deck around the knob (the knob is redrawn on top of it).
    var volumeRing: Ellipse?
    /// Previous / play-pause / next buttons drawn onto the turntable.
    var buttons: [Ellipse]?
    /// Album sleeve corners: top-left, top-right, bottom-right, bottom-left (click = next track).
    var sleeve: [Point]?
}

enum PhotoScenes {
    /// ~/Library/Application Support/Spindle/Photo Scenes/<name>/scene.json + image
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spindle/Photo Scenes", isDirectory: true)
    }

    struct Entry: Hashable {
        var id: String // folder name
        var spec: PhotoSceneSpec
        var imageURL: URL
    }

    static func all() -> [Entry] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap(load)
    }

    static func load(id: String) -> Entry? { load(folder.appendingPathComponent(id, isDirectory: true)) }

    private static func load(_ dir: URL) -> Entry? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("scene.json")),
              let spec = try? JSONDecoder().decode(PhotoSceneSpec.self, from: data) else { return nil }
        let img = dir.appendingPathComponent(spec.image)
        guard FileManager.default.fileExists(atPath: img.path) else { return nil }
        return Entry(id: dir.lastPathComponent, spec: spec, imageURL: img)
    }
}

/// Maps the unit square (s, t ∈ 0…1, t down) onto a quadrilateral: a perspective (projective) warp.
struct Homography {
    private let a, b, c, d, e, f, g, h: Double

    /// Corners: (0,0) → p[0], (1,0) → p[1], (1,1) → p[2], (0,1) → p[3].
    init(_ p: [PhotoSceneSpec.Point]) {
        let (x0, y0, x1, y1, x2, y2, x3, y3) = (p[0].x, p[0].y, p[1].x, p[1].y, p[2].x, p[2].y, p[3].x, p[3].y)
        let dx1 = x1 - x2, dx2 = x3 - x2, dx3 = x0 - x1 + x2 - x3
        let dy1 = y1 - y2, dy2 = y3 - y2, dy3 = y0 - y1 + y2 - y3
        let den = dx1 * dy2 - dx2 * dy1
        g = abs(den) < 1e-12 ? 0 : (dx3 * dy2 - dx2 * dy3) / den
        h = abs(den) < 1e-12 ? 0 : (dx1 * dy3 - dx3 * dy1) / den
        a = x1 - x0 + g * x1; b = x3 - x0 + h * x3; c = x0
        d = y1 - y0 + g * y1; e = y3 - y0 + h * y3; f = y0
    }

    func map(_ s: Double, _ t: Double) -> PhotoSceneSpec.Point {
        let w = g * s + h * t + 1
        return .init(x: (a * s + b * t + c) / w, y: (d * s + e * t + f) / w)
    }

    /// Whether a point lies inside the quad (it's convex, so check the four edge sides).
    static func contains(_ q: [PhotoSceneSpec.Point], _ p: PhotoSceneSpec.Point) -> Bool {
        var sign = 0.0
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4]
            let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
            if cross != 0 {
                if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
            }
        }
        return true
    }
}
