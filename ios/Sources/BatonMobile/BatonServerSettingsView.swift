import BatonPlaybackKit
import SwiftUI

/// Settings → Baton server: the address and token that books made on the server, your place in
/// a book, shared settings, files for your Mac, the device link, recaps and the music friend's
/// "Baton server" route all use (specs/self-hosted-services-gating.md, Lane B).
///
/// It used to live inside Music Friend, shown only when the friend's route was "Baton server", so
/// someone who wanted books but not the friend had to choose a friend route to find it. Now it is
/// its own row under Music server, and the friend's route reads these same two fields.
struct BatonServerSettingsView: View {
    @Bindable var config: AgentConfig
    let model: MobileModel

    @State private var status: ServiceStatus = .unknown
    @State private var secretsUnlocked = false

    var body: some View {
        Form {
            Section {
                TextField("https://baton.home.example", text: $config.gatewayURL)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("baton-server-address")
                    .onChange(of: config.gatewayURL) { status = .unknown }
                if secretsUnlocked {
                    SecureField("Baton server token", text: $config.gatewayToken)
                        .onChange(of: config.gatewayToken) { status = .unknown }
                } else {
                    LockedSecretRow(label: "Baton server token", isSet: !config.gatewayToken.isEmpty) {
                        secretsUnlocked = await BiometricGate.authenticate(reason: "Unlock your Baton server token")
                    }
                }
            } footer: {
                Text("The address and token from your Baton server's setup. Give just the host and port, such as http://192.0.2.10:8788. Books made on the server, your place in a book, shared settings and files for your Mac use these two fields, and so does the music friend when it answers from your Baton server.")
            }

            Section {
                ServiceStatusRow(status: status) { Task { await test() } }
                Button("Test") { Task { await test() } }
                    .disabled(status == .checking || !Self.isFilledIn(config))
                    .accessibilityIdentifier("baton-server-test")
            } footer: {
                Text("Asks your Baton server for the settings it keeps for your devices. Nothing is changed.")
            }
        }
        .navigationTitle("Baton Server")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Both fields hold something. Whether they work is only what Test finds out.
    static func isFilledIn(_ config: AgentConfig) -> Bool {
        !config.gatewayURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !config.gatewayToken.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The row's one-word state in Settings: "Not set up" until both fields are filled in.
    static func summary(_ config: AgentConfig) -> String {
        isFilledIn(config) ? (URL(string: config.gatewayURL.trimmingCharacters(in: .whitespaces))?.host ?? "Set") : "Not set up"
    }

    /// One read-only request, so a green row means the server answered just now (rule 5).
    private func test() async {
        guard Self.isFilledIn(config) else {
            status = .notConfigured("Enter the address and the token first.")
            return
        }
        guard let gateway = model.bearerGateway() else {
            status = .refused("Baton sends the token over the internet only to an https:// address.")
            return
        }
        status = .checking
        switch await model.preferenceSync.check(gatewayURL: gateway.url, token: gateway.token) {
        case .ok: status = .ok(detail: "Your Baton server answered.")
        case .rejected: status = .refused("Your Baton server didn't accept this token.")
        case let .failed(why): status = .unreachable(why)
        }
    }
}
