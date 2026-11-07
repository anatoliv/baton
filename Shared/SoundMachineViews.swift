import BatonPlaybackKit
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

// The Sound Machine's views, both apps:
// the sheet, the pill above the mini player and the menu section. The rules are in
// `SoundMachinePlayer`; these only show them and pass the taps on.

/// The quick sheet: sounds, the mix, volume, how long, saved mixes, Start or Stop. A 60% sheet
/// on the iPhone, a popover from the Mac's player button.
struct SoundMachineSheet: View {
    let player: SoundMachinePlayer
    let onDone: () -> Void

    @State private var untilTime = SoundMachineSheet.defaultUntilTime()
    @State private var showsUntilTime = false
    @State private var naming = false
    @State private var newName = ""
    @State private var renaming: SoundMachineMix?
    @State private var replacing: SoundMachineMix?
    @State private var note: String?
    @State private var addingLayer = false
    @State private var showsYourSounds = false

    private var store: SoundMachineStore { player.store }
    private var hasAlarm: Bool { player.nextAlarm(Date()) != nil }
    private var isFull: Bool { player.layers.count >= SoundMachinePlan.maxLayers }

    @ViewBuilder private var startStopButton: some View {
        if player.isPlaying {
            Button("Stop", role: .destructive) { player.stop() }
                .fontWeight(.semibold)
                .accessibilityIdentifier("sound-machine-stop")
        } else {
            Button("Start") { start() }
                .fontWeight(.semibold)
                .accessibilityIdentifier("sound-machine-start")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                // How long first, then what: with nine rows of tiles the
                // durations below them sat far under a half-height sheet, so the owner moved
                // them to the top ("Yes, move them", 2026-11-05). The mix's detail and the saved
                // mixes below.
                durationSection
                soundsSection
                #if os(macOS)
                // Adding one of the person's own sounds: shown here as well as in their list, so
                // a popover that closed while a file was chosen shows the result on opening. The
                // iPhone's list is a sheet that stays until dismissed, and shows it there.
                if player.importer.state != .idle {
                    SoundMachineImportSection(player: player)
                }
                #endif
                volumeSection
                mixSection
                mixesSection
            }
            .formStyle(.grouped)
            .navigationTitle("Sound Machine")
            #if os(macOS)
            // A page of this popover, not a popover of its own: a popover opened from inside the
            // Mac's popover did not appear (scripts/probe-sound-machine.sh).
            .navigationDestination(isPresented: $showsYourSounds) {
                SoundMachineCustomSoundsView(player: player) { showsYourSounds = false }
                    .navigationBarBackButtonHidden()
            }
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDone() }.accessibilityIdentifier("sound-machine-done")
                }
                ToolbarItem(placement: .confirmationAction) { startStopButton }
            }
            #else
            // A toolbar inside a macOS popover shows nothing, so the Mac's popover had no Start,
            // Stop or Done at all (seen by scripts/probe-sound-machine.sh). On
            // the Mac they sit in a bar under the form, in the popover and the window alike.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Button("Done") { onDone() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("sound-machine-done")
                    Spacer()
                    startStopButton
                        .keyboardShortcut(player.isPlaying ? nil : .defaultAction)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
            #endif
        }
        .onAppear {
            if case let .untilTime(hour, minute) = player.store.rule {
                untilTime = Self.date(hour: hour, minute: minute)
                showsUntilTime = true
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showsYourSounds) {
            NavigationStack {
                SoundMachineCustomSoundsView(player: player) { showsYourSounds = false }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .tint(.batonOrange)
        }
        #endif
        .alert("Save Mix", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Save") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A name for these \(player.layers.count == 1 ? "sound" : "\(player.layers.count) sounds").")
        }
        .alert("Replace \(replacing?.name ?? "")?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } })) {
            Button("Replace") {
                if let mix = replacing { store.replaceMix(id: mix.id, layers: player.layers) }
                replacing = nil
            }
            Button("Cancel", role: .cancel) { replacing = nil }
        } message: {
            Text("A mix with that name is already saved.")
        }
        .alert("Rename Mix", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let mix = renaming, !store.renameMix(id: mix.id, to: newName) {
                    note = "That name is empty or already used."
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    // MARK: Sounds

    private var soundsSection: some View {
        Section {
            // Tap switches (owner): a tile plays that sound instead of what
            // plays; mixing is Add to Mix below. White, Pink and Brown are one Noise tile.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(SoundMachineChoice.all(available: player.availableSounds)) { choice in
                    let selected = player.layers.contains { choice.contains($0.source) }
                    SoundTile(choice: choice, selected: selected) { player.choose(choice) }
                }
            }
            .padding(.top, 4)
            // The person's own sounds, under the grid so its last row stays full (owner,
            // An internal task): one row by name, not a tile each with the same icon.
            YourSoundsRow(player: player) { showsYourSounds = true }
                .padding(.bottom, 4)
                .listRowSeparator(.hidden)
        } header: {
            Text("Sounds")
        } footer: {
            Text(player.isPlaying
                 ? "Tap a sound to switch to it. To play several together, use Add to Mix."
                 : "Tap a sound to choose it, then Start. To play several together, use Add to Mix.")
        }
    }

    // MARK: The mix

    private var mixSection: some View {
        Section {
            ForEach(player.layers) { layer in
                LayerRow(player: player, layer: layer)
            }
            addToMix
                .disabled(isFull)
                .accessibilityIdentifier("sound-machine-add")
        } header: {
            Text(player.mixName.map { "Mix · \($0)" } ?? "Mix")
        } footer: {
            if isFull { Text("Four sounds at most. Take one out to add another.") }
        }
    }

    /// The choices not in the mix yet. On the iPhone a button with a dialog: a `Menu` that is
    /// a whole row of the sheet's form did not open for a touch on the iOS 27 simulator, while
    /// the layer row's swap menu beside it did. The Mac's popover keeps a menu.
    @ViewBuilder
    private var addToMix: some View {
        #if os(iOS)
        Button {
            addingLayer = true
        } label: {
            Label("Add to Mix", systemImage: "plus.circle")
        }
        .confirmationDialog("Add to Mix", isPresented: $addingLayer, titleVisibility: .visible) {
            ForEach(player.choicesToAdd) { choice in
                Button(player.title(of: choice)) { player.addLayer(choice) }
                    .accessibilityIdentifier("sound-machine-add-\(choice.id)")
            }
            Button("Cancel", role: .cancel) {}
        }
        #else
        Menu {
            ForEach(player.choicesToAdd) { choice in
                Button {
                    player.addLayer(choice)
                } label: {
                    Label(player.title(of: choice), systemImage: choice.symbol)
                }
            }
        } label: {
            Label("Add to Mix", systemImage: "plus.circle")
        }
        #endif
    }

    private var volumeSection: some View {
        Section {
            HStack {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: Binding(get: { player.masterVolume }, set: { player.setMasterVolume($0) }), in: 0 ... 1)
                    .accessibilityLabel("Sound Machine volume")
                    .accessibilityIdentifier("sound-machine-volume")
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
            }
        } header: {
            Text("Volume")
        } footer: {
            Text("Keep it quiet. For a baby, keep the speaker well away from the crib, and prefer a timer to all night.")
        }
    }

    // MARK: How long

    private var durationSection: some View {
        Section {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(SoundMachineEndRule.presets, id: \.self) { rule in
                    chip(rule.chip, selected: player.store.rule == rule) { choose(rule) }
                }
                chip("Until…", selected: isUntilTime) {
                    showsUntilTime = true
                    choose(untilRule)
                }
                if hasAlarm || player.store.rule == .untilAlarm {
                    chip("Alarm", selected: player.store.rule == .untilAlarm) { choose(.untilAlarm) }
                        .disabled(!hasAlarm)
                }
                chip("On", selected: player.store.rule == .keepPlaying) { choose(.keepPlaying) }
            }
            .padding(.vertical, 4)
            if showsUntilTime && isUntilTime {
                DatePicker("Until", selection: $untilTime, displayedComponents: .hourAndMinute)
                    .onChange(of: untilTime) { _, _ in choose(untilRule) }
                    .accessibilityIdentifier("sound-machine-until")
            }
        } header: {
            Text("Play for")
        } footer: {
            Text(durationFooter)
        }
    }

    private var isUntilTime: Bool {
        if case .untilTime = player.store.rule { return true }
        return false
    }

    private var untilRule: SoundMachineEndRule {
        let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: untilTime)
        return .untilTime(hour: parts.hour ?? 7, minute: parts.minute ?? 0)
    }

    private var durationFooter: String {
        if player.isPlaying {
            if player.alarmFellAway { return "The alarm it was waiting for is gone, so it stops in an hour." }
            return "Ends \(SoundMachinePlan.remaining(until: player.endsAt, now: Date()).replacingOccurrences(of: "until ", with: "at ")). It fades out over the last minute, and gives way to an alarm."
        }
        if player.store.rule == .untilAlarm && !hasAlarm { return "No alarm is set, so it plays for an hour." }
        return "It fades out over the last minute, and gives way to an alarm."
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.bordered)
        // The selection ring is the button's own shape, a capsule on both apps. It was a
        // rounded rectangle over the capsule iOS 26 draws, so it sat off the fill's corners
        // (owner, 2026-11-05). The Mac's bordered button is a rounded
        // rectangle unless told otherwise, so the shape is set for both.
        .buttonBorderShape(.capsule)
        .tint(selected ? Color.accentColor : .secondary)
        .overlay {
            if selected {
                Capsule().strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sound-machine-duration-\(title)")
    }

    private func choose(_ rule: SoundMachineEndRule) {
        player.setRule(rule)
    }

    // MARK: Saved mixes

    private var mixesSection: some View {
        Section {
            ForEach(store.mixes) { mix in
                Button {
                    player.load(mix: mix)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mix.name).foregroundStyle(Color.primary)
                            Text(mix.layers.map { player.name(of: $0.source) }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if player.mixName == mix.name { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Rename…") { newName = mix.name; renaming = mix }
                    Button("Delete", role: .destructive) { store.deleteMix(id: mix.id) }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { store.deleteMix(id: mix.id) }
                }
            }
            Button {
                newName = ""
                naming = true
            } label: {
                Label("Save Mix…", systemImage: "plus")
            }
            .disabled(store.mixes.count >= SoundMachinePlan.maxMixes)
            .accessibilityIdentifier("sound-machine-save-mix")
        } header: {
            Text("Saved Mixes")
        } footer: {
            if let note { Text(note) } else if let problem = player.problem { Text(problem) } else if store.mixes.count >= SoundMachinePlan.maxMixes { Text("Twenty mixes at most.") }
        }
    }

    private func save() {
        switch store.saveMix(name: newName, layers: player.layers) {
        case .saved(let mix):
            note = nil
            player.load(mix: mix)
        case .nameTaken(let mix): replacing = mix
        case .emptyName: note = "A mix needs a name."
        case .full: note = "Twenty mixes at most."
        case .noLayers: note = "Add a sound first."
        }
    }

    private func start() {
        player.start(layers: player.layers, rule: player.store.rule, mixName: player.mixName)
    }

    static func defaultUntilTime() -> Date { date(hour: 7, minute: 0) }

    static func date(hour: Int, minute: Int) -> Date {
        Calendar.autoupdatingCurrent.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }
}

/// A sound in the grid, lit while it plays or is in the mix. Noise stands for White, Pink and
/// Brown; its colour is chosen in its row of the mix.
private struct SoundTile: View {
    let choice: SoundMachineChoice
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: choice.symbol).font(.title3)
                Text(choice.title).font(.caption.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 54)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule) // one shape with its selection ring; see `chip`
        .tint(selected ? Color.accentColor : .secondary)
        .overlay {
            if selected {
                Capsule().strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sound-machine-tile-\(choice.id)")
    }
}

