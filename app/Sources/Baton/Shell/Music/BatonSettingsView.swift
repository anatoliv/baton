import AppKit
import SwiftUI
import UniformTypeIdentifiers
import BatonPlaybackKit
import BatonSubsonicKit

/// Baton's unified Settings window. A chromeless sidebar + detail layout matching
/// Tonebox's Settings design: a top spacer row reserves space for the traffic
/// lights, a `List(selection:)` sidebar of categories, and a `Form`-based detail
/// pane per category. Consolidates the previously-scattered Servers, Equalizer,
/// and playback preferences (which had no home before) into one place.
///
/// Opened via `openWindow(id:)` on ⌘,; ⌥⌘E deep-links to the Equalizer pane by
/// writing `selectionKey` before opening (see `BatonAppCommands`).
struct BatonSettingsView: View {
    /// Scene identifier used by `BatonApp`'s `Window(...)` scene and by
    /// `openWindow(id:)` callsites. Single source of truth.
    static let windowID = "baton-settings-main"

    /// The `@AppStorage` key the selected pane persists to. Exposed so deep-link
    /// callsites (⌥⌘E → Equalizer) can pre-select a pane before opening.
    static let selectionKey = "baton.settings.selectedCategory"

    @AppStorage(Self.selectionKey) private var selection: BatonSettingsCategory = .servers

    private let sidebarWidth: CGFloat = 220

    var body: some View {
        VStack(spacing: 0) {
            // Spacer row reserves 44pt for the AppKit traffic lights to render
            // into (the window accessor nudges them here for the hidden-title look).
            Color.clear.frame(height: 44)
            HStack(spacing: 0) {
                sidebar
                    .frame(width: sidebarWidth)
                Divider()
                detailPane
            }
        }
        // maxWidth/maxHeight .infinity so the content grows when the user drags a
        // window edge — without these the frame collapses to intrinsic size and
        // resizes are silently rejected.
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .background(BatonSettingsWindowAccessor())
    }

