import AppKit

/// Talks to the Navidrome web player inside Safari or Chrome by running JavaScript in its tab.
/// Gives the real play/pause state and position, and clicks the player's own buttons.
///
/// Requires, once per browser:
/// - Safari: Settings › Advanced › "Show features for web developers", then
///   Develop › Developer Settings… › "Allow JavaScript from Apple Events".
/// - Chrome: View › Developer › "Allow JavaScript from Apple Events".
@MainActor
final class BrowserBridge {
    enum Browser: String, CaseIterable {
        case safari = "com.apple.Safari"
        case chrome = "com.google.Chrome"
        var name: String { self == .safari ? "Safari" : "Chrome" }
    }

    struct PlayerState { var paused: Bool; var time: Double; var duration: Double }

    enum Problem: Equatable {
        case javaScriptDisabled(Browser)
        case notAuthorized(Browser)
    }

    enum Action: String {
        case playPause = ".play-btn"
        case next = ".next-audio"
        case previous = ".prev-audio"
    }

    private let host: String
    private var lastLog = ""
    private func log(_ m: String) {
        guard m != lastLog else { return } // only log changes, polling runs every second
        lastLog = m
        NSLog("Spindle[browser]: %@", m)
    }
    private var scripts: [String: NSAppleScript] = [:]
    private(set) var problem: Problem?
    /// The browser where the Navidrome tab was last found.
    private(set) var activeBrowser: Browser?

    init?(serverURL: String) {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.lowercased().hasPrefix("http") { s = "http://" + s }
        guard let u = URL(string: s), let h = u.host else { return nil }
        host = u.port.map { "\(h):\($0)" } ?? h
    }

    // MARK: Public

    /// Real player state from the page, or nil if no Navidrome tab could be read.
    func state() -> PlayerState? {
        let js = "(function(){var a=document.querySelector('audio.music-player-audio')||document.querySelector('audio');if(!a||!a.src)return '';return JSON.stringify({p:a.paused,t:a.currentTime,d:a.duration||0})})()"
        guard let out = run(js), let data = out.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return PlayerState(paused: o["p"] as? Bool ?? true,
                           time: (o["t"] as? NSNumber)?.doubleValue ?? 0,
                           duration: (o["d"] as? NSNumber)?.doubleValue ?? 0)
    }

    /// Clicks the web player's button. Returns false if it couldn't reach the page.
    func perform(_ action: Action) -> Bool {
        // Play/pause: drive the <audio> element directly (the player UI follows its events).
        // Next/previous: click the player's own button, picking the visible one (the page
        // contains more than one player layout).
        let clickVisible = "var b=Array.prototype.slice.call(document.querySelectorAll('\(action.rawValue)')).filter(function(e){return e.offsetParent!==null})[0];if(b){b.click();return 'ok'}"
        var js = "(function(){"
        if action == .playPause {
            js += "var a=document.querySelector('audio.music-player-audio')||document.querySelector('audio');if(a&&a.src){if(a.paused){a.play()}else{a.pause()};return 'ok'}"
        }
        js += clickVisible + "return 'missing'})()"
        return run(js) == "ok"
    }

    // MARK: AppleScript

    private func run(_ js: String) -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        // Try the browser that worked last time first.
        let order = activeBrowser.map { [$0] + Browser.allCases.filter { $0 != activeBrowser } } ?? Browser.allCases
        var sawProblem: Problem?
        let candidates = order.filter { running.contains($0.rawValue) }
        if candidates.isEmpty { log("no supported browser running (host \(host))") }
        for b in candidates {
            switch execute(js, in: b) {
            case .success(let out):
                if out == "NOTAB" { log("\(b.name): no tab with \(host)"); continue }
                log("\(b.name): connected")
                activeBrowser = b
                problem = nil
                return out
            case .failure(let p):
                log("\(b.name): problem \(p)")
                sawProblem = sawProblem ?? p
            }
        }
        problem = sawProblem
        return nil
    }

    private enum Outcome { case success(String), failure(Problem) }

    private func execute(_ js: String, in b: Browser) -> Outcome {
        let key = b.rawValue + js
        let script: NSAppleScript
        if let s = scripts[key] {
            script = s
        } else {
            guard let s = NSAppleScript(source: source(js, b)) else { return .success("NOTAB") }
            var err: NSDictionary?
            guard s.compileAndReturnError(&err) else {
                NSLog("Spindle: browser script compile failed: \(String(describing: err))")
                return .success("NOTAB")
            }
            scripts[key] = s
            script = s
        }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            let code = err[NSAppleScript.errorNumber] as? Int
            let msg = err[NSAppleScript.errorMessage] as? String ?? ""
            if code == -1743 { return .failure(.notAuthorized(b)) }
            if msg.localizedCaseInsensitiveContains("JavaScript") || code == 8 || code == 12 {
                return .failure(.javaScriptDisabled(b))
            }
            log("\(b.name) script failed: \(err)")
            return .success("NOTAB")
        }
        return .success(out.stringValue ?? "")
    }

    private func source(_ js: String, _ b: Browser) -> String {
        let escapedJS = js.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let run = b == .safari ? "do JavaScript \"\(escapedJS)\" in found" : "execute found javascript \"\(escapedJS)\""
        return """
        set found to missing value
        tell application id "\(b.rawValue)"
            repeat with w in windows
                try
                    repeat with t in tabs of w
                        if (URL of t) contains "\(host)" then
                            set found to t
                            exit repeat
                        end if
                    end repeat
                end try
                if found is not missing value then exit repeat
            end repeat
            if found is missing value then return "NOTAB"
            set r to \(run)
            if r is missing value then return ""
            return r as text
        end tell
        """
    }
}