/// One layer: its sound (a menu to swap it), White / Pink / Brown for a noise, its volume and
/// its Tone.
private struct LayerRow: View {
    let player: SoundMachinePlayer
    let layer: SoundMachineLayer

    private var choice: SoundMachineChoice { SoundMachineChoice(layer.source) }

    /// "rain", or "noise-brown": an older saved mix can hold two noise layers, so each row's
    /// ids name the colour too. One of the person's sounds is "custom-<uuid>".
    private var rowID: String {
        if let sound = layer.sound, sound.isNoiseColor { return "noise-\(sound.rawValue)" }
        return choice.id
    }

    private var name: String { player.name(of: layer.source) }

    /// What this layer can become: every choice but its own and the other layers', the
    /// person's own sounds included.
    private var swaps: [SoundMachineChoice] {
        player.allChoices.filter { candidate in
            candidate != choice && !player.layers.contains { $0.id != layer.id && candidate.contains($0.source) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    ForEach(swaps) { candidate in
                        Button {
                            player.swap(layer: layer.id, to: candidate)
                        } label: {
                            Label(player.title(of: candidate), systemImage: candidate.symbol)
                        }
                    }
                } label: {
                    Label(name, systemImage: choice.symbol)
                        .font(.body.weight(.medium))
                }
                .accessibilityHint("Changes this layer's sound")
                .accessibilityIdentifier("sound-machine-layer-\(rowID)")
                Spacer()
                if player.layers.count > 1 {
                    Button {
                        player.removeLayer(id: layer.id)
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(name)")
                    .accessibilityIdentifier("sound-machine-remove-\(rowID)")
                }
            }
            if layer.source.isNoiseColor {
                Picker("Noise colour", selection: Binding(get: { layer.sound ?? .pink }, set: { player.setNoiseColor($0, layer: layer.id) })) {
                    ForEach(SoundMachineSound.noiseColors.filter { player.availableSounds.contains($0) }) { color in
                        Text(color.title).tag(color)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("sound-machine-noise-color")
            }
            HStack {
                Text("Volume").font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Slider(value: Binding(get: { layer.volume }, set: { player.setVolume($0, layer: layer.id) }), in: 0 ... 1)
                    .accessibilityLabel("\(name) volume")
            }
            HStack {
                Text("Tone").font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Slider(value: Binding(get: { layer.tone }, set: { player.setTone($0, layer: layer.id) }), in: -1 ... 1)
                    .accessibilityLabel("\(name) tone")
                    .accessibilityValue(layer.tone < -0.05 ? "darker" : layer.tone > 0.05 ? "brighter" : "as made")
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Your Sounds

/// The row under the grid, styled like a tile: "Your Sounds", "Your Sounds · 3", or the name of
/// the one that plays ("Your Sounds · Grandma's Clock") with the selection ring. It opens the
/// list: a sheet on the iPhone, a page of the popover on the Mac (`SoundMachineSheet`).
private struct YourSoundsRow: View {
    let player: SoundMachinePlayer
    let open: () -> Void

    private var label: String {
        if let sound = player.customSoundInMix { return "\(SoundMachineCustomSoundsView.title) · \(sound.name)" }
        let count = player.store.customSounds.count
        return count == 0 ? SoundMachineCustomSoundsView.title : "\(SoundMachineCustomSoundsView.title) · \(count)"
    }

    var body: some View {
        let selected = player.customSoundInMix != nil
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: SoundMachineCustomSoundsView.symbol).font(.body)
                Text(label).font(.caption.weight(.semibold)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule) // the tiles' shape and ring; see `SoundMachineSheet.chip`
        .tint(selected ? Color.accentColor : .secondary)
        .overlay {
            if selected {
                Capsule().strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .accessibilityLabel(label)
        .accessibilityHint(player.store.customSounds.isEmpty ? "Adds a sound of your own" : "Shows your sounds")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("sound-machine-your-sounds")
    }
}

/// The person's own sounds by name: a tap plays one as a tile does, each has Rename and Delete,
/// and Add Sound takes a file or a link. With none yet it opens on Add Sound.
struct SoundMachineCustomSoundsView: View {
    let player: SoundMachinePlayer
    let onDone: () -> Void

    static let title = "Your Sounds"
    static let symbol = "music.note.list"

    @State private var choosingSource = false
    @State private var importingFile = false
    @State private var askingLink = false
    @State private var link = ""
    @State private var renaming: SoundMachineCustomSound?
    @State private var newName = ""
    @State private var deleting: SoundMachineCustomSound?
    @State private var note: String?

    private var store: SoundMachineStore { player.store }
    private var importer: SoundMachineImporter { player.importer }
    private var sounds: [SoundMachineCustomSound] { store.customSounds }

    var body: some View {
        Form {
            if importer.state != .idle {
                SoundMachineImportSection(player: player)
            }
            if sounds.isEmpty {
                addSection
            } else {
                soundsSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle(sounds.isEmpty ? "Add Sound" : Self.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { onDone() }.accessibilityIdentifier("sound-machine-custom-done")
            }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { importer.importFile(url) }
        }
        #else
        // A toolbar in the Mac's popover shows nothing, so the page has its own bar, and its
        // own way back to the Sound Machine.
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Button { onDone() } label: { Label("Sound Machine", systemImage: "chevron.left") }
                    .accessibilityIdentifier("sound-machine-custom-done")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        #endif
        .alert("From a Link", isPresented: $askingLink) {
            TextField("https://", text: $link)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            Button("Add") { importer.importLink(link) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("An https:// link straight to an audio file, such as an MP3, M4A or WAV.")
        }
        .alert("Rename Sound", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let sound = renaming { note = store.renameCustomSound(id: sound.id, to: newName) ? nil : "That name is empty or already used." }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let sound = deleting { player.deleteCustomSound(id: sound.id) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("It also leaves any saved mix it's in.")
        }
    }

    // MARK: Adding

    /// With none yet: the two ways in, and what Baton takes.
    private var addSection: some View {
        Section {
            fromFilesButton
            fromLinkButton
        } footer: {
            Text("A sound at least 20 seconds long; Baton keeps up to the first 10 minutes. It trims silence at the ends, evens out the loudness and joins the end to the start so it loops without a click. A link has to be https:// and point straight at an audio file; YouTube and streaming pages don't work.")
        }
        .disabled(importer.isWorking)
    }

    private var fromFilesButton: some View {
        Button { fromFiles() } label: { Label("From Files", systemImage: "folder") }
            .accessibilityIdentifier("sound-machine-add-from-files")
    }

    private var fromLinkButton: some View {
        Button {
            link = ""
            askingLink = true
        } label: {
            Label("From a Link", systemImage: "link")
        }
        .accessibilityIdentifier("sound-machine-add-from-link")
    }

    /// Add Sound…: a dialog on the iPhone (a form-row `Menu` did not open for a touch, see
    /// `SoundMachineSheet.addToMix`), a menu on the Mac.
    @ViewBuilder
    private var addSound: some View {
        #if os(iOS)
        Button {
            choosingSource = true
        } label: {
            Label("Add Sound…", systemImage: "plus.circle")
        }
        .confirmationDialog("Add Sound", isPresented: $choosingSource, titleVisibility: .visible) {
            Button("From Files") { fromFiles() }.accessibilityIdentifier("sound-machine-add-from-files")
            Button("From a Link") {
                link = ""
                askingLink = true
            }
            .accessibilityIdentifier("sound-machine-add-from-link")
            Button("Cancel", role: .cancel) {}
        }
        #else
        Menu {
            fromFilesButton
            fromLinkButton
        } label: {
            Label("Add Sound…", systemImage: "plus.circle")
        }
        #endif
    }

    private func fromFiles() {
        #if DEBUG
        // A UI test or probe's file in place of the system picker (launch environment only).
        if let file = SoundMachineImporter.debugImportFile {
            importer.importFile(file)
            return
        }
        #endif
        #if os(macOS)
        // An open panel, not `.fileImporter`: the popover this sits in may close when the panel
        // takes the focus, and the importer, not this view, gets the file.
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let importer = importer
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { importer.importFile(url) }
        }
        #else
        importingFile = true
        #endif
    }

    // MARK: The list

    private var soundsSection: some View {
        Section {
            ForEach(sounds) { sound in
                let selected = player.layers.contains { $0.source == sound.source }
                HStack {
                    Button {
                        player.choose(sound.source)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sound.name).foregroundStyle(Color.primary)
                                Text(store.hasFile(for: sound.id) ? SoundMachineCustomSoundsView.length(sound.duration) : "File missing")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(sound.name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    // By id, not name: a name can be anything the person typed (review).
                    .accessibilityIdentifier("sound-machine-custom-\(sound.id.uuidString)")
                    Menu {
                        Button("Rename…") {
                            newName = sound.name
                            renaming = sound
                        }
                        Button("Delete", role: .destructive) { deleting = sound }
                    } label: {
                        Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("More for \(sound.name)")
                    .accessibilityIdentifier("sound-machine-custom-menu-\(sound.id.uuidString)")
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { deleting = sound }
                }
            }
            addSound
                .disabled(importer.isWorking || sounds.count >= SoundMachineCustomSound.limit)
                .accessibilityIdentifier("sound-machine-add-sound")
        } footer: {
            if let note { Text(note) }
            else if sounds.count >= SoundMachineCustomSound.limit { Text("Thirty sounds at most. Delete one to add another.") }
            else { Text("Tap a sound to play it. Add to Mix in the Sound Machine puts it with others.") }
        }
    }

    /// "27 seconds", "4:12".
    static func length(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        return whole < 60 ? "\(whole) seconds" : String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

/// An import under way, ready, or refused: "Preparing…", then the name, the length, Preview,
/// Save and Cancel; or what went wrong.
struct SoundMachineImportSection: View {
    let player: SoundMachinePlayer
    @State private var name = ""

    private var importer: SoundMachineImporter { player.importer }

    var body: some View {
        Section {
            switch importer.state {
            case .idle:
                EmptyView()
            case .working(let message):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(message).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sound-machine-import-status")
                Button("Cancel", role: .cancel) { importer.cancel() }
                    .accessibilityIdentifier("sound-machine-import-cancel")
            case .ready(let prepared):
                TextField("Name", text: $name)
                    .accessibilityIdentifier("sound-machine-import-name")
                    .onAppear { name = prepared.suggestedName }
                    .id(prepared.file)
                Text("\(SoundMachineCustomSoundsView.length(prepared.duration))\(prepared.origin.map { ", from \($0)" } ?? "").\(prepared.wasShortened ? " It was longer than 10 minutes, so Baton kept the start of it." : "")")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    importer.togglePreview()
                } label: {
                    Label(importer.isPreviewing ? "Stop Preview" : "Preview", systemImage: importer.isPreviewing ? "stop.fill" : "play.fill")
                }
                .accessibilityIdentifier("sound-machine-import-preview")
                HStack {
                    Button("Cancel", role: .cancel) { importer.cancel() }
                        .accessibilityIdentifier("sound-machine-import-cancel")
                    Spacer()
                    Button("Save") { importer.save(name: name) }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("sound-machine-import-save")
                }
                .buttonStyle(.borderless)
            case .failed(let message):
                Text(message).foregroundStyle(.secondary)
                    .accessibilityIdentifier("sound-machine-import-status")
                Button("OK") { importer.cancel() }
                    .accessibilityIdentifier("sound-machine-import-ok")
            }
        } header: {
            Text("New Sound")
        } footer: {
            if case .ready = importer.state {
                Text("Preview starts just before the end, so you hear it join the start.")
            }
        }
    }
}

// MARK: - The pill

/// "Rain + Brown · 42 min" while the machine plays, beside the alarm pills: tap opens the
/// sheet, ✕ stops with a short fade.
struct SoundMachinePill: View {
    let player: SoundMachinePlayer
    let open: () -> Void
    var compact = false
    var fillsWidth = false

    var body: some View {
        if player.isPlaying {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 8) {
                    Button(action: open) {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform").foregroundStyle(Color.accentColor)
                            Text(compact ? SoundMachinePlan.remaining(until: player.endsAt, now: context.date) : player.pillText(at: context.date))
                                .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sound Machine, \(player.pillText(at: context.date))")
                    .accessibilityHint("Opens the Sound Machine")
                    .accessibilityIdentifier("sound-machine-pill")
                    Button(action: player.stop) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Sound Machine")
                    .accessibilityIdentifier("sound-machine-pill-stop")
                }
                .padding(.horizontal, compact ? 8 : 14)
                .padding(.vertical, compact ? 4 : 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            }
        }
    }
}

// MARK: - Menus

/// The Sound Machine section of the moon menu and the Mac's menu bar: saved mixes, then the
/// sounds, each starting at once with the remembered duration.
struct SoundMachineMenuItems: View {
    let player: SoundMachinePlayer
    var open: (() -> Void)?
    var titleCase = false

    var body: some View {
        Section("Sound Machine") {
            if player.isPlaying {
                Button(titleCase ? "Stop Sound Machine" : "Stop sound machine", systemImage: "stop.circle") { player.stop() }
            }
            // A saved mix this build can play none of is left out.
            ForEach(player.store.mixes.filter { player.canPlay($0) }) { mix in
                Button(mix.name, systemImage: "square.stack.3d.up") { player.start(mix: mix) }
            }
            // One Noise, in the colour last used, as in the sheet.
            ForEach(SoundMachineChoice.all(available: player.availableSounds)) { choice in
                Button(choice.title, systemImage: choice.symbol) { player.start(choice: choice) }
            }
            // The person's own sounds, by name.
            if !player.store.customSounds.isEmpty {
                Menu(SoundMachineCustomSoundsView.title, systemImage: SoundMachineCustomSoundsView.symbol) {
                    ForEach(player.store.customSounds) { sound in
                        Button(sound.name) { player.start(source: sound.source) }
                    }
                }
            }
            if let open {
                Button(titleCase ? "Sound Machine…" : "Sound machine…", systemImage: "slider.horizontal.3") { open() }
            }
        }
    }
}
