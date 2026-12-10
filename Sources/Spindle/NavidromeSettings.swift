import AppKit
import Observation
import SwiftUI

@Observable @MainActor
final class NavidromeForm {
    var serverURL: String
    var username: String
    var password: String
    var message: String?
    var ok = false
    var busy = false

    init() {
        let c = NavidromeConfig.load()
        serverURL = c.serverURL; username = c.username; password = c.password
    }

    var config: NavidromeConfig { NavidromeConfig(serverURL: serverURL, username: username, password: password) }
}

struct NavidromeSettingsView: View {
    @Bindable var form: NavidromeForm
    let onSave: () -> Void
    /// Inside the settings window: no padding or fixed width of its own.
    var embedded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect Spindle to your Navidrome server to show what you're playing in its web player (or any Subsonic app).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Server", text: $form.serverURL, prompt: Text("https://music.example.com"))
                TextField("Username", text: $form.username)
                SecureField("Password", text: $form.password)
            }
            if let m = form.message {
                Label(m, systemImage: form.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(form.ok ? .green : .orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Disconnect") {
                    form.serverURL = ""; form.username = ""; form.password = ""
                    form.config.save(); form.message = nil
                    onSave()
                }
                Spacer()
                if form.busy { ProgressView().controlSize(.small) }
                Button("Test & Save") { test() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.config.isComplete || form.busy)
            }
        }
        .padding(embedded ? 0 : 20)
        .frame(width: embedded ? nil : 420)
    }

    private func test() {
        form.busy = true
        form.message = nil
        let config = form.config
        Task {
            do {
                try await NavidromeClient(config: config).ping()
                config.save()
                form.ok = true
                form.message = "Connected. Play something in Navidrome and it'll show up within a few seconds."
                onSave()
            } catch {
                form.ok = false
                form.message = error.localizedDescription
            }
            form.busy = false
        }
    }
}
