import CoreLocation
import Foundation

/// Knows whether it's raining where the Mac is, for "Match Real Weather".
/// Location comes from Core Location (macOS asks once); it's rounded to ~1 km before being sent to
/// Open-Meteo (free, no account), and checked every 15 minutes.
@Observable @MainActor
final class WeatherWatcher: NSObject, CLLocationManagerDelegate {
    /// nil until the first successful check.
    private(set) var isRaining: Bool?
    /// Short status for the menu.
    private(set) var status = "Off"

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var coordinate: CLLocationCoordinate2D?
    @ObservationIgnored private var running = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func setEnabled(_ on: Bool) {
        guard on != running else { return }
        running = on
        if on {
            status = "Finding your location…"
            if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
            locate()
            timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.locate() }
            }
        } else {
            timer?.invalidate(); timer = nil
            isRaining = nil
            status = "Off"
        }
    }

    private func locate() {
        switch manager.authorizationStatus {
        case .denied, .restricted:
            status = "Location access is off (System Settings › Privacy › Location Services)"
        case .notDetermined:
            break // waiting for the prompt
        default:
            manager.requestLocation()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        MainActor.assumeIsolated { if running { locate() } }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate else { return }
        MainActor.assumeIsolated {
            coordinate = c
            Task { await fetch(c) }
        }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            if let c = coordinate { Task { await fetch(c) } } // use the last known place
            else if running { status = "Couldn't find your location" }
        }
    }

    private func fetch(_ c: CLLocationCoordinate2D) async {
        guard running else { return }
        let lat = String(format: "%.2f", c.latitude), lon = String(format: "%.2f", c.longitude)
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=weather_code,precipitation") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let r = try JSONDecoder().decode(Response.self, from: data)
            guard running else { return }
            let wet = Self.isWet(code: r.current.weather_code, precipitation: r.current.precipitation ?? 0)
            isRaining = wet
            status = wet ? "Raining outside" : "Dry outside"
        } catch {
            if running { status = "Couldn't reach the weather service" }
        }
    }

    /// WMO weather codes: drizzle 51–57, rain 61–67, snow 71–77, showers 80–86, thunderstorm 95–99.
    static func isWet(code: Int, precipitation: Double) -> Bool {
        if precipitation >= 0.1 { return true }
        return (51...67).contains(code) || (71...77).contains(code) || (80...86).contains(code) || (95...99).contains(code)
    }

    private struct Response: Decodable {
        struct Current: Decodable { let weather_code: Int; let precipitation: Double? }
        let current: Current
    }
}