    private var sidebar: some View {
        List(selection: $selection) {
            ForEach(BatonSettingsCategory.allCases) { category in
                Label(category.label, systemImage: category.symbol)
                    .tag(category)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    private var detailPane: some View {
        content
            .frame(minWidth: 400, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var content: some View {
        switch selection {
        case .servers:
            BatonServersPane()
        case .playback:
            BatonPlaybackPane()
        case .equalizer:
            BatonEqualizerPane()
        case .actions:
            BatonActionsPane()
        case .speech:
            BatonSpeechPane()
        case .storage:
            BatonStoragePane()
        case .agents:
            BatonAgentsPane()
        case .remote:
            BatonRemotePane()
        case .friendLog:
            MacFriendLogView()
        case .about:
            BatonAboutPane()
        }
    }
}

/// The Settings categories, in sidebar order.
enum BatonSettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case servers
    case playback
    case equalizer
    case actions
    case speech
    case storage
    case agents
    case remote
    case friendLog
    case about

    var id: Self { self }

    var label: String {
        switch self {
        case .servers: "Music Servers"
        case .playback: "Playback"
        case .equalizer: "Equalizer"
        case .actions: "Actions"
        case .speech: "Speech"
        case .storage: "Storage"
        case .agents: "Agents"
        case .remote: "Remote"
        case .friendLog: "Friend Log"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .servers: "server.rack"
        case .playback: "play.circle"
        case .equalizer: "slider.horizontal.3"
        case .actions: "bolt.horizontal.circle"
        case .speech: "waveform"
        case .storage: "internaldrive"
        case .agents: "sparkles"
        case .remote: "antenna.radiowaves.left.and.right"
        case .friendLog: "list.bullet.rectangle"
        case .about: "info.circle"
        }
    }
}

// MARK: - Servers pane

/// The multi-server manager, rebuilt as a grouped `Form` so it matches the rest of
/// Settings (the old `BatonServerListView` was a self-framed sheet with its own
/// padding and a "Done" button — out of place here). Drives the same
/// `NavidromeConfig` multi-server API and reuses `BatonServerEditSheet` for the
/// add/edit + verify + refresh flow.
private struct BatonServersPane: View {
    @Environment(MusicModel.self) private var model

    @State private var servers: [NavidromeServerEntry] = NavidromeConfig.servers()
    @State private var activeID: UUID? = NavidromeConfig.activeServerID()
    @State private var editing: EditTarget?
    @State private var pendingDelete: NavidromeServerEntry?

    /// Whether each server is actually answering. Keyed by id rather than kept on the entry,
    /// because it is not a property of the saved server — it is the result of a request that
    /// just happened, and it goes stale the moment anything changes.
    @State private var statuses: [UUID: ServiceStatus] = [:]

    /// Set when the Keychain refused to answer, so the pane can say so instead of drawing a
    /// list of servers whose passwords look absent. Re-checked on appear, since a lock can be
    /// cleared (or arrive) while the window is open.
    @State private var keychainFailure: Int32?

    /// Which server the edit sheet is editing — `.new` to add, `.existing` to edit.
    private enum EditTarget: Identifiable {
        case new
        case existing(NavidromeServerEntry)
        var id: String {
            switch self {
            case .new: return "new"
            case let .existing(entry): return entry.id.uuidString
            }
        }
    }

    var body: some View {
        Form {
            if let keychainFailure {
                Section {
                    KeychainLockedBanner(status: keychainFailure)
                }
            }
            Section("Music servers") {
                if servers.isEmpty {
                    Text("No music servers yet. Add one to start listening.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(servers) { server in
                        row(for: server)
                    }
                }
                // Two servers, two names, and a way to the page that explains both.
                HStack(alignment: .firstTextBaseline) {
                    Text("Your music server holds your library: Navidrome or any Subsonic-compatible server. The active one (checkmark) is the one you're browsing and playing. Your Baton server, which makes books and keeps your devices in step, is set up under Remote.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    HelpTopicButton(topicSlug: HelpGuide.twoServersTopic, label: "About the two servers")
                }
            }

            Section {
                Button {
                    editing = .new
                } label: {
                    Label("Add Music Server…", systemImage: "plus")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            reload()
            // The list used to show an address, a username and a checkmark that meant
            // "active" — nothing on the screen said whether any of it worked. That is the
            // question people open this pane with, so it is asked without being asked for.
            checkAll()
        }
        .sheet(item: $editing) { target in
            switch target {
            case .new:
                BatonServerEditSheet(existing: nil) { reload() }
            case let .existing(entry):
                BatonServerEditSheet(existing: entry) { reload() }
            }
        }
        .confirmationDialog(
            "Remove this music server?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { server in
            Button("Remove \(server.displayName)", role: .destructive) {
                remove(server)
            }
            Button("Cancel", role: .cancel) {}
        } message: { server in
            Text("Baton will forget \(server.displayName) and its saved password.")
        }
    }

    @ViewBuilder
    private func row(for server: NavidromeServerEntry) -> some View {
        let isActive = server.id == activeID
        HStack(spacing: 10) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .accessibilityLabel(isActive ? "Active" : "Inactive")
            VStack(alignment: .leading, spacing: 2) {
                Text(server.displayName).font(.body.weight(isActive ? .semibold : .regular))
                Text(subtitle(for: server)).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            ServiceStatusBadge(status: statuses[server.id] ?? .unknown)
            Menu {
                if !isActive {
                    Button("Make Active") { switchTo(server) }
                }
                Button("Check Connection") { Task { await check(server) } }
                Button("Edit…") { editing = .existing(server) }
                Divider()
                Button("Remove…", role: .destructive) { pendingDelete = server }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden) // show just the ⋯ — the borderless style adds a redundant chevron otherwise
            .fixedSize()
            .accessibilityLabel("Server actions")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !isActive { switchTo(server) }
        }
    }

    private func subtitle(for server: NavidromeServerEntry) -> String {
        let host = URL(string: server.urlString)?.host ?? server.urlString
        let who = server.authMode == .apiKey || server.username.isEmpty
            ? host
            : "\(server.username) · \(host)"
        // A refusal and an unreachable host need different things from you, and a tooltip is
        // not where someone will find that out. `.ok` says nothing extra: the tick said it.
        switch statuses[server.id] {
        case let .refused(why), let .unreachable(why): return "\(who): \(why)"
        default: return who
        }
    }

    // MARK: Actions

    private func reload() {
        servers = NavidromeConfig.servers()
        // Asked account-independently: a lock takes out every secret at once, including on a
        // device that has no servers saved yet.
        keychainFailure = NavidromeKeychain.storeReadFailure()
        activeID = NavidromeConfig.activeServerID()
    }

    /// One request per saved server, run together rather than in turn: a host that is down
    /// takes the full timeout, and three of those in sequence is most of a minute of a pane
    /// that looks stuck.
    private func checkAll() {
        for server in servers { Task { await check(server) } }
    }

    private func check(_ server: NavidromeServerEntry) async {
        statuses[server.id] = .checking
        let secret = NavidromeKeychain.secret(account: NavidromeConfig.keychainAccount(for: server.id)) ?? ""
        statuses[server.id] = await ServiceStatus.probing {
            let info = try await NavidromeConfig.verify(
                urlString: server.urlString,
                username: server.username,
                secret: secret,
                authMode: server.authMode
            )
            // Only claimed when the server actually advertised extensions, since that is the
            // one thing the ping proves beyond "it answered".
            return .ok(detail: info.extensions.isEmpty ? nil : "OpenSubsonic extensions available")
        }
    }

    private func switchTo(_ server: NavidromeServerEntry) {
        Task {
            await model.selectServer(id: server.id)
            activeID = NavidromeConfig.activeServerID()
        }
    }

    private func remove(_ server: NavidromeServerEntry) {
        let wasActive = server.id == activeID
        NavidromeConfig.removeServer(id: server.id)
        reload()
        pendingDelete = nil
        // If the active server changed (or is now gone), clear the removed server's queue +
        // caches and re-point the library at whatever is now active.
        if wasActive {
            model.handleActiveServerChanged()
            Task { await model.musicLibrary.loadAlbums() }
        }
    }
}

// MARK: - Agents pane

/// Settings → Agents: makes the MCP control surface discoverable. Shows whether an AI agent can
/// reach Baton right now (read live from the server's `mcp.json` discovery file), the connection
/// URL + bearer token (copyable), the fast-path socket, and where agents look for all of it — so
/// the "AI can control your music" story isn't invisible.
private struct BatonAgentsPane: View {
    @State private var info: AgentAccessInfo?
    @State private var revealToken = false
    /// The live server, when this window is hosted by the running app (nil in previews and in a
    /// test host). The Port field and the moved-port notice read it directly rather than the
    /// discovery file, because the notice is not in the file.
    @Environment(BatonMCPServer.self) private var server: BatonMCPServer?
    /// The port the user asked for. The server writes the bound port back into this key when
    /// the two differ, so the field always shows the live value.
    @AppStorage(BatonMCPConstants.preferredPortDefaultsKey)
    private var preferredPort = Int(BatonMCPConstants.defaultPort)
    /// What the field shows while being edited. Committed on Return or focus loss, not per
    /// keystroke, so typing "87" on the way to "8790" never restarts the server on port 87.
    @State private var portText = ""
    @State private var portError: String?
    @FocusState private var portFieldFocused: Bool

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    /// Parse the field, persist it and move the server. An out-of-range entry is refused with a
    /// caption and the field snaps back to the stored port.
    private func commitPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        guard let value = UInt16(trimmed), BatonMCPConstants.validPortRange.contains(value) else {
            portError = "Enter a port between \(BatonMCPConstants.validPortRange.lowerBound) and \(BatonMCPConstants.validPortRange.upperBound)."
            portText = String(preferredPort)
            return
        }
        portError = nil
        // Already stored and already bound: nothing to do. (Re-submitting the stored port while
        // the server sits on a different one is a retry, and goes through.)
        if value == UInt16(preferredPort), value == server?.boundPort { return }
        preferredPort = Int(value)
        guard let server else { return }
        Task { @MainActor in
            await server.apply(preferredPort: value)
            info = AgentAccessInfo.loadCurrent()
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 30)).foregroundStyle(.tint).frame(width: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Agent control").font(.title3.bold())
                        Text("Baton hosts a local MCP server so AI agents can play, queue, and read your music, and duck it while they speak.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }

            if let info {
                Section("Connection") {
                    LabeledContent("Status") {
                        Label("Running", systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon)
                    }
                    LabeledContent("Endpoint") {
                        HStack {
                            Text(info.url).font(.callout.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            Button { copy(info.url) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
                                .help("Copy endpoint")
                                .accessibilityLabel("Copy endpoint")
                        }
                    }
                    LabeledContent("Token") {
                        HStack {
                            Text(revealToken ? info.token : AgentAccessInfo.maskedToken)
                                .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Button { revealToken.toggle() } label: { Image(systemName: revealToken ? "eye.slash" : "eye") }.buttonStyle(.borderless)
                                .help(revealToken ? "Hide token" : "Show token")
                                .accessibilityLabel(revealToken ? "Hide token" : "Show token")
                            Button { copy(info.token) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
                                .help("Copy token")
                                .accessibilityLabel("Copy token")
                        }
                    }
                    if let socket = info.unixSocket {
                        LabeledContent("Fast-path socket") {
                            Text(socket).font(.callout.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                Text("The token grants full remote control of playback. Keep it private; anything with it (and loopback access) can drive Baton. It regenerates if you delete it from the Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Section("Connection") {
                    LabeledContent("Status") {
                        Label("Not running yet", systemImage: "circle").foregroundStyle(Color.warningTint).labelStyle(.titleAndIcon)
                    }
                    Text("The MCP server starts with the main window. If it never appears here, another Baton instance may already own the endpoint.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            Section("Port") {
                LabeledContent("Port") {
                    TextField("Port", text: $portText, prompt: Text(String(BatonMCPConstants.defaultPort)))
                        .labelsHidden()
                        .font(.callout.monospaced())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                        .focused($portFieldFocused)
                        .onSubmit(commitPort)
                        .accessibilityLabel("MCP port")
                }
                LabeledContent("Listening on") {
                    if let bound = server?.boundPort ?? info?.port {
                        Text(AgentAccessInfo.endpointURL(port: bound))
                            .font(.callout.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Not running").foregroundStyle(.secondary)
                    }
                }
                if let notice = server?.portNotice {
                    Label(notice.message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.warningTint)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("mcp-port-notice")
                }
                if let portError {
                    Text(portError).font(.callout).foregroundStyle(Color.warningTint)
                }
                Text("Baton starts on this port. If something else already has it, Baton takes the next free port, shows it here and in mcp.json, and lets you know. Changing the port restarts the server.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Discovery") {
                if let dir = AgentAccessInfo.discoveryDirectory {
                    LabeledContent("Agents look in") {
                        Text(dir.appendingPathComponent("mcp.json").path)
                            .font(.callout.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    }
                }
                Text("An MCP client (Claude Desktop, an agent SDK, or Tonebox) reads this file to find the endpoint and token on its own, so there is nothing to set up by hand.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let info {
                Section("Client configuration") {
                    // Masked by the same eye toggle as the Token row above. Copy still copies
                    // the real token, because that is what the button is for; what the screen
                    // shows is the part a screenshot or a screen-share gives away.
                    Text(info.clientConfigSnippet(revealingToken: revealToken))
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy configuration") { copy(info.clientConfigSnippet(revealingToken: true)) }
                    Text("Paste into a client that speaks MCP Streamable HTTP (e.g. an agent SDK, or an `mcpServers` config). The bearer token authorizes every request. Keep it private.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            // What document features may send to a cloud model (M4.6).
            CloudModelConsentSection()
        }
        .formStyle(.grouped)
        .onAppear {
            info = AgentAccessInfo.loadCurrent()
            portText = String(preferredPort)
        }
        // The server writes the bound port back into the setting when it moves; mirror it into
        // the field unless the user is mid-edit. This is display only: nothing here applies the
        // port back to the server, which is what keeps the persist-back from looping.
        .onChange(of: preferredPort) { _, stored in
            if !portFieldFocused { portText = String(stored) }
        }
        .onChange(of: portFieldFocused) { _, focused in
            if !focused { commitPort() }
        }
        .onChange(of: server?.boundPort) { _, _ in info = AgentAccessInfo.loadCurrent() }
    }

}

// MARK: - About pane

/// A grouped-`Form` About pane matching the rest of Settings. The standalone About
/// *window* (⌘-menu → About Baton) still uses `BatonAboutView`; this is the
/// consistent in-Settings presentation of the same facts.
private struct BatonAboutPane: View {
    /// Follow System unless the user has saved an appearance choice.
    @AppStorage(AppearanceSetting.key) private var appearanceRaw = AppearanceSetting.defaultValue.rawValue
    @AppStorage(LRCLIBLyrics.enabledKey) private var lrclibEnabled = false

    /// Opt-in remote crash & error reporting. Off by default. See CrashReporting.
    @AppStorage(CrashReporting.enabledKey) private var crashUploadEnabled = false
    /// Whether the reporter actually came up, re-read after each toggle.
    @State private var crashStatus = CrashReporting.currentStatus

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "music.note")
                        .font(.system(size: 34, weight: .regular))
                        .foregroundStyle(.tint)
                        .frame(width: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Baton").font(.title3.bold())
                        Text("by Tonebox").font(.callout).foregroundStyle(.secondary)
                        Text("Conduct your music.").font(.callout).italic().foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                LabeledContent("Version") {
                    Text(version).textSelection(.enabled).foregroundStyle(.secondary)
                }
                LabeledContent("License") {
                    Text("MIT").textSelection(.enabled).foregroundStyle(.secondary)
                }
                Text("Baton is a native macOS player for your self-hosted Navidrome / Subsonic library: gapless playback, a parametric equalizer, and scrobbling, controllable by voice.")
                    .font(.callout).foregroundStyle(.secondary)
                Link("batonmusic.app", destination: URL(string: "https://batonmusic.app")!)
                    .font(.callout)
                Text("© 2026 Anatoli Vishnyakov · free to use, modify, and share, under the MIT License.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            SupportBatonSection()

            Section("Lyrics") {
                Toggle("Look up missing lyrics", isOn: $lrclibEnabled)
                Text("Navidrome only serves lyrics that are embedded in your files, so for "
                     + "most libraries this panel is always empty. With this on, Baton asks "
                     + "LRCLIB (a free, open lyrics database) for anything your music server "
                     + "doesn't have. It sends the track title, artist, album and length, and "
                     + "nothing else. Lyrics in your own files always win.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Picker("Appearance", selection: $appearanceRaw) {
                    ForEach(AppearanceSetting.allCases) { setting in
                        Text(setting.label).tag(setting.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("Choose the appearance for all Baton windows, including the player and Mini Player. "
                     + "System follows your Mac. You can also change this from the player's Appearance menu.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Startup") {
                BatonLoginItemToggle()
                Text("Adds Baton to your macOS login items so its menu-bar controls are ready right after you sign in. You can also manage this in System Settings → General → Login Items.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Updates") {
                LabeledContent("Feed") {
                    Text(UpdateChannel.feedURLFromBundle)
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                LabeledContent("Status") {
                    Text(UpdateChannel.isConfiguredFromBundle ? "Ready" : "Not available yet")
                        .font(.callout)
                        .foregroundStyle(UpdateChannel.isConfiguredFromBundle ? .secondary : Color.warningTint)
                }
                if UpdateChannel.isConfiguredFromBundle {
                    BatonUpdatesControls()
                } else {
                    Text("Automatic updates aren't published for this build yet. If you're running a locally built copy, update it by rebuilding from source. Releases are signed with an EdDSA key and shipped via Sparkle.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            // Sharing goes through a share server the owner runs; none until one is entered
            // (specs/self-hosted-services-gating.md, section 4). Shared Links still manages links
            // made earlier, each on the server that made it.
            Section {
                ShareServerFields()
                BatonSharedLinksControls()
            } header: {
                Text("Sharing")
            } footer: {
                VStack(alignment: .leading) {
                    Text(ShareServerCopy.footer).font(.callout).foregroundStyle(.secondary)
                    HelpTopicButton(topicSlug: ShareServerCopy.helpTopic, label: "Set up a share server")
                }
            }

            Section("Back up & restore") {
                BatonSettingsBackupControls()
            }

            Section("Diagnostics") {
                Toggle("Send crash & error reports", isOn: $crashUploadEnabled)
                    .accessibilityIdentifier("crash-reporting-toggle")
                    .disabled(!CrashReporting.isConfigured)
                    .onChange(of: crashUploadEnabled) { _, newValue in
                        CrashReporting.apply(enabled: newValue)
                    }
                Text(CrashReporting.isConfigured
                    ? "Off by default. When on, Baton sends crash and error reports to its developer to help fix bugs. It never sends your music, library, server address, or account, and no IP or identifiers."
                    : "This build has no reporting endpoint configured, so nothing can be sent.")
                    .font(.callout).foregroundStyle(.secondary)
                if crashStatus == .unavailable {
                    Text(CrashReporting.unavailableMessage)
                        .accessibilityIdentifier("crash-reporting-unavailable")
                        .font(.callout).foregroundStyle(Color.warningTint)
                }

                Divider()
                LabeledContent("Logs") {
                    Button("Export Logs…") {
                        let text = Diagnostics.recentLogText(minutes: 60)
                        if let url = Diagnostics.writeExport(text) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                }
                Text("Exports Baton's own log entries from the last hour to a text file (with your server addresses, IPs, and paths redacted) for troubleshooting \"won't load\" / \"update failed\" reports.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: crashUploadEnabled) {
            crashStatus = await CrashReporting.settledStatus()
        }
    }
}

/// Export / import of all durable Baton settings, so a setup can move between Macs. Preferences are
/// always exported; secrets (server passwords, scrobbler logins) are opt-in and, when included, the
/// whole file is encrypted under a passphrase you set. See `SettingsTransfer`.
private struct BatonSettingsBackupControls: View {
    @State private var showExportOptions = false
    @State private var includeSecrets = false
    @State private var passphrase = ""
    @State private var passphraseConfirm = ""

    @State private var isExporting = false
    @State private var exportDocument: SettingsBackupDocument?

    @State private var isImporting = false
    @State private var pendingImportData: Data?
    @State private var showImportPassphrase = false
    @State private var importPassphrase = ""

    @State private var message: AlertMessage?

    private struct AlertMessage: Identifiable { let id = UUID(); let title: String; let body: String }

    var body: some View {
        Group {
            LabeledContent("Settings") {
                HStack {
                    Button("Export…") {
                        includeSecrets = false; passphrase = ""; passphraseConfirm = ""
                        showExportOptions = true
                    }
                    Button("Import…") { isImporting = true }
                }
            }
            Text("Move your Baton setup to another Mac or your iPhone. Your preferences and your music server list are always included. Turn on Include accounts & passwords to add your server passwords, scrobbler logins, Baton server token and API keys, encrypted with a passphrase you set. Chat bot tokens, webhook header values, the agent token, the expressive voice key and your share identity never leave this Mac.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showExportOptions) { exportOptionsSheet }
        .sheet(isPresented: $showImportPassphrase) { importPassphraseSheet }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument ?? SettingsBackupDocument(data: Data()),
            contentType: .json,
            defaultFilename: "Baton Settings"
        ) { _ in }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            if case let .success(url) = result { beginImport(from: url) }
        }
        .alert(item: $message) { msg in
            Alert(title: Text(msg.title), message: Text(msg.body), dismissButton: .default(Text("OK")))
        }
    }

    private var exportOptionsSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export Settings").font(.headline)
            Toggle("Include accounts & passwords", isOn: $includeSecrets)
            Text(includeSecrets
                ? "Server passwords and scrobbler logins are included, and the file is encrypted with the passphrase below. You'll need it to import."
                : "A plain, shareable file with your preferences and server list (no passwords). You'll re-enter server passwords on the other Mac.")
                .font(.callout).foregroundStyle(.secondary)
            if includeSecrets {
                SecureField("Passphrase", text: $passphrase)
                SecureField("Confirm passphrase", text: $passphraseConfirm)
                if !passphrase.isEmpty, passphrase != passphraseConfirm {
                    Text("Passphrases don't match.").font(.callout).foregroundStyle(.red)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { showExportOptions = false }
                Button("Export…") { runExport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(includeSecrets && (passphrase.isEmpty || passphrase != passphraseConfirm))
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var importPassphraseSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Encrypted Backup").font(.headline)
            Text("This backup includes accounts and passwords. Enter the passphrase it was exported with.")
                .font(.callout).foregroundStyle(.secondary)
            SecureField("Passphrase", text: $importPassphrase)
            HStack {
                Spacer()
                Button("Cancel") { showImportPassphrase = false; pendingImportData = nil }
                Button("Import") {
                    let data = pendingImportData
                    showImportPassphrase = false
                    pendingImportData = nil
                    if let data { applyImport(data, passphrase: importPassphrase) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(importPassphrase.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func runExport() {
        do {
            let result = try SettingsTransfer.makeExport(
                includeSecrets: includeSecrets,
                passphrase: includeSecrets ? passphrase : nil
            )
            exportDocument = SettingsBackupDocument(data: result.data)
            showExportOptions = false
            // Present the Save panel on the next runloop so it isn't swallowed by the sheet dismissal.
            DispatchQueue.main.async { isExporting = true }
        } catch {
            showExportOptions = false
            message = AlertMessage(title: "Export failed", body: error.localizedDescription)
        }
    }

    private func beginImport(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            message = AlertMessage(title: "Import failed", body: "Couldn't read that file.")
            return
        }
        do {
            if try SettingsTransfer.inspect(data).encrypted {
                pendingImportData = data
                importPassphrase = ""
                showImportPassphrase = true
            } else {
                applyImport(data, passphrase: nil)
            }
        } catch {
            message = AlertMessage(title: "Import failed", body: error.localizedDescription)
        }
    }

    private func applyImport(_ data: Data, passphrase: String?) {
        do {
            let result = try SettingsTransfer.applyImport(data, passphrase: passphrase)
            message = AlertMessage(title: "Settings imported", body: result.macSummary)
        } catch {
            message = AlertMessage(title: "Import failed", body: error.localizedDescription)
        }
    }
}

extension SettingsTransfer.ImportResult {
    /// The Mac's Import... alert body.
    var macSummary: String {
        var summary = "Imported \(preferenceCount) preference\(preferenceCount == 1 ? "" : "s")"
        if secretCount > 0 {
            summary += " and \(secretCount) account\(secretCount == 1 ? "" : "s")"
        }
        summary += "."
        // A partial import must not read as a full one. Same sentence as the iPhone's.
        if secretsRefused > 0 {
            summary += " \(secretsRefused) account\(secretsRefused == 1 ? "" : "s") could not be saved "
                + "to the Keychain. You will need to enter those again."
        }
        summary += " Quit and reopen Baton for everything to take effect."
        return summary
    }
}

/// A `FileDocument` so a settings backup saves via the system Save panel. The bytes are the JSON
/// envelope from `SettingsTransfer` — plain, or AES-GCM-encrypted when it carries secrets.
/// "Shared Links": the songs this Mac has shared, who listened, and revoke or extend
/// (docs/plan-song-sharing.md). The list itself is the same view the phone shows.
struct BatonSharedLinksControls: View {
    @State private var showsList = false

    var body: some View {
        let records = SongSharing.shared.ledger.records
        let live = records.filter { $0.isLive() }.count
        Group {
            LabeledContent("Links you've shared") {
                Button("Show Shared Links…") { showsList = true }
                    .accessibilityIdentifier("shared-links-show")
            }
            Text(records.isEmpty
                ? "None yet. Once a share server is set up above, choose Share… on any song to send a link a friend can play in a browser, with no app and no account."
                : "\(live) live, \(records.count) in all. Each one is encrypted, ends on its own, and can be revoked from the list.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showsList) {
            // No NavigationStack: nothing in the list pushes, and this directory keeps to the
            // one MusicView owns (AmbientNavigationTests). A plain footer, as other Mac sheets do.
            VStack(spacing: 0) {
                SharedLinksView()
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { showsList = false }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
            .frame(minWidth: 520, minHeight: 460)
        }
    }
}

struct SettingsBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Launch-at-login toggle, reflecting + driving `SMAppService.mainApp`. Reads the live OS status
/// on appear (the user may change it in System Settings) and surfaces a failure rather than lying
/// about the state.
private struct BatonLoginItemToggle: View {
    @State private var enabled = LoginItem.isEnabled
    @State private var error: String?

    var body: some View {
        Toggle("Launch Baton at login", isOn: $enabled)
            .onChange(of: enabled) { _, newValue in
                do {
                    try LoginItem.setEnabled(newValue)
                    error = nil
                } catch {
                    // Revert the toggle to the true OS state and explain.
                    self.error = error.localizedDescription
                    enabled = LoginItem.isEnabled
                }
            }
        if let error {
            Text("Couldn't change the login item: \(error)").font(.callout).foregroundStyle(Color.warningTint)
        }
        if LoginItem.requiresApproval {
            Text("Approve Baton in System Settings → General → Login Items to enable this.")
                .font(.callout).foregroundStyle(Color.warningTint)
        }
    }
}

/// The live-channel update controls (auto-check toggle + manual check).
/// Rendered only when `UpdateChannel.isConfiguredFromBundle` is true, so
/// `SparkleUpdater` (which starts the SPUUpdater) is never created with a
/// placeholder key.
private struct BatonUpdatesControls: View {
    @State private var auto = SparkleUpdater.shared.automaticallyCheckForUpdates

    var body: some View {
        Toggle("Automatically check for updates", isOn: $auto)
            .onChange(of: auto) { _, newValue in
                SparkleUpdater.shared.automaticallyCheckForUpdates = newValue
            }
        HStack {
            Button("Check for Updates Now") {
                SparkleUpdater.shared.checkForUpdates()
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        // Surface the last check outcome so a broken feed is visible, not silent.
        if let result = SparkleUpdater.shared.lastCheckResult {
            LabeledContent("Last check") {
                Text(result)
                    .font(.callout)
                    .foregroundStyle(SparkleUpdater.shared.lastError == nil ? .secondary : Color.warningTint)
            }
        }
        if let error = SparkleUpdater.shared.lastError {
            Text(error).font(.callout).foregroundStyle(Color.warningTint).textSelection(.enabled)
        }
    }
}

// MARK: - Playback pane

/// Consolidates Baton's playback preferences — which previously had no settings home
/// at all (only `autoplayEnabled` had a toggle, buried in the now-playing bar). Every
/// control here drives an existing, persisted `@Observable` property on
/// `StreamingPlaybackController` (`model.music`) or a real store; nothing is invented.
///
/// Mirrors Tonebox's `MusicSettingsView` "Sound" / "Browse" / "Scrobbling" sections,
/// minus Tonebox-only surfaces (voice/dictation control, which Baton has no dictation
/// for).
private struct BatonPlaybackPane: View {
    @Environment(MusicModel.self) private var model

    /// Filter-history size is UserDefaults-backed via `FilterHistory.sizeKey`.
    @AppStorage(FilterHistory.sizeKey) private var filterHistorySize = FilterHistory.defaultSize
    /// Offline mode toggle — same key `MusicDownloadsView` reads.
    @AppStorage("baton.music.offlineMode") private var offlineMode = false
    @AppStorage(MusicModel.autoRemoveFinishedKey) private var autoRemoveFinishedPodcasts = true
    /// Show the current track/station title in the menu-bar item (off by default).
    @AppStorage(BatonMenuBarText.showTitleKey) private var menuBarShowTitle = false
    /// Whether the niche "Advanced" area (filter history) is expanded. Persisted so
    /// power users who open it keep it open; collapsed by default for everyone else.
    @AppStorage("baton.settings.playbackAdvancedExpanded") private var advancedExpanded = false
    @AppStorage(MusicModel.experimentalEngineKey) private var experimentalEngine = false
    /// Looking past the owner's own server. Off, and stays off until asked.
    @AppStorage(ExternalDiscovery.enabledKey) private var externalDiscoveryEnabled = false
    /// Keychain-backed rather than `@AppStorage`: these are credentials, and the store they
    /// live in is not a defaults domain any more. Loaded when the pane appears.
    @State private var lastFMDiscoveryKey = ""
    @State private var youTubeDiscoveryKey = ""
    /// Mirrored so the toggles redraw: the per-source switches live under keys computed at
    /// runtime, which `@AppStorage` cannot observe.
    @State private var discoverySourceEnabled: [String: Bool] = [:]
    @State private var discoveryTests: [ExternalDiscovery.Source: ExternalDiscovery.TestResult] = [:]
    @State private var discoveryTesting: Set<ExternalDiscovery.Source> = []

    /// Whether ListenBrainz accepts the token that is in the field. Checked, never inferred:
    /// this pane used to show nothing at all, and the phone showed a green tick for any
    /// non-empty string, so a mistyped token was indistinguishable from a working one until
    /// someone thought to look at a profile page with no listens on it.
    @State private var listenBrainzStatus: ServiceStatus = .unknown
    /// And whether Last.fm still accepts the session Baton is holding. See `checkLastFM`.
    @State private var lastFMStatus: ServiceStatus = .unknown

    /// Fixed width for the trailing value labels on the Sound sliders, so Pre-amp and
    /// Crossfade line up identically down the right edge.
    private let sliderValueWidth: CGFloat = 52

    @State private var filenameTemplate = MusicDownloadStore.shared.filenameTemplate
    /// Gapless prefetch cache size on disk, refreshed when the pane appears.
    @State private var gaplessCacheBytes: Int64 = 0
    @State private var showResetConfirm = false

    private var player: StreamingPlaybackController { model.music }

    var body: some View {
        Form {
            soundSection
            menuBarSection
            downloadsSection
            scrobblingSection
            externalDiscoverySection
            advancedSection
            resetSection
        }
        .formStyle(.grouped)
        .onAppear {
            gaplessCacheBytes = player.gaplessCacheSizeBytes
            lastFMDiscoveryKey = ExternalDiscovery.key(for: .lastFM)
            youTubeDiscoveryKey = ExternalDiscovery.key(for: .youTube)
            // Both are read-only calls with no listen submitted, so they can run on appear.
            Task { await checkListenBrainz() }
            Task { await checkLastFM() }
        }
        .confirmationDialog("Reset Playback settings to defaults?", isPresented: $showResetConfirm) {
            Button("Reset to Defaults", role: .destructive) { resetPlayback() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restores Sound and Browse preferences to their defaults. Your scrobbling accounts and download folder are kept.")
        }
    }

    /// Menu-bar controller options.
    private var menuBarSection: some View {
        Section("Menu Bar") {
            Toggle(isOn: $menuBarShowTitle) {
                Text("Show track title in menu bar")
                Text("Adds the current track (or station) title beside the menu-bar icon.")
            }
        }
    }

    /// Resets only genuine preferences to their defaults — NOT credentials (scrobbler /
    /// Last.fm), the download folder, or the filename template.
    private var resetSection: some View {
        Section {
            Button(role: .destructive) { showResetConfirm = true } label: {
                Label("Reset to Defaults", systemImage: "arrow.counterclockwise")
            }
        }
    }

    private func resetPlayback() {
        player.loudnessMode = .off
        player.loudnessPreampDB = 0
        player.crossfadeSeconds = 0
        player.gaplessEnabled = true
        player.gaplessPrefetchWifiOnly = false
        player.autoplayEnabled = false
        player.stallTimeoutSeconds = StreamingPlaybackController.defaultStallTimeout
        menuBarShowTitle = false
        offlineMode = false
        filterHistorySize = FilterHistory.defaultSize
        advancedExpanded = false
    }

    // MARK: Sound

    private var soundSection: some View {
        Section("Sound") {
            Picker("Loudness normalization", selection: Binding(
                get: { player.loudnessMode },
                set: { player.loudnessMode = $0 }
            )) {
                ForEach(StreamingPlaybackController.LoudnessMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Text("Evens out track-to-track volume using your music server's ReplayGain or R128 data, without re-encoding and without delay. **Track** levels every song the same; **Album** keeps an album's own quiet-to-loud dynamics. Needs ReplayGain tags in your library; tracks without data play at normal volume.")
                .font(.callout).foregroundStyle(.secondary)
            if player.loudnessMode != .off {
                LabeledContent("Pre-amp") {
                    HStack {
                        Slider(value: Binding(
                            get: { player.loudnessPreampDB },
                            set: { player.loudnessPreampDB = $0 }
                        ), in: -12 ... 12, step: 1)
                        Text("\(player.loudnessPreampDB >= 0 ? "+" : "")\(Int(player.loudnessPreampDB)) dB")
                            .foregroundStyle(.secondary).monospacedDigit()
                            .frame(width: sliderValueWidth, alignment: .trailing)
                    }
                }
            }

            LabeledContent("Crossfade") {
                HStack {
                    Slider(value: Binding(
                        get: { player.crossfadeSeconds },
                        set: { player.crossfadeSeconds = ($0 < 0.5 ? 0 : $0) }
                    ), in: 0 ... 12, step: 1)
                    Text(player.crossfadeSeconds < 0.5 ? "Off" : "\(Int(player.crossfadeSeconds))s")
                        .foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: sliderValueWidth, alignment: .trailing)
                }
            }
            Text("Overlaps the end of one track with the start of the next for a smooth transition. Off is a clean cut.")
                .font(.callout).foregroundStyle(.secondary)

            // Gapless and crossfade are mutually exclusive (the controller suppresses gapless
            // while crossfade > 0). Keep the toggle visible either way so it's discoverable —
            // disabling + explaining it beats hiding it, which reads as "gapless is gone".
            let crossfadeOn = player.crossfadeSeconds >= 0.5
            Toggle("Gapless playback", isOn: Binding(
                get: { player.gaplessEnabled },
                set: { player.gaplessEnabled = $0 }
            ))
            .disabled(crossfadeOn)
            Text(crossfadeOn
                ? "Unavailable while crossfade is on: the two are mutually exclusive. Set Crossfade to Off to use gapless."
                : "For albums recorded without gaps (live, DJ sets, classical), preloads the next track so it starts with no gap. Downloaded tracks play straight through. Streamed tracks are prefetched to a small cache so their handoff has no gap either.")
                .font(.callout).foregroundStyle(.secondary)
            if player.gaplessEnabled, !crossfadeOn {
                Toggle("Prefetch streamed tracks on Wi-Fi only", isOn: Binding(
                    get: { player.gaplessPrefetchWifiOnly },
                    set: { player.gaplessPrefetchWifiOnly = $0 }
                ))
                Text("Skip the next-track prefetch on metered connections (personal hotspot, Low Data Mode). Playback still works. The streamed handoff just isn't pre-cached.")
                    .font(.callout).foregroundStyle(.secondary)
                if gaplessCacheBytes > 0 {
                    Button("Clear prefetch cache (\(ByteCountFormatter.string(fromByteCount: gaplessCacheBytes, countStyle: .file)))", role: .destructive) {
                        player.clearGaplessCache()
                        gaplessCacheBytes = player.gaplessCacheSizeBytes
                    }
                }
            }

            Toggle("Autoplay similar tracks when the queue ends", isOn: Binding(
                get: { player.autoplayEnabled },
                set: { player.autoplayEnabled = $0 }
            ))
            Text("When the queue is about to run dry, keep going by appending tracks similar to what's playing (continuous radio).")
                .font(.callout).foregroundStyle(.secondary)
            if !model.musicRadioBans.ids.isEmpty {
                Button("Clear radio bans (\(model.musicRadioBans.ids.count))", role: .destructive) {
                    model.musicRadioBans.clear()
                }
            }

            LabeledContent("Duck to") {
                HStack {
                    Slider(value: Binding(
                        get: { Double(player.duckPercent) },
                        set: { player.duckPercent = Int($0) }
                    ), in: 0 ... 80, step: 5)
                    Text("\(player.duckPercent)%")
                        .foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: sliderValueWidth, alignment: .trailing)
                }
            }
            Text("How far the music dims to be heard over a spoken summary, or while an agent dictates/records (cooperative audio focus). Restored automatically afterwards. An agent may still request a specific level for a given task.")
                .font(.callout).foregroundStyle(.secondary)

            LabeledContent("Stall timeout") {
                HStack {
                    Slider(value: Binding(
                        get: { player.stallTimeoutSeconds },
                        set: { player.stallTimeoutSeconds = $0 }
                    ), in: StreamingPlaybackController.minStallTimeout ... StreamingPlaybackController.maxStallTimeout, step: 5)
                    Text("\(Int(player.stallTimeoutSeconds))s")
                        .foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: sliderValueWidth, alignment: .trailing)
                }
            }
            Text("How long playback waits on a stalled stream before recovering: it retries where it left off, then moves on. Lower recovers faster on a flaky, filtered, or VPN network; higher tolerates a legitimately slow connection. Default 20s.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Downloads

    private var downloadsSection: some View {
        let store = MusicDownloadStore.shared
        return Section("Downloads") {
            Toggle("Offline mode", isOn: $offlineMode)
            Text("Play only tracks already downloaded to this Mac; never stream. Useful on the go or a metered connection.")
                .font(.callout).foregroundStyle(.secondary)

            Toggle("Remove finished podcast episodes", isOn: $autoRemoveFinishedPodcasts)
            Text("When you finish listening to a downloaded episode, delete its file automatically to save space.")
                .font(.callout).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Downloaded music folder").fontWeight(.medium)
                Text(store.directory.path)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Choose Folder…") { chooseDownloadFolder() }
                Button("Show in Finder") { NSWorkspace.shared.open(store.directory) }
                if store.isUsingCustomFolder {
                    Button("Use Default") { store.resetDownloadFolder() }
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Filename format").fontWeight(.medium)
                TextField("Filename format", text: $filenameTemplate, prompt: Text(MusicDownloadStore.defaultTemplate))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .onChange(of: filenameTemplate) { MusicDownloadStore.shared.filenameTemplate = filenameTemplate }
                HStack(spacing: 6) {
                    Text("Tokens:").foregroundStyle(.secondary)
                    ForEach(["{artist}", "{album}", "{title}", "{id}"], id: \.self) { token in
                        Button(token) { insertToken(token) }
                            .buttonStyle(.plain)
                            .font(.callout.monospaced())
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                    Button {
                        filenameTemplate = MusicDownloadStore.defaultTemplate
                        MusicDownloadStore.shared.filenameTemplate = filenameTemplate
                    } label: {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                    }
                    .controlSize(.small)
                }
                .font(.callout)
                Text("Example: “\(previewFilename)”")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }

            Text("Downloads save here for offline playback. The player finds them by track ID regardless of name; changing the folder or format doesn't move or rename existing files.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Advanced

    /// Niche, power-user controls (browse filter history) folded away at the bottom
    /// of the pane. Collapsed by default; expansion is persisted so anyone who opens
    /// it keeps it open. Uses a `DisclosureGroup` inside its own `Section` so it reads
    /// as a distinct, subordinate area rather than a peer of Sound/Downloads/Scrobbling.
    private var advancedSection: some View {
        Section {
            DisclosureGroup(isExpanded: $advancedExpanded) {
                Picker("Filter history size", selection: $filterHistorySize) {
                    // Preset sizes (plus the current value, so a legacy value never shows blank).
                    ForEach(Array(Set([5, 10, 15, 20, 30, 50, filterHistorySize])).sorted(), id: \.self) {
                        Text("\($0)").tag($0)
                    }
                }
                .pickerStyle(.menu)
                Text("How many recent filter terms each browse screen's search box remembers. Each screen keeps its own history.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Clear filter history", role: .destructive) { FilterHistory.clearAll() }

                Divider()

                Toggle("Experimental audio engine", isOn: $experimentalEngine)
                Text("""
                Plays **library streams** through Baton's own decode pipeline (AVAudioEngine) \
                instead of the system player, which makes the equalizer and the live \
                now-playing bars work on streamed audio. Podcasts, downloaded files, and \
                internet radio stay on the standard player. While active, crossfade and \
                gapless are ignored (track changes are plain cuts) and AirPlay falls back to \
                realtime mirroring. Takes effect after relaunching Baton.
                """)
                    .font(.callout).foregroundStyle(.secondary)
            } label: {
                Text("Advanced")
            }
        }
    }

    // MARK: Scrobbling

    private var scrobblingSection: some View {
        Section("Scrobbling") {
            TextField("ListenBrainz user token", text: Binding(
                get: { model.musicScrobbler.token },
                set: { model.musicScrobbler.token = $0 }
            ), prompt: Text("Paste your token to enable"))
                .textFieldStyle(.roundedBorder)
                // A tick belongs to the token that was checked, not to the field.
                .onChange(of: model.musicScrobbler.token) { listenBrainzStatus = .unknown }
                .onSubmit { Task { await checkListenBrainz() } }
            LabeledContent("Connection") {
                HStack(spacing: 10) {
                    Button(listenBrainzStatus.isChecking ? "Checking…" : "Test") {
                        Task { await checkListenBrainz() }
                    }
                    .disabled(listenBrainzStatus.isChecking)
                    Label(listenBrainzStatus.label, systemImage: listenBrainzStatus.symbol)
                        .foregroundStyle(listenBrainzStatus.tint)
                        .labelStyle(.titleAndIcon)
                        .font(.callout)
                }
            }
            if let detail = listenBrainzStatus.detail {
                Text(detail).font(.callout).foregroundStyle(listenBrainzStatus.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Submits your listens to **ListenBrainz** (open, MusicBrainz-backed) once a track plays past halfway. Get a token from your [ListenBrainz profile](https://listenbrainz.org/profile/). This is on top of the play counts Baton already sends your Navidrome server. Leave blank to keep scrobbling local-only.")
                .font(.callout).foregroundStyle(.secondary)

            Divider()
            lastfmControls

            Divider()
            scrobbleSourceControls

            Divider()
            ScrobbleQueueControls(scrobbler: model.scrobbler)
        }
    }

    /// Looking outside the library — the one lookup that reaches past the owner's own
    /// server, so it states what it sends before it offers the switch.
    @ViewBuilder private var externalDiscoverySection: some View {
        Section("Finding music you don't have") {
            Toggle("Look outside my library", isOn: $externalDiscoveryEnabled)
            Text("\"More like this\" normally searches the music you already own. With this on, "
                 + "Baton can also ask the public catalogues what else is out there, and the "
                 + "music friend can too. It sends the artist and title of the track you asked "
                 + "about, and nothing else: not your library, not your history.")
                .font(.callout).foregroundStyle(.secondary)

            if externalDiscoveryEnabled {
                Divider()
                // Each source gets its own switch, which is a different question from whether
                // it is configured: "I have a Last.fm key and don't want Last.fm results" had
                // no way to be said, and neither had "don't consult MusicBrainz".
                ForEach(ExternalDiscovery.sourceStatus(), id: \.source) { status in
                    discoverySourceRow(status)
                }

                // Optional, and framed that way. A missing key switches a source off; it is
                // not an error and nothing here should read like one.
                TextField("Last.fm API key", text: $lastFMDiscoveryKey,
                          prompt: Text("Optional: adds track-by-track similarity"))
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: lastFMDiscoveryKey) { ExternalDiscovery.setKey($1, for: .lastFM) }
                TextField("YouTube API key", text: $youTubeDiscoveryKey,
                          prompt: Text("Optional: adds results you can play straight away"))
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: youTubeDiscoveryKey) { ExternalDiscovery.setKey($1, for: .youTube) }
                Text("MusicBrainz and ListenBrainz need no account and work as soon as this is "
                     + "on. The other two stay off until you add a key. **Test** asks each "
                     + "service the question the feature asks, so a wrong key says so here "
                     + "rather than by quietly missing from your results.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// One source: its switch, what it is doing right now, and a test that asks it.
    @ViewBuilder private func discoverySourceRow(_ status: ExternalDiscovery.SourceStatus) -> some View {
        let source = status.source
        LabeledContent {
            HStack(spacing: 8) {
                if discoveryTesting.contains(source) {
                    ProgressView().controlSize(.small)
                } else if let result = discoveryTests[source] {
                    Label(result.message, systemImage: result.isReady ? "checkmark.circle" : "exclamationmark.circle")
                        .foregroundStyle(result.isReady ? Color.green : Color.orange)
                        .labelStyle(.titleAndIcon)
                        .font(.callout)
                } else {
                    Text(status.detail).font(.callout).foregroundStyle(.secondary)
                }
                Button("Test") {
                    Task {
                        discoveryTesting.insert(source)
                        defer { discoveryTesting.remove(source) }
                        discoveryTests[source] = await ExternalDiscovery.test(source)
                    }
                }
                .disabled(discoveryTesting.contains(source))
            }
        } label: {
            Toggle(source.label, isOn: Binding(
                get: { discoverySourceEnabled[source.rawValue] ?? ExternalDiscovery.isEnabled(source) },
                set: {
                    ExternalDiscovery.setEnabled($0, for: source)
                    discoverySourceEnabled[source.rawValue] = $0
                }
            ))
        }
    }

    /// Ask ListenBrainz whether the token works. The states are told apart because they need
    /// different things: a refusal is a token to re-copy, a failure is a network to look at.
    private func checkListenBrainz() async {
        listenBrainzStatus = .checking
        switch await model.musicScrobbler.checkToken() {
        case .missing:
            listenBrainzStatus = .notConfigured("No token yet")
        case let .valid(user):
            listenBrainzStatus = .ok(detail: user.isEmpty ? nil : "Scrobbling as \(user).")
        case .rejected:
            listenBrainzStatus = .refused("ListenBrainz didn't accept this token. Copy it again from your profile.")
        case let .failed(why):
            listenBrainzStatus = .unreachable(why)
        }
    }

    /// Whether Last.fm still accepts the stored session. Read-only: `user.getInfo`, not a listen.
    private func checkLastFM() async {
        lastFMStatus = .checking
        switch await model.musicLastFM.checkSession() {
        case .missing:
            lastFMStatus = .notConfigured("Not connected")
        case let .valid(user):
            lastFMStatus = .ok(detail: user.isEmpty ? nil : "Scrobbling as \(user).")
        case .rejected:
            lastFMStatus = .refused("Last.fm no longer accepts this session. Authorize it again.")
        case let .failed(why):
            lastFMStatus = .unreachable(why)
        }
    }

    /// Chooses who delivers Last.fm / ListenBrainz scrobbles, so plays aren't counted twice when
    /// the server already scrobbles them.
    @ViewBuilder private var scrobbleSourceControls: some View {
        Picker("Last.fm & ListenBrainz scrobbles", selection: Binding(
            get: { model.scrobbler.externalSource },
            set: { model.scrobbler.externalSource = $0 }
        )) {
            Text("Sent by Baton").tag(ScrobbleService.ExternalSource.baton)
            Text("Handled by my music server").tag(ScrobbleService.ExternalSource.server)
        }
        .pickerStyle(.radioGroup)
        Text("If your music server (Navidrome or another Subsonic server) is **already** linked to Last.fm/ListenBrainz, choose **Handled by my music server** so the same play isn't scrobbled twice. Baton still tracks play counts and \"now playing\". Otherwise leave it on **Sent by Baton**. Server play counts are always tracked regardless.")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var lastfmControls: some View {
        let lastfm = model.musicLastFM
        if lastfm.isConnected {
            HStack {
                // Not `isConnected` on its own: that only says a session key exists, which is
                // a fact about the past. A session revoked from Last.fm's own settings leaves
                // it in place while every scrobble is refused.
                Label(lastFMStatus.label, systemImage: lastFMStatus.symbol)
                    .foregroundStyle(lastFMStatus.tint)
                Button {
                    Task { await checkLastFM() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Check this connection")
                .accessibilityLabel("Check this connection")
                .disabled(lastFMStatus.isChecking)
                Spacer()
                Button("Disconnect", role: .destructive) { lastfm.disconnect() }
            }
            if let detail = lastFMStatus.detail {
                Text(detail).font(.callout).foregroundStyle(lastFMStatus.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            TextField("Last.fm API key", text: Binding(get: { lastfm.apiKey }, set: { lastfm.apiKey = $0 }))
                .textFieldStyle(.roundedBorder)
            TextField("Last.fm shared secret", text: Binding(get: { lastfm.apiSecret }, set: { lastfm.apiSecret = $0 }))
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Authorize in browser…") { Task { await lastfm.beginAuth() } }
                    .disabled(!lastfm.hasCredentials)
                if lastfm.pendingToken != nil {
                    Button("I've authorized, finish") { Task { await lastfm.completeAuth() } }
                        .buttonStyle(.borderedProminent)
                }
            }
            if let problem = lastfm.authProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Last.fm needs your own free API account ([create one](https://www.last.fm/api/account/create)): paste the key + secret, click Authorize (a browser tab opens), approve it, then click Finish.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    /// A sample of what the current template produces, so the format is easy to read.
    private var previewFilename: String {
        MusicDownloadStore.renderFilename(
            template: filenameTemplate,
            artist: "Daft Punk", album: "Discovery", title: "One More Time",
            id: "3xY7Qk2a", taken: [:]
        )
    }

    private func insertToken(_ token: String) {
        filenameTemplate += token
        MusicDownloadStore.shared.filenameTemplate = filenameTemplate
    }

    private func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a folder for downloaded music"
        panel.directoryURL = MusicDownloadStore.shared.directory
        if panel.runModal() == .OK, let url = panel.url {
            MusicDownloadStore.shared.setDownloadFolder(url)
        }
    }
}

// MARK: - Equalizer pane

/// The parametric-EQ controls, rebuilt as a grouped `Form` so they match the rest
/// of Settings (the old `MusicEqualizerView` carried a dark, glassy chrome meant
/// for the now-playing surface). Same functionality — enable, presets, a live
/// response curve, and per-band frequency / Q / gain — driven through
/// `model.musicEqualizer`. ⌥⌘E deep-links here.
private struct BatonEqualizerPane: View {
    /// Read here too: the equalizer pane is its own view, and what the equalizer
    /// actually affects depends on whether the engine is on.
    @AppStorage(MusicModel.experimentalEngineKey) private var experimentalEngine = false
    @Environment(MusicModel.self) private var model

    /// The band currently expanded for editing (nil = none).
    @State private var selectedBand: Int?
    @State private var showResetConfirm = false

    private var eq: MusicEqualizer { model.musicEqualizer }

    var body: some View {
        Form {
            Section("Equalizer") {
                Toggle("Enable equalizer", isOn: Binding(
                    get: { eq.isEnabled }, set: { eq.isEnabled = $0 }
                ))
                Text("A parametric equalizer. Shape the sound per band, or start from a preset.")
                    .font(.callout).foregroundStyle(.secondary)
                // This used to claim it applied "to everything Baton plays", which was not
                // true and never had been: the tap it rides does not run for streamed audio.
                Text(MusicEqualizer.scopeExplanation(experimentalEngineEnabled: experimentalEngine))
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Preset") {
                Picker("Preset", selection: Binding(
                    get: { eq.preset },
                    set: { name in
                        // "Custom" isn't an applyable preset — it's the label shown
                        // once you hand-tune a band. Only apply real presets.
                        if name != "Custom" { eq.apply(preset: name); selectedBand = nil }
                    }
                )) {
                    if eq.preset == "Custom" {
                        Text("Custom").tag("Custom")
                    }
                    ForEach(MusicEqualizer.presets, id: \.name) { preset in
                        Text(preset.name).tag(preset.name)
                    }
                }
                .pickerStyle(.menu)
                .disabled(!eq.isEnabled)
                Button("Flat / Reset", role: .destructive) {
                    eq.reset()
                    selectedBand = nil
                }
                .disabled(!eq.isEnabled)
                Text("Presets set every band at once. **Flat / Reset** zeroes all gains back to a neutral response.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Response") {
                EQResponseCurve(
                    bands: eq.bands,
                    selected: selectedBand,
                    onSelect: { selectedBand = $0 },
                    onFrequency: { eq.setFrequency($0, band: $1) },
                    onGain: { eq.setGain($0, band: $1) }
                )
                .frame(height: 120)
                .padding(.vertical, 6)
                .opacity(eq.isEnabled ? 1 : 0.4)
                .disabled(!eq.isEnabled)
            }

            Section("Bands") {
                ForEach(Array(eq.bands.enumerated()), id: \.element.id) { index, band in
                    EQBandRow(
                        band: band,
                        expanded: selectedBand == index,
                        onTap: { withAnimation(.easeInOut(duration: 0.18)) { selectedBand = selectedBand == index ? nil : index } },
                        onFrequency: { eq.setFrequency($0, band: index) },
                        onQ: { eq.setQ($0, band: index) },
                        onGain: { eq.setGain($0, band: index) }
                    )
                }
                .disabled(!eq.isEnabled)
                Text("Tap a band to edit its centre frequency, Q (width), and gain. Adjusting a band switches the preset to **Custom**.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Button(role: .destructive) { showResetConfirm = true } label: {
                    Label("Reset to Defaults", systemImage: "arrow.counterclockwise")
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset the equalizer to defaults?", isPresented: $showResetConfirm) {
            Button("Reset to Defaults", role: .destructive) {
                eq.isEnabled = false
                eq.reset()
                selectedBand = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Turns the equalizer off and flattens every band.")
        }
    }
}

// MARK: - Equalizer subviews

/// A single band's row: a compact summary line, expanding to frequency / Q / gain
/// sliders. Styled for the light grouped Form (no dark chrome).
private struct EQBandRow: View {
    let band: EQBand
    let expanded: Bool
    let onTap: () -> Void
    let onFrequency: (Double) -> Void
    let onQ: (Double) -> Void
    let onGain: (Double) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Button(action: onTap) {
                HStack {
                    Text(frequencyLabel(band.frequency))
                        .font(.system(.callout, design: .rounded).weight(.medium))
                        .frame(width: 62, alignment: .leading)
                    gainBar
                    Text(gainLabel(band.gainDB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .trailing)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(spacing: 10) {
                    EQParameterSlider(label: "Freq", value: band.frequency, range: log10(MusicEqualizer.minFrequency) ... log10(MusicEqualizer.maxFrequency), display: frequencyLabel(band.frequency), transform: { pow(10, $0) }, inverse: { log10($0) }, onChange: onFrequency)
                    EQParameterSlider(label: "Q", value: band.q, range: MusicEqualizer.minQ ... MusicEqualizer.maxQ, display: String(format: "%.2f", band.q), onChange: onQ)
                    EQParameterSlider(label: "Gain", value: band.gainDB, range: MusicEqualizer.minGain ... MusicEqualizer.maxGain, display: gainLabel(band.gainDB), onChange: onGain)
                }
                .padding(.top, 6)
                .padding(.bottom, 4)
            }
        }
    }

    private var gainBar: some View {
        GeometryReader { geo in
            let mid = geo.size.width / 2
            let frac = band.gainDB / MusicEqualizer.maxGain // −1…1
            let w = abs(frac) * mid
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2)).frame(height: 3)
                // Single brand accent — the bar's direction from the midpoint (left = cut,
                // right = boost) encodes the sign, so no second literal color is needed.
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(0, w), height: 3)
                    .offset(x: frac >= 0 ? mid : mid - w)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 12)
    }

    private func frequencyLabel(_ hz: Double) -> String {
        hz >= 1000 ? String(format: "%.1fk", hz / 1000).replacingOccurrences(of: ".0k", with: "k") : "\(Int(hz.rounded()))Hz"
    }

    private func gainLabel(_ dB: Double) -> String {
        String(format: "%+.1f dB", dB)
    }
}

/// A labelled slider for one band parameter. Supports an optional log transform
/// (used for frequency) so the knob position maps evenly across decades.
private struct EQParameterSlider: View {
    let label: String
    let value: Double
    /// The slider's operating range (in transformed space when a transform is supplied).
    let range: ClosedRange<Double>
    let display: String
    /// Maps slider position → real value (identity by default).
    var transform: (Double) -> Double = { $0 }
    /// Maps real value → slider position (identity by default).
    var inverse: (Double) -> Double = { $0 }
    let onChange: (Double) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            Slider(
                value: Binding(
                    get: { min(max(inverse(value), range.lowerBound), range.upperBound) },
                    set: { onChange(transform($0)) }
                ),
                in: range
            )
            .controlSize(.small)
            Text(display)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .trailing)
        }
    }
}

/// Draws the combined magnitude response of all bands as a smooth curve over a
/// log-frequency axis, plus a handle dot per band centre (highlighted when its row
/// is selected). Tuned for the light grouped background.
private struct EQResponseCurve: View {
    let bands: [EQBand]
    let selected: Int?
    /// Direct manipulation: drag a band's dot to set its centre frequency (x) and gain (y). Default
    /// no-ops keep the curve usable purely as a read-only visual.
    var onSelect: (Int) -> Void = { _ in }
    var onFrequency: (Double, Int) -> Void = { _, _ in }
    var onGain: (Double, Int) -> Void = { _, _ in }

    private let sampleRate = 44_100.0
    private let minF = 20.0
    private let maxF = 20_000.0
    private let maxDB = 12.0

    /// The band grabbed for the current drag (picked once, on the first change).
    @State private var dragBand: Int?

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                drawGrid(&ctx, size: size)
                drawCurve(&ctx, size: size)
                drawHandles(&ctx, size: size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in handleDrag(value.location, size: geo.size) }
                    .onEnded { _ in dragBand = nil }
            )
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    /// Grab the nearest handle on the first move, then steer its frequency + gain from the cursor.
    private func handleDrag(_ location: CGPoint, size: CGSize) {
        let band: Int?
        if let dragBand {
            band = dragBand
        } else {
            band = nearestBand(toX: location.x, width: size.width)
            dragBand = band
            if let band { onSelect(band) }
        }
        guard let band else { return }
        onFrequency(frequency(atX: location.x, width: size.width), band)
        onGain(gain(atY: location.y, height: size.height), band)
    }

    /// The band whose handle is closest to `px` horizontally, within a comfortable grab radius.
    private func nearestBand(toX px: CGFloat, width: CGFloat) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for (i, band) in bands.enumerated() {
            let d = abs(x(for: band.frequency, width: width) - px)
            if best == nil || d < best!.distance { best = (i, d) }
        }
        guard let best, best.distance <= 28 else { return nil }
        return best.index
    }

    /// Inverse of `x(for:width:)` — a horizontal position back to a (clamped) log-frequency.
    private func frequency(atX px: CGFloat, width: CGFloat) -> Double {
        let t = Double(min(max(px / max(width, 1), 0), 1))
        let f = pow(10, log10(minF) + t * (log10(maxF) - log10(minF)))
        return min(max(f, minF), maxF)
    }

    /// Inverse of `y(forDB:height:)` — a vertical position back to a (clamped) gain in dB.
    private func gain(atY py: CGFloat, height: CGFloat) -> Double {
        let t = 1 - Double(min(max(py / max(height, 1), 0), 1))
        return min(max(t * 2 * maxDB - maxDB, -maxDB), maxDB)
    }

    /// Combined response in dB at a given frequency (sum of per-band peaking magnitudes).
    private func responseDB(at f: Double) -> Double {
        var linear = 1.0
        for band in bands {
            let biquad = Biquad.peaking(frequency: band.frequency, sampleRate: sampleRate, q: band.q, gainDB: band.gainDB)
            linear *= biquad.magnitude(atFrequency: f, sampleRate: sampleRate)
        }
        return 20 * log10(max(linear, 1e-6))
    }

    private func x(for f: Double, width: CGFloat) -> CGFloat {
        let t = (log10(f) - log10(minF)) / (log10(maxF) - log10(minF))
        return CGFloat(t) * width
    }

    private func y(forDB db: Double, height: CGFloat) -> CGFloat {
        let t = (db + maxDB) / (2 * maxDB) // 0 (top, +12) … 1 (bottom, −12)
        return height * (1 - CGFloat(min(max(t, 0), 1)))
    }

    private func drawGrid(_ ctx: inout GraphicsContext, size: CGSize) {
        // Faint decade verticals so the parametric editor reads like a real response graph.
        for f in [100.0, 1_000.0, 10_000.0] {
            let px = x(for: f, width: size.width)
            var line = Path()
            line.move(to: CGPoint(x: px, y: 0))
            line.addLine(to: CGPoint(x: px, y: size.height))
            ctx.stroke(line, with: .color(.secondary.opacity(0.12)), lineWidth: 1)
            let label = f >= 1_000 ? "\(Int(f / 1_000))k" : "\(Int(f))"
            ctx.draw(Text(label).font(.system(size: 8)).foregroundStyle(.secondary),
                     at: CGPoint(x: px + 3, y: 7), anchor: .leading)
        }
        // 0 dB midline (emphasized) + ±12 dB labels.
        var mid = Path()
        mid.move(to: CGPoint(x: 0, y: y(forDB: 0, height: size.height)))
        mid.addLine(to: CGPoint(x: size.width, y: y(forDB: 0, height: size.height)))
        ctx.stroke(mid, with: .color(.secondary.opacity(0.25)), lineWidth: 1)
        ctx.draw(Text("+12").font(.system(size: 8)).foregroundStyle(.secondary),
                 at: CGPoint(x: 3, y: 7), anchor: .leading)
        ctx.draw(Text("−12").font(.system(size: 8)).foregroundStyle(.secondary),
                 at: CGPoint(x: 3, y: size.height - 7), anchor: .leading)
    }

    private func drawCurve(_ ctx: inout GraphicsContext, size: CGSize) {
        var path = Path()
        let steps = 160
        for i in 0 ... steps {
            let t = Double(i) / Double(steps)
            let f = pow(10, log10(minF) + t * (log10(maxF) - log10(minF)))
            let px = CGFloat(t) * size.width
            let py = y(forDB: responseDB(at: f), height: size.height)
            if i == 0 { path.move(to: CGPoint(x: px, y: py)) } else { path.addLine(to: CGPoint(x: px, y: py)) }
        }
        ctx.stroke(path, with: .color(.accentColor), lineWidth: 2)

        // Soft fill under the curve toward the 0 dB line.
        var fill = path
        fill.addLine(to: CGPoint(x: size.width, y: y(forDB: 0, height: size.height)))
        fill.addLine(to: CGPoint(x: 0, y: y(forDB: 0, height: size.height)))
        fill.closeSubpath()
        ctx.fill(fill, with: .linearGradient(
            Gradient(colors: [.accentColor.opacity(0.28), .accentColor.opacity(0.02)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
        ))
    }

    private func drawHandles(_ ctx: inout GraphicsContext, size: CGSize) {
        for (i, band) in bands.enumerated() {
            let px = x(for: band.frequency, width: size.width)
            let py = y(forDB: band.gainDB, height: size.height)
            let isSel = selected == i
            let r: CGFloat = isSel ? 6 : 4
            let rect = CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect), with: .color(.accentColor))
            if isSel {
                ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -2, dy: -2)), with: .color(.accentColor.opacity(0.5)), lineWidth: 1.5)
            }
        }
    }
}

// MARK: - Window accessor

/// Slimmed port of Tonebox's `SettingsWindowAccessor`: merges the Settings
/// window's title bar into the content area so the sidebar's spacer row can host
/// the traffic lights inline, and makes the window resizable with a sensible min
/// size. No Sparkle/floating-level or Guide-overlay specifics — Baton doesn't
/// need them.
private struct BatonSettingsWindowAccessor: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window { configure(window) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context _: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window { configure(window) }
        }
    }

    private func configure(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.styleMask.insert(.resizable)
        window.minSize = NSSize(width: 640, height: 500)
    }
}
