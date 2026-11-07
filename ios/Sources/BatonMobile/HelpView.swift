import BatonPlaybackKit
import BatonSubsonicKit
import MarkdownUI
import SwiftUI

/// In-app Help: the same HELP.md and FAQ.md the repo root carries and the website
/// publishes, copied into the bundle by a prebuild step so they can never drift from the
/// docs we actually edit.
///
/// This used to render all 1,559 lines of HELP.md as a single `Markdown(text)` in a
/// ScrollView. Two things followed. Finding anything meant scrolling past everything, and
/// the guide's own Contents list — which is real Markdown, `[Getting connected](#getting-connected)`
/// — did nothing at all when tapped, because no renderer resolves in-document anchors on
/// its own and nothing here handled them.
///
/// Now it is a contents list of topics, each pushing its own short screen. The back button
/// is the return to contents, which is why there is no custom control for it: a phone
/// already has one, and inventing a second would be the wrong answer to "avoid long
/// scrolling". `HelpGuide` does the splitting, so these are the same topics the Mac's
/// Help window lists.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var topics: [HelpGuide.Topic] = []
    @State private var query = ""
    /// The stack is owned here rather than inherited, so a deep link can push a topic by
    /// appending to it. Both entry points — the Help & FAQ row and a Settings footer's
    /// "Learn more" — present this modally for the same reason: a pushed Help that also
    /// wanted to push its own topics needed two navigation destinations for one type in
    /// one stack, and SwiftUI honours whichever it likes.
    @State private var path: [HelpGuide.Topic] = []
    /// Set by anything that wants Help opened at a particular place — a Settings row's
    /// "Learn more", or the Mac's Help menu on the other platform.
    @AppStorage(HelpGuide.requestedTopicKey) private var requestedTopic = ""

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(HelpGuide.Kind.allCases, id: \.self) { guide in
                    let matching = shown.filter { $0.guide == guide }
                    if !matching.isEmpty {
                        Section(guide == .help ? "Guide" : "FAQ") {
                            ForEach(matching) { topic in
                                NavigationLink(value: topic) { topicRow(topic) }
                            }
                        }
                    }
                }
                if shown.isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Help")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search help")
            .searchKeyboardDismissal()
            .navigationDestination(for: HelpGuide.Topic.self) { topic in
                HelpTopicView(topic: topic, topics: topics) { path.append($0) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .task {
            topics = HelpGuide.topics(help: Self.markdown("HELP"), faq: Self.markdown("FAQ"))
            consumeDeepLink()
        }
        .onChange(of: requestedTopic) { _, _ in consumeDeepLink() }
    }

    /// What the contents and the search list: the phone's topics and the shared ones.
    ///
    /// `topics` keeps the Mac-only sections too, so a link into one still opens. What it
    /// drops from the list is the table of Command-key shortcuts, and the rest of a guide
    /// written for a machine this reader is not holding.
    private var listedTopics: [HelpGuide.Topic] {
        topics.filter { $0.audience.includes(.iphone) }
    }

    private var shown: [HelpGuide.Topic] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? listedTopics : HelpGuide.ranked(listedTopics, query: trimmed)
    }

    /// The heading, with the section it belongs to under it. One line each, because four
    /// rows reading "Shared settings between your d…" are a contents list you cannot
    /// navigate.
    @ViewBuilder
    private func topicRow(_ topic: HelpGuide.Topic) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(topic.title)
            if let parent = topic.parentTitle {
                Text(parent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Opens the requested topic, then clears the request so re-opening Help doesn't
    /// silently jump there again.
    private func consumeDeepLink() {
        guard !requestedTopic.isEmpty, !topics.isEmpty else { return }
        if let target = HelpGuide.topic(for: requestedTopic, in: topics) {
            path = [target]
        }
        requestedTopic = ""
    }

    static func markdown(_ resource: String) -> String {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "This guide didn't make it into this build." }
        return text
    }
}

/// One topic. Short enough to read without hunting, and its links work.
private struct HelpTopicView: View {
    let topic: HelpGuide.Topic
    /// Needed to resolve a link to another section into something to push.
    let topics: [HelpGuide.Topic]
    /// Pushing is the stack owner's job, so a followed link lands in the same history
    /// the back button walks.
    let follow: (HelpGuide.Topic) -> Void

    var body: some View {
        ScrollView {
            Markdown(topic.body)
                .markdownTextStyle(\.text) { FontSize(15) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(topic.title)
        .navigationBarTitleDisplayMode(.inline)
        // The guides cross-reference each other constantly. Left to the system these
        // open Safari at a URL that doesn't exist, or do nothing at all.
        .environment(\.openURL, OpenURLAction { url in
            // Through `HelpGuide`, because an anchor names the heading alone
            // (`#turning-it-on-on-the-mac`) while a subsection's slug carries its parent.
            // Matching on the slug alone missed nine links in the shipped guides.
            guard let slug = HelpGuide.anchorSlug(from: url),
                  let target = HelpGuide.topic(for: slug, in: topics)
            else { return .systemAction }
            follow(target)
            return .handled
        })
    }
}

/// What's New — one card per release, newest first.
///
/// This drew one large card per *change*, each with its own gradient tile, which made five
/// lines of news into a page of scrolling. The Mac has always done it the other way: a card
/// per release, a headline sentence, then a tight list where each line carries a small
/// New / Improved / Fixed tag. Same structure here now.
///
/// The notes themselves were also three releases stale — the screen said "Baton 0.3.5" over
/// a list describing 0.3.0 — which is exactly the rot `WhatsNewFreshnessTests` was written
/// to stop on the Mac. The phone now has the same guard.
struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    static let currentVersion = Bundle.main
        .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    /// Last version whose notes were shown. Empty on a fresh install, which is
    /// why a first launch shows nothing — a new user needs onboarding, not a
    /// changelog.
    static let lastShownKey = "baton.whatsNew.lastShownVersion"

    private static var lastShown: String {
        get { BatonStorage.defaults.string(forKey: lastShownKey) ?? "" }
        set { BatonStorage.defaults.set(newValue, forKey: lastShownKey) }
    }

    /// The decision, as a pure function, so it can be proven without a launch.
    ///
    /// An empty `lastShown` still means "show nothing", but it can now only be empty for
    /// the length of one launch: `stampInstalledVersion()` fills it in the first time the
    /// app ever runs. Before that it stayed empty for ever, so an App Store install never
    /// saw the automatic sheet on any later update.
    static func shouldShow(lastShown: String, current: String) -> Bool {
        !lastShown.isEmpty && lastShown != current
    }

    /// DEBUG only: launch as if updated from this version, so What's New wants the launch
    /// sheet, without writing the marker (a written one would follow every later test on the
    /// simulator). Environment, never a launch argument.
    static let upgradedFromArgument = "uitestWhatsNewUpgradedFrom"

    static var shouldShow: Bool {
        #if DEBUG
        if let from = ProcessInfo.processInfo.environment[upgradedFromArgument], !from.isEmpty {
            return shouldShow(lastShown: from, current: currentVersion)
        }
        #endif
        return shouldShow(lastShown: lastShown, current: currentVersion)
    }

    /// Records the version a fresh install started on, so a later update has something to
    /// compare against.
    ///
    /// Called once at launch. It deliberately does **not** show anything: the version being
    /// stamped is the one already running, so `shouldShow` stays false until the next
    /// update. Anyone upgrading from a build that never stamped is in the same position as
    /// a fresh install — the stamp lands now and the *next* release is the first they see.
    static func stampInstalledVersion(_ defaults: UserDefaults = BatonStorage.defaults) {
        guard (defaults.string(forKey: lastShownKey) ?? "").isEmpty else { return }
        defaults.set(currentVersion, forKey: lastShownKey)
    }

    /// The sheet has been seen. Called on dismissal however it was dismissed — a swipe used
    /// to leave the key untouched, so the sheet came back on every single launch.
    static func markShown() { lastShown = currentVersion }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.releases) { release in
                        ReleaseCard(release: release, isLatest: release.id == Self.releases.first?.id)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
            }
            .navigationTitle("What's New")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { Self.markShown(); dismiss() }
                }
            }
        }
    }

    /// One release: header, headline, then the itemised list.
    private struct ReleaseCard: View {
        let release: ReleaseNote
        let isLatest: Bool

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Version \(release.version)").font(.headline)
                    if isLatest {
                        Text("LATEST")
                            .font(.caption2.weight(.bold))
                            .tracking(0.5)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green, in: Capsule())
                    }
                    Spacer()
                    Text(release.date).font(.caption).foregroundStyle(.secondary)
                }
                Text(release.highlight)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(release.changes) { change in
                        HStack(alignment: .top, spacing: 10) {
                            // Was 9pt pinned into .frame(width: 58): it neither scaled with
                            // the text size nor had room to wrap, so at accessibility sizes
                            // the kind read as a clipped fragment. .caption2 scales, and the
                            // column sizes itself instead of being told a point width.
                            Text(change.kind.label.uppercased())
                                .font(.caption2.weight(.bold))
                                .tracking(0.4)
                                .foregroundStyle(tint(for: change.kind))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 3)
                            Text(change.text)
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
        }

        /// Same three colours the Mac uses, so a "Fixed" line looks like a "Fixed" line
        /// whichever app you read it in.
        private func tint(for kind: ReleaseNote.Kind) -> Color {
            switch kind {
            case .added: .green
            case .improved: .blue
            case .fixed: .orange
            }
        }
    }

    /// Newest first. `WhatsNewFreshnessTests` fails when the top entry falls behind the
    /// shipping version — this list sat at 0.3.0 while 0.3.5 was on people's phones.
    static let releases: [ReleaseNote] = [
        ReleaseNote(
            version: "1.5.39",
            date: "November 2026",
            highlight: "Shared songs open sooner.",
            changes: [
                .init(.fixed, "A song you share to Baton while Add Music is open now opens as soon as you close it, instead of the next time you come back to Baton."),
                .init(.fixed, "When the Baton server cannot save a song you add, it now gives the real reason, such as a folder it may not write to or a full disk."),
            ]
        ),
        ReleaseNote(
            version: "1.5.38",
            date: "November 2026",
            highlight: "Smaller fixes.",
            changes: [
                .init(.fixed, "Opening an audio file from Files while Add Music is already open no longer interrupts the track being added; the new one waits its turn."),
                .init(.fixed, "The share server's place in Settings is named correctly everywhere: Settings, Sharing, Share Server."),
            ]
        ),
        ReleaseNote(
            version: "1.5.37",
            date: "November 2026",
            highlight: "Your own sounds, and your own tracks.",
            changes: [
                .init(.added, "The Sound Machine takes your own sounds. Tap Your Sounds under the others to add one from Files or from a link to an audio file. Baton trims the silence, evens out the loudness and makes it loop without a click, and it plays and mixes like Rain or Fan."),
                .init(.added, "Add a track from Files or from a link with the + in Library, or open an audio file in Baton from Files or the share sheet. With your Baton server set up for it, the track goes into your music library; otherwise it stays on this iPhone, under On This iPhone."),
            ]
        ),
        ReleaseNote(
            version: "1.5.36",
            date: "November 2026",
            highlight: "The Sound Machine from Home.",
            changes: [
                .init(.added, "A Sound Machine button sits beside Settings at the top of Home, so you can start a sound with no music playing."),
                .init(.improved, "The timer's time buttons are now pill-shaped, and the ring around the chosen one follows them."),
            ]
        ),
        ReleaseNote(
            version: "1.5.35",
            date: "November 2026",
            highlight: "A neater Sound Machine.",
            changes: [
                .init(.improved, "The ring around the chosen sound and time now follows the button's rounded shape."),
            ]
        ),
        ReleaseNote(
            version: "1.5.34",
            date: "November 2026",
            highlight: "How long comes first in the Sound Machine.",
            changes: [
                .init(.improved, "The Sound Machine's sheet now opens on how long to play, with the sounds below it."),
            ]
        ),
        ReleaseNote(
            version: "1.5.33",
            date: "November 2026",
            highlight: "Nine more sounds in the Sound Machine.",
            changes: [
                .init(.added, "Lake, Sea Cave, Underwater, Shower, Summer Night, Snowstorm, Wind Chimes and Clock, all from real recordings."),
                .init(.added, "Hair Dryer, a bright, steady rush of air."),
            ]
        ),
        ReleaseNote(
            version: "1.5.32",
            date: "November 2026",
            highlight: "Seven new sounds in the Sound Machine.",
            changes: [
                .init(.added, "Forest, Frogs, Rain on a tent, Cat Purr, Dryer, Airplane and an Intercity train, all from real recordings."),
            ]
        ),
        ReleaseNote(
            version: "1.5.31",
            date: "November 2026",
            highlight: "Thunder you can hear, and a steam train.",
            changes: [
                .init(.improved, "Thunder now rolls over the rain, loud enough to hear on a phone and soft enough to sleep through."),
                .init(.improved, "Train is a steam train with a steady chuff and clack."),
            ]
        ),
        ReleaseNote(
            version: "1.5.30",
            date: "November 2026",
            highlight: "A real fan in the Sound Machine.",
            changes: [
                .init(.improved, "Fan is now a recording of a real box fan."),
            ]
        ),
        ReleaseNote(
            version: "1.5.29",
            date: "November 2026",
            highlight: "Real sounds in the Sound Machine.",
            changes: [
                .init(.added, "Rain, Thunder, Ocean, Stream, Waterfall, Fireplace, Crickets, Wind and Train, from real recordings."),
                .init(.improved, "Tap a sound to switch to it, and use Add to Mix to play up to four together."),
                .init(.improved, "White, Pink and Brown share one Noise tile. Brown is deeper, and Fan sounds like a fan."),
            ]
        ),
        ReleaseNote(
            version: "1.5.28",
            date: "November 2026",
            highlight: "A Sound Machine for sleep.",
            changes: [
                .init(.added, "Sound Machine plays white, pink or brown noise or a fan, alone or mixed up to four layers, for a set time, until a time you choose or until your next alarm, then fades out."),
                .init(.added, "Open it from the player, or start it with Siri, Shortcuts or a Control Center switch. The Lock Screen shows the time left and stops it."),
            ]
        ),
        ReleaseNote(
            version: "1.5.27",
            date: "October 2026",
            highlight: "Album artwork in shared music.",
            changes: [
                .init(.fixed, "New song links keep available album artwork, including WebP and large covers."),
                .init(.fixed, "Music Friend follows find-and-play requests and reports when playback did not start."),
            ]
        ),
        ReleaseNote(
            version: "1.5.26",
            date: "October 2026",
            highlight: "Your searches are remembered.",
            changes: [
                .init(.fixed, "Live searches now appear in Recent Searches without pressing the keyboard's Search key, including searches with no matches. Your recent queries remain available after relaunch."),
            ]
        ),
        ReleaseNote(
            version: "1.5.25",
            date: "October 2026",
            highlight: "One link when you share.",
            changes: [
                .init(.fixed, "Sharing a song, mixtape, collection or book no longer repeats its link in the message. Your optional note is kept."),
            ]
        ),
        ReleaseNote(
            version: "1.5.24",
            date: "October 2026",
            highlight: "The full player, for shared music too.",
            changes: [
                .init(.fixed, "Shared songs and mixtapes use the full-player layout, with Up Next and sharing details kept below the playback controls."),
            ]
        ),
        ReleaseNote(
            version: "1.5.23",
            date: "October 2026",
            highlight: "Private testing for received links.",
            changes: [
                .init(.fixed, "Open in browser hands received links directly to iOS."),
            ]
        ),
        ReleaseNote(
            version: "1.5.22",
            date: "October 2026",
            highlight: "Private testing for shared links.",
            changes: [
                .init(.fixed, "Open in browser sends the received link to your browser."),
            ]
        ),
        ReleaseNote(
            version: "1.5.21",
            date: "October 2026",
            highlight: "Internal testing for opening shared music.",
            changes: [
                .init(.fixed, "Shared song and mixtape links wait for the app's window before opening."),
            ]
        ),
        ReleaseNote(
            version: "1.5.20",
            date: "October 2026",
            highlight: "Internal testing for changing a book's voice.",
            changes: [
                .init(.fixed, "Changing a book's narrator keeps your place when you press Resume."),
            ]
        ),
        ReleaseNote(
            version: "1.5.19",
            date: "October 2026",
            highlight: "Internal testing for book progress across devices.",
            changes: [
                .init(.fixed, "Books show the place or Finished status received from your other device. Resume checks for a newer place before continuing."),
                .init(.fixed, "Settings sync cleans up reliably on iOS 18."),
            ]
        ),
        ReleaseNote(
            version: "1.5.18",
            date: "October 2026",
            highlight: "Internal testing for the Books file picker.",
            changes: [
                .init(.fixed, "Import a File opens the file picker from Books on iOS 18."),
            ]
        ),
        ReleaseNote(
            version: "1.5.17",
            date: "October 2026",
            highlight: "Internal testing for unlocking protected settings.",
            changes: [
                .init(.improved, "Protected settings support authentication through a paired Mac during iPhone Mirroring, with a passcode option."),
            ]
        ),
        ReleaseNote(
            version: "1.5.16",
            date: "October 2026",
            highlight: "Internal testing for document imports.",
            changes: [
                .init(.improved, "Private diagnostics help investigate document imports without recording document content or addresses."),
            ]
        ),
        ReleaseNote(
            version: "1.5.15",
            date: "October 2026",
            highlight: "Optional servers have their own setup in Settings.",
            changes: [
                .init(.added, "Settings now has a Baton server row for the address and token used by books, shared settings and files, independent of the Music Friend's route."),
                .init(.improved, "Sharing needs your own HTTPS share server. Until you enter one under Settings, Sharing, Share server, nothing is uploaded. Links friends send you still work, and earlier links can still be revoked."),
                .init(.improved, "Books and Clippings explain when a Baton server is not set up. Notification permission is requested only after your current server accepts registration; self-hosted servers deliver books on refresh."),
                .init(.added, "Help and FAQ explain the optional servers and how to set them up."),
            ]
        ),
        ReleaseNote(
            version: "1.5.14",
            date: "October 2026",
            highlight: "Voice input recovers when the microphone isn't ready.",
            changes: [
                .init(.fixed, "If the microphone changed or wasn't ready when you started talking to Baton, it now asks you to try again instead of stopping without a word."),
            ]
        ),
        ReleaseNote(
            version: "1.5.13",
            date: "October 2026",
            highlight: "Tapping Chapter 1 is ready opens your book.",
            changes: [
                .init(.fixed, "Tapping the Chapter 1 is ready notice now opens the book in Library, and the import screen you made it from closes. Before, Baton could close itself, then open on the import screen again. An import you haven't sent yet stays where it was."),
            ]
        ),
        ReleaseNote(
            version: "1.5.12",
            date: "October 2026",
            highlight: "Chapter 1 is ready can reach a locked phone.",
            changes: [
                .init(.added, "A Baton server that can send notifications now tells your phone the moment chapter 1 of a new audiobook is ready, even with the phone locked. The notice says only that a chapter is ready; the book's title stays between your phone and your server."),
                .init(.fixed, "The import screen no longer promises chapter 1 in a minute or two on a phone that's been put away. Without a server notice, it arrives when iOS next lets Baton check, or when you open Baton."),
            ]
        ),
        ReleaseNote(
            version: "1.5.11",
            date: "October 2026",
            highlight: "Ended album and playlist links keep their song count.",
            changes: [
                .init(.fixed, "An album or playlist link you ended still shows how many songs it had in Shared Links, instead of 0 songs."),
            ]
        ),
        ReleaseNote(
            version: "1.5.10",
            date: "October 2026",
            highlight: "Downloads and podcasts pick up where you left off.",
            changes: [
                .init(.fixed, "A downloaded song or podcast you come back to now plays from the place you stopped. Before, it could start again from the beginning while the clock showed your old place."),
                .init(.fixed, "With an alarm set, its reminder no longer covers the box where you ask Music Friend for music."),
                .init(.improved, "Disconnect and delete my data now keeps your downloaded books when Keep downloads is on, the same as your downloaded music."),
                .init(.improved, "Baton never sends your home server's password over an unprotected connection to an address on the internet."),
                .init(.fixed, "Pairing with your Mac works again after a mistyped or expired code, and the camera always turns off when you close the scanner."),
                .init(.fixed, "A shared song that fails to upload is tried again a little later instead of being given up."),
            ]
        ),
        ReleaseNote(
            version: "1.5.9",
            date: "October 2026",
            highlight: "Share a whole album or playlist as one link.",
            changes: [
                .init(.added, "Choose Share… on an album or a playlist to send it as one link: from the ⋯ menu on an album, the share button on a playlist, or by touching and holding either. Your friend plays it in any browser, with no app and no account: the cover, every song, and shuffle and repeat for a playlist. Switch off songs to leave out, reorder a playlist, and choose how many people can listen."),
                .init(.improved, "In Liked, select two or more songs and tap Share…, with no 12-song limit. A few short songs still go as a mixtape, and more go as one playlist link."),
                .init(.improved, "Help and the FAQ are rewritten in plain English and checked against the app, with a list of contents at the top and links between related answers."),
            ]
        ),
        ReleaseNote(
            version: "1.5.8",
            date: "October 2026",
            highlight: "Alarms that wake you gently.",
            changes: [
                .init(.added, "Turn on Gentle Wake for an alarm and it starts quiet. The alarm sound climbs to full over its first 20 seconds, and when you tap Play or open Baton the song rises to your volume over 30 seconds, never louder than you set it. Change Baton's volume yourself and it stays where you put it."),
            ]
        ),
        ReleaseNote(
            version: "1.5.7",
            date: "October 2026",
            highlight: "Alarms and timers ring with the song you chose.",
            changes: [
                .init(.improved, "An alarm or timer now rings with the first 29 seconds of the song you picked, on the Lock Screen too. Open Baton from the alert and the whole song plays from the start. If Baton can't get the song in time, you hear Baton's chime instead of the iPhone's alarm sound."),
                .init(.fixed, "Songs streamed from your server work as alarm sounds now, not just downloads and books."),
                .init(.improved, "What to Play lists the last 50 songs you played, newest first and each once, with a ten-second preview on every row. Browse sits above them so it stays in reach."),
                .init(.improved, "A timer and an alarm can be set at the same time. Each gets its own pill above the player, one above the other, and each ✕ cancels only its own."),
                .init(.fixed, "The timer and alarm pills are exactly as wide as the player and tab bar below them."),
                .init(.added, "Share a whole book as one link. Long-press a book, choose Share… and pick The whole book: your friend plays every chapter in any browser, with no app and no account, and can follow the words if you include the text."),
                .init(.fixed, "A Make Audiobook that finishes after you cancel it no longer closes the import screen of the next document."),
            ]
        ),
        ReleaseNote(
            version: "1.5.6",
            date: "October 2026",
            highlight: "Alarm and Timer in two taps, from the player, and they wake you into it.",
            changes: [
                .init(.improved, "Set a timer or an alarm from the clock beside the sleep timer in the player, or from any song, album, playlist or book menu. Tap 5, 10, 15 or 30 minutes or an hour and Start, or pick a time like 7:00 tomorrow and Save. Your alarms are listed right there, so Settings no longer holds them."),
                .init(.added, "Choose what plays from anything in your library, with nothing playing: search songs, albums, playlists, books and radio, or pick from Recently Played. A round button on each row plays ten seconds of it first."),
                .init(.added, "A pill above the player counts the timer down, or shows tomorrow's alarm, with a tap to change it and an ✕ to cancel."),
                .init(.fixed, "When a timer or alarm goes off, a full-screen ring comes up over whatever you were doing, Settings included. Keep playing, open player takes you straight to the player; Snooze waits nine minutes; Stop pauses."),
                .init(.fixed, "When you change a book's voice, you hear the new voice as soon as it is made, without restarting Baton. A chapter that is playing carries on from about the same place."),
            ]
        ),
        ReleaseNote(
            version: "1.5.5",
            date: "October 2026",
            highlight: "Baton follows your iPhone's appearance on new installations.",
            changes: [
                .init(.fixed, "New installations start with System appearance. Your saved Light or Dark choice stays unchanged."),
            ]
        ),
        ReleaseNote(
            version: "1.5.4",
            date: "October 2026",
            highlight: "Alarm and Timer, like the Clock app's, that wake you with Baton.",
            changes: [
                .init(.added, "Set an alarm that plays a song, playlist, album or book. Long-press a song and choose Set Alarm…, or use the moon menu in the player. Pick the time, repeat days, a label and Snooze; Settings, Alarms & Timer lists them with a switch each."),
                .init(.added, "Start Timer… counts down and then plays what you chose, with Pause, Resume and Cancel."),
                .init(.added, "On iOS 26 your alarm rings as a real alarm on the Lock Screen, with the iPhone's alarm sound. Tap Play, or open Baton, and your track starts. On earlier iOS versions it arrives as a notification with Baton's chime."),
            ]
        ),
        ReleaseNote(
            version: "1.5.3",
            date: "October 2026",
            highlight: "A new musical-note icon for Baton.",
            changes: [
                .init(.improved, "Baton has a distinct note icon with light, dark and tinted Home Screen appearances. Your in-app theme stays independent."),
            ]
        ),
        ReleaseNote(
            version: "1.5.2",
            date: "October 2026",
            highlight: "Send a mixtape, songs your friends send now open in Baton, and Play turns into Pause while a collection is playing.",
            changes: [
                .init(.added, "Share a mixtape. In Library, open Liked, tap Select, pick 2 to 12 songs and tap Share Mixtape. Put them in order, add a note and pick how long the link lasts. Your friend gets one link that plays them in order, in a browser or in Baton, and a mixtape someone sends you opens in Baton too."),
                .init(.added, "When a friend sends you a Baton song link, it opens in Baton. Play it right there, tap Find in my library to play your own copy, and after half a minute send a reaction back."),
                .init(.improved, "The Play button on an album, artist, genre, mix, playlist or folder now says Pause while that collection is playing and Resume while it is paused, so one button stops and starts it. Their menus, Clippings and Later work the same way."),
                .init(.fixed, "Play starts a collection in order and Shuffle starts it shuffled, on every screen. The Shuffle button beside Play lights up only while that collection is shuffling, and turning shuffle off goes back to the collection's own order."),
                .init(.fixed, "Songs you add to the queue or play next while shuffling are still there when you turn shuffle off."),
                .init(.added, "Books have covers. An EPUB keeps its own, and for any other book you can find one on Open Library, make one from the title and author, or choose a picture. The cover shows on the Lock Screen and in Control Center too, and follows the book to your Mac."),
                .init(.improved, "On a book's screen, the main button and the chapter that's playing say Pause or Resume and control the player directly, and how much you've heard moves as you listen."),
                .init(.fixed, "Read Along keeps up with a chapter Baton picked up where you left off, and a sentence you tap lights up straight away."),
                .init(.improved, "A book your Mac made and sent to your Baton server now says Made on your Mac."),
                .init(.fixed, "The radio's on-air banner shows its Pause and Stop buttons in full again."),
            ]
        ),
        ReleaseNote(
            version: "1.5.1",
            date: "October 2026",
            highlight: "Clearer names for your two servers, everywhere.",
            changes: [
                .init(.fixed, "The message shown when no music server is connected now points to Settings, Music server, and the Mac's pairing hint names it the same way."),
                .init(.added, "Choosing a narrator now offers every voice your Baton server has, not only the suggested ones. Open All voices for the full list, grouped by accent and gender with names like Heart, American, female, search it, and tap play on any voice to hear it. Change Voice uses the same list."),
                .init(.improved, "Baton remembers the narrator you last chose for each language and starts the next book in that language on it."),
                .init(.added, "Books is a new section in your Library. Each book made from a document has a row with its author, how far along you are and where it was made, and tapping it opens the book: its chapters, Play or Resume, Read Along, Change Voice and where its audio is kept."),
                .init(.improved, "Clippings now holds only the readings you keep, which play one after another. A book you import from Files, the share sheet or the + menu on Books lands in Books."),
            ]
        ),
        ReleaseNote(
            version: "1.5",
            date: "October 2026",
            highlight: "Read along with a book, and pick it up where you left off on your phone or your Mac.",
            changes: [
                .init(.improved, "Baton now names its two servers plainly: your music server, where your library lives, and your Baton server, which makes books and keeps your place and settings in step between your devices. Settings links to a short explanation of both."),
                .init(.added, "Read along: while a book plays, tap the book button in the player to follow the text with the sentence you are hearing highlighted, and tap any sentence to listen from there."),
                .init(.added, "Books and podcasts share one speed, from 0.75x to 2x with the voice's pitch kept, and the sleep timer can stop at the end of a chapter so Play carries on with the next."),
                .init(.added, "The sleep timer is now in Clippings too. While something plays, tap the moon at the top of the screen, and once it is set it shows the time left or End of chapter."),
                .init(.improved, "In Clippings, the clipping or chapter you are listening to now shows the playing bars, just like a song in a list, and the bars hold still while it is paused. A book shows them while one of its chapters plays."),
                .init(.fixed, "A sleep timer set for a number of minutes now stops playback even when the next clipping or chapter begins while the sound is fading out."),
                .init(.added, "Pick a book up after a day away and Baton offers a short Previously recap of what you have heard, never past where you stopped, in a different voice before the book carries on. It also works when your phone reaches a model only through your Baton server, and Baton asks before sending chapters to a cloud model."),
                .init(.added, "When you import a book, choose its narrator from the voices your Baton server offers: Heart, or Emma for British English, plus two more, each one you can hear first."),
                .init(.added, "Change Voice in a book's menu has your Baton server make the whole book again in another narrator's voice. Each chapter plays in its old voice until the new one arrives, you keep your place, and a voiced cast stays as it is."),
                .init(.improved, "Play on a book now picks up at the chapter and the moment you last heard, whether you were listening on your phone or your Mac. Tapping a chapter still starts that chapter."),
                .init(.improved, "Finishing a book on your phone marks it finished everywhere."),
                .init(.added, "A book made on your Baton server from your Mac now shows up in Clippings on your iPhone without importing it again, and Play picks up where you stopped on the Mac."),
                .init(.improved, "Your place in a book now reaches your other devices within seconds of pausing or stopping, and a finished book you start again picks up where you left off."),
                .init(.improved, "Play on a book now checks your other device's place first, even if Baton stayed open."),
                .init(.improved, "Remove from this iPhone now leaves the book on your Baton server for your Mac. Delete Everywhere still deletes it there too."),
                .init(.fixed, "A book now plays all its chapters in order, even when only the first was on your phone when you pressed Play. The next chapter comes down while the one before it plays, Baton waits for a chapter still being made, and a chapter that cannot come stops the book there and says why."),
                .init(.fixed, "Tapping a clipping plays the clippings after it, without the chapters of your books."),
                .init(.fixed, "A book or podcast set to a faster or slower speed keeps it after Next, instead of going back to 1x for the following chapter."),
                .init(.fixed, "After pressing Next, a book's last chapter no longer plays a second time when it ends."),
                .init(.fixed, "The Chapter 1 is ready notification now arrives exactly once, also while Baton is in the background."),
                .init(.fixed, "Signing out now also clears a shared document that was still waiting for the import screen, so it no longer comes back afterwards."),
                .init(.fixed, "Books made on your Baton server no longer give two words the same sound once the Baton server is updated. One book read neighbourhood as Netherfield."),
            ]
        ),
        ReleaseNote(
            version: "1.4",
            date: "October 2026",
            highlight: "Share a document to Baton from other apps, and manage the space your books take.",
            changes: [
                .init(.added, "Share a PDF, an EPUB, a web page, or a text or Markdown file to Baton from another app's share sheet, Safari included, and it opens on the import screen."),
                .init(.added, "Documents are on for everyone now. If you have no use for them, turn off Documents in Settings and they disappear at once."),
                .init(.added, "When your home server cannot make books, the import screen offers Send to my Mac, and Baton on your Mac makes the book instead. With no home server at all, it suggests AirDropping the file or link to your Mac."),
                .init(.added, "Remove Download frees a book's space and keeps your place. Download Again or Render Again brings the audio back, and a deleted book waits in Recently Removed for a week. Settings, Documents, Storage shows what each book takes and holds the cleanup rules. Nothing is removed until you choose a rule."),
                .init(.added, "At most once a week, Clippings may suggest removing the download of a book you finished. Answer Keep or Remove, or Always Do This to make it a rule."),
                .init(.improved, "Deleting a book now removes it from your home server too, whichever choice you make, so it stops taking space there."),
                .init(.improved, "Settings, Documents now explains that your home server makes every book with its own voice server, and what that needs."),
                .init(.improved, "Searching Clippings stays quick with long books, and it ignores accents, so cafe finds Café."),
                .init(.fixed, "A document handed to Baton while another screen is open, What's New included, now always reaches the import screen."),
                .init(.fixed, "When a link cannot be imported, the message talks about the link rather than a file."),
            ]
        ),
        ReleaseNote(
            version: "1.3",
            date: "October 2026",
            highlight: "Turn a document into an audiobook from your phone.",
            changes: [
                .init(.added, "Open a PDF, EPUB, web page, text or Markdown file in Baton from Files or the share sheet, or import a file or a link from Clippings. Baton reads it into chapters, shows what it found, and lets you hear the narrator before you commit."),
                .init(.added, "Make Audiobook sends the book to your home server, which narrates it chapter by chapter. Each chapter lands in Clippings as soon as it is ready, and a notification tells you when the first one is there."),
                .init(.added, "Books have their own rows in Clippings: see how far along a book is, play from any chapter, stop a book that is still being made, or delete one you are done with."),
                .init(.fixed, "Settings shared between your Mac and your phone are no longer re-published by a device that merely received them, and a fresh install no longer clears settings it never held."),
            ]
        ),
        ReleaseNote(
            version: "1.2",
            date: "October 2026",
            highlight: "Send a friend a song they can play in their browser.",
            changes: [
                .init(.added, "Share a song using a temporary encrypted link. Add a note, choose when it expires, and let your friend listen in their browser and send a reaction."),
                .init(.added, "Manage your links in Shared Links: copy a link again, see listening counts, extend it or revoke it."),
            ]
        ),
        ReleaseNote(
            version: "1.1",
            date: "September 2026",
            highlight: "The first update since Baton arrived on the App Store, carrying everything the TestFlight builds have had since launch.",
            changes: [
                .init(.improved, "Coming from the App Store, this update brings the whole of 1.0.1 through 1.0.13 with it: clippings that agree with your Mac about their names and their deletions, deleting a clipping from the player itself, removing a download from the track you are looking at, and settings you change on your Mac arriving here while the app is open. The cards below say what each one changed."),
                .init(.added, "After three separate days on which you actually played something, Baton asks once whether you would rate it on the App Store. It waits twenty seconds into a track, so the question never lands on the tap that started the music, and it backs off if you stop or put your phone away."),
                .init(.added, "It asks at most once per version, and never on a day you have not listened to anything. iOS allows any app three of these a year, so it is worth spending carefully."),
                .init(.fixed, "Set up from a Mac now brings your music friend with it. Its settings were always being sent, but this app read them once when it started and never looked again, so the screen kept showing what was here before and you had to type it all in a second time. Your equalizer, your radio bans and your search history were arriving the same way and being ignored the same way."),
                .init(.added, "Setting up from a Mac now tests what it just brought over, on the spot. It checks your music server, your music friend and your scrobbling accounts, tells you which answered, and leaves everything in place if one of them did not. Before, it said how many settings had arrived and left you to find the buttons that would tell you whether any of it worked."),
                .init(.improved, "Because that test really runs, your music friend is ready the moment the setup finishes and its tab is simply there. The commonest reason it will not be is worth knowing: a model host on your home network cannot be reached from mobile data, and the check now says so instead of leaving you guessing."),
                .init(.added, "What you have told your music friend to remember, and what it has learned from you correcting it, now travel with a setup too. Both of them live in files rather than in settings, so neither had ever been carried. Its log of past conversations stays on the device that had them."),
                .init(.added, "You can now see what your music friend remembers about you. Open the Friend Log from the Music Friend screen and there is a list of the things you have told it, each one shown with the sentence you actually said, so you can judge what it took from your words. Swipe to forget one and it goes from your other devices too. Until now those memories were only ever read out to the friend, never shown to you."),
                .init(.added, "Later is on the phone. Press and hold a song or an album to save it, and find everything you saved under Library."),
                .init(.added, "Choosing Light in Settings now gives you a light app. The artwork wash follows the appearance you picked, so text stays readable on every screen."),
                .init(.fixed, "Starting a track no longer throws you back to the Home tab or closes the screen you were on. Home fills in as soon as you connect a server or open the demo, instead of staying mostly empty until the next launch."),
                .init(.fixed, "What's New now appears after an update on phones that installed Baton from the App Store, and stops coming back once you close it."),
                .init(.fixed, "Disconnecting stops the link to your home gateway straight away, and clears search history, podcast subscriptions and the music friend's log along with everything else it already removed. Recordings you saved are deleted with your downloads, and kept when you choose to keep them."),
                .init(.fixed, "Your listening history counts a track once you have actually listened to it, not the moment it starts, which is what the Mac has always done. History recorded by earlier versions keeps its entries."),
                .init(.fixed, "Podcast episodes stored on your server are no longer scrobbled to Last.fm or ListenBrainz as music, and a play those services refuse because the account needs reconnecting is no longer retried forever."),
                .init(.fixed, "The Lock Screen progress bar stops when you pause instead of running on without the music, and widgets go quiet when Baton has not been heard from for a while rather than claiming a song is still playing."),
                .init(.fixed, "A bad sync can no longer wipe podcast subscriptions, the music friend's memories or your clippings on your Mac, and those settings survive an update of the gateway itself. Your play queue, your Later list, your saved servers and your recent searches all survive a damaged file."),
                .init(.fixed, "Baton no longer creates a second playlist, adds the same tracks twice or counts one play twice when the connection drops at the wrong moment. When a screen cannot load it says why, a locked keychain says so instead of claiming no server is configured, and Podcasts and Radio report a rejected sign-in like every other screen."),
                .init(.fixed, "A locked keychain used to look exactly like having no password saved, so a phone that was already set up landed back on the setup screen with no explanation. It now says the keychain is locked, and that typing your password in again will not fix it. Unlock your phone and open the screen again."),
                .init(.fixed, "The Lyrics sheet now tells you when the lookup failed rather than saying the track has no lyrics, and missing album artwork prompts Baton to re-check your sign-in instead of leaving a blank grid."),
                .init(.fixed, "The music friend's microphone turns off when you switch tabs mid-recording, and a permission you granted after a refusal is picked up the next time you open the friend."),
                .init(.fixed, "A crash while Baton was saving its list of downloaded tracks no longer makes the downloaded library read as empty. The files are found again from the notes Baton keeps alongside them."),
                .init(.improved, "Transcribing a long podcast no longer holds the whole episode in memory while it uploads, and the equalizer no longer risks a glitch in the sound while you drag a slider."),
                .init(.fixed, "Asking the music friend to play something no longer starts the music a minute after it told you it could not reach your device, and when its provider refuses a request you see what it actually said."),
                .init(.improved, "Empty screens no longer draw on top of the content behind them at large text sizes, and titles on Home wrap instead of being cut short. The A to Z index stays available at every text size, and the release notes scale with your text too."),
                .init(.improved, "Smaller things. Transcription starts with an empty server address instead of one pointing at the phone itself. The Music Friend settings say what each field is once you have filled it in, the Search tab says what it searches before you type, and the transcript sheet says transcription is not set up when that is the reason. The Engine cost readout is back in Settings. A Baton link that cannot be opened says why, Baton no longer asks you to rate it while you are only trying the demo, and the Privacy Policy link opens batonmusic.app."),
                .init(.improved, "Gapless playback is on by default for anyone who has not changed it. Turn it off in Settings, Sound if you would rather have plain track changes."),
                .init(.fixed, "Disconnect and delete my data now also erases what the music friend remembers about you and what it has learned from your corrections, on your other devices too at their next sync."),
                .init(.fixed, "A sleep timer set to the end of the track now stops the music when gapless is on, instead of letting the next track start."),
                .init(.improved, "Every icon-only control announces itself to VoiceOver, and the artwork accent no longer assumes a dark screen in Light mode."),
                .init(.improved, "Crash reports, when you have turned them on, now reach Baton's own crash service. This is the first build that can report one."),
                .init(.fixed, "Clearing a shared setting now clears it on your Mac too, instead of coming back from it at the next sync. Two devices whose clocks disagree no longer let the one that is ahead win every argument about a setting."),
                .init(.fixed, "Asking the music friend for something like that now means what your own conversation searched for, not what another conversation on your household's gateway looked up most recently."),
                .init(.improved, "A failed API key connection now hints that the server may not offer API key sign-in, if that is why it failed."),
                .init(.fixed, "Baton used to forget when you answered \u{201C}Continue where you left off?\u{201D} with Not now, so it offered the same queue from your Mac every time you opened the app. It now remembers, and asks again only when your Mac saves a different queue."),
                .init(.fixed, "With the experimental audio engine turned on, a song Baton gives up on no longer keeps downloading in the background."),
            ]
        ),
        ReleaseNote(
            version: "1.0.13",
            date: "August 2026",
            highlight: "Changes made on your Mac now arrive while Baton is open, not only when you come back to it.",
            changes: [
                .init(.fixed, "Baton checked for changes from your Mac when it launched and each time you came back to it, and at no other time. Left open, it never checked again, so a clipping renamed on your Mac kept its old name here for as long as you stayed in the app."),
                .init(.improved, "It now checks every ten minutes while it is on screen, and stops when you leave. That is what your Mac has always done."),
            ]
        ),
        ReleaseNote(
            version: "1.0.12",
            date: "August 2026",
            highlight: "A clipping renamed on your Mac arrives here under its new name.",
            changes: [
                .init(.fixed, "Rename a clipping on your Mac before this iPhone has collected it, and it used to arrive under the old name. The name came from the file on your gateway, which was written when the clipping was made and never changed again."),
                .init(.fixed, "That old name was also being sent back, so the rename could come undone on your Mac as well. A clipping already collected under the wrong name stays wrong until you rename it once; after that it sticks."),
            ]
        ),
        ReleaseNote(
            version: "1.0.11",
            date: "August 2026",
            highlight: "A clipping you delete stops playing, instead of finishing.",
            changes: [
                .init(.fixed, "Deleting a clipping while it was playing left it playing to the end and kept it in Up Next. The file was gone but the audio was already open, so it carried on. It now stops, or moves to the next clipping, and leaves the queue."),
                .init(.fixed, "The same is true when the delete came from your Mac. A clipping deleted there now stops here at the next sync, rather than playing on with nobody having touched this iPhone."),
            ]
        ),
        ReleaseNote(
            version: "1.0.10",
            date: "August 2026",
            highlight: "Delete Clipping really is there this time.",
            changes: [
                .init(.fixed, "The delete added in 1.0.9 never appeared. It was looking the clipping up by the wrong one of its two names, so the menu decided nothing was ever a clipping. Press and hold a clipping now and you can delete it."),
            ]
        ),
        ReleaseNote(
            version: "1.0.9",
            date: "August 2026",
            highlight: "Delete a clipping from the player, without going to the Clippings screen.",
            changes: [
                .init(.added, "Press and hold a clipping while it is playing and you can delete it. It asks whether you mean this iPhone only or everywhere, the same question the Clippings screen asks, because removing it here leaves the copy on your Mac."),
            ]
        ),
        ReleaseNote(
            version: "1.0.8",
            date: "August 2026",
            highlight: "A track you have already downloaded now offers to remove the download.",
            changes: [
                .init(.added, "Press and hold a downloaded track and you can remove the download. Until now the menu only ever said Download, so there was no way to free the space again from the track itself."),
                .init(.fixed, "A clipping no longer offers to download it. It is already a file on this iPhone and no server holds a copy, so the choice could never do anything. Removing it is done in Clippings, where the wording says what it actually does."),
            ]
        ),
        ReleaseNote(
            version: "1.0.7",
            date: "August 2026",
            highlight: "Clippings now agree with your Mac about their names, and about what you deleted.",
            changes: [
                .init(.added, "Rename a clipping on your Mac and it is renamed here too. Delete it there and it goes from here as well, if that is the delete you chose."),
                .init(.added, "Deleting here still asks whether you mean this iPhone or everywhere, and everywhere now really does mean everywhere rather than only this phone and the gateway."),
                .init(.improved, "A deletion is remembered for six months, so a device that was switched off when it happened still catches up rather than quietly handing the clipping back."),
                .init(.fixed, "Deleting a clipping your gateway had already cleared out no longer reports that the shared copy survived. It had not; the gateway simply removes files after a fortnight."),
            ]
        ),
        ReleaseNote(
            version: "1.0.6",
            date: "August 2026",
            highlight: "Deleting a clipping now asks whether you mean this phone or everywhere, and either way it stays deleted.",
            changes: [
                .init(.fixed, "A clipping you deleted came back the next time you opened the screen. The phone worked out what to collect by comparing what your gateway held against what it had, so deleting something made it look new again. It now remembers what you threw away."),
                .init(.added, "Delete now offers two answers, because they are different things. Remove from this iPhone leaves the copy on your Mac alone. Delete Everywhere also removes the shared copy, so no device picks it up again."),
            ]
        ),
        ReleaseNote(
            version: "1.0.5",
            date: "August 2026",
            highlight: "Clippings: audio your Mac made, waiting on your phone.",
            changes: [
                .init(.added, "Read something aloud on your Mac, choose File \u{2192} Keep Reading in Clippings, and it turns up here under Library \u{2192} Clippings. It plays like any other track, and because it is a real file on the phone it needs no server and no network."),
                .init(.added, "You can find a clipping by a phrase from the middle of it. The words are kept alongside the audio, so searching for what was said works even when you have forgotten what it was called. Nothing else in Baton can be found that way."),
                .init(.added, "Clippings arrive when you open the screen, and when you pull down to refresh. There is no background polling: the phone fetches when you look, which is the moment you care about."),
                .init(.improved, "A clipping no longer offers ratings, likes, downloads or radio. Those all need a server, and a clipping has none, so they were controls that could only ever look like they worked."),
            ]
        ),
        ReleaseNote(
            version: "1.0.4",
            date: "August 2026",
            highlight: "Setting this phone up from a Mac works again \u{2014} scanning the code no longer stops with \u{201C}this file isn't a Baton settings backup\u{201D}.",
            changes: [
                .init(.fixed, "The phone was reading only the first part of what your Mac sent and throwing the rest away, so the settings arrived cut in half and could not be read. The message blamed the file, which sent you looking in the wrong place \u{2014} nothing was wrong with your Mac's settings."),
                .init(.fixed, "It got worse as more of your settings learned to travel: a small set fitted in one piece and worked, and everything since did not. If pairing used to work and then stopped, this is why."),
                .init(.improved, "Pairing now gives up after twenty seconds rather than waiting forever if the Mac goes quiet part-way through."),
            ]
        ),
        ReleaseNote(
            version: "1.0.3",
            date: "August 2026",
            highlight: "When your home server is asleep or unreachable, the music friend now really does fall back to your model provider, as this screen has always said it would.",
            changes: [
                .init(.fixed, "It didn't. A home server that was refused, timed out or simply switched off produced an error that never reached the part of Baton that decides to fall back, so the music friend stopped working entirely while a perfectly good model provider sat configured right below it."),
                .init(.fixed, "Nor did it fall back when something was answering at the address but was not a Baton gateway \u{2014} the one case where the address is plainly wrong and the provider is plainly the answer."),
                .init(.improved, "A server that answers nothing no longer reports itself as \u{201C}HTTP -1004\u{201D}. It says it could not be reached, and Test connection names the port the gateway actually uses."),
                .init(.improved, "A rejected gateway token still refuses rather than falling back, deliberately. Quietly moving your conversation to a paid provider because a token is wrong would hide the one thing you need to fix."),
            ]
        ),
        ReleaseNote(
            version: "1.0.2",
            date: "August 2026",
            highlight: "A home server address typed with a /v1 on the end now connects instead of failing.",
            changes: [
                .init(.fixed, "Baton asks for two addresses on the Music Friend screen and they wanted opposite shapes: the model provider needs a /v1 at the end, the home server needs none. Copying the shape from one to the other produced a doubled /v1 and a failed connection, with a message saying the address was not a gateway \u{2014} true, and no help at all. A trailing /v1 is now simply dropped, and the screen says which shape it wants."),
                .init(.fixed, "The same address carries shared settings between this phone and your Mac, so the identical mistake could quietly stop the equalizer, podcasts and search history from travelling."),
                .init(.improved, "When something is listening at the address but is not a Baton gateway, the message now says so and names the port the gateway actually uses, instead of leaving you to guess."),
            ]
        ),
        ReleaseNote(
            version: "1.0.1",
            date: "August 2026",
            highlight: "Your music friend's setup arrives with everything else when you set this phone up from a Mac.",
            changes: [
                .init(.fixed, "The music friend's provider, model and API base URL never actually crossed between a Mac and this phone. Both devices reported a successful sync while storing that setting under different names, so each kept its own copy and neither ever saw the other's. They share it now."),
                .init(.fixed, "Scanning the pairing code from a Mac brings the music friend's API key with it, alongside the server passwords, ListenBrainz and Last.fm tokens and discovery keys it already carried. Setting the phone up should leave you with nothing to paste."),
                .init(.improved, "More settings keep themselves in step with your Mac: whether to look up missing lyrics, which service you scrobble to, and the streaming quality you chose for Wi-Fi and for cellular."),
            ]
        ),
        ReleaseNote(
            version: "1.0",
            date: "August 2026",
            highlight: "Baton arrives on the App Store.",
            changes: [
                .init(.added, "This is the same app the TestFlight builds have been, now generally available. Version 1.0 marks the App Store debut, not a rewrite \u{2014} everything the 0.3 line learned is in here."),
                .init(.added, "A privacy policy you can read from inside the app: Settings \u{2192} Privacy Policy. The short version has always been the whole app: no accounts, no analytics, nothing phones home, and every switch that could send data anywhere starts off."),
            ]
        ),
        ReleaseNote(
            version: "0.3.47",
            date: "August 2026",
            highlight: "A station and a track can no longer play at the same time.",
            changes: [
                .init(.fixed, "Tuning an internet-radio station stopped the music, but starting a track did not stop the station \u{2014} tap a song while one was on the air, or press play on the lock screen, and you heard both at once. A library track now takes the output back, as it always has on the Mac."),
                .init(.improved, "The play and next keys on your headphones, lock screen and car drive the station while it holds the output, instead of resuming the queue underneath it. A sleep timer takes the station off the air along with the music."),
            ]
        ),
        ReleaseNote(
            version: "0.3.46",
            date: "August 2026",
            highlight: "Lyrics stop showing the file's own header, and the phone can pick its transcription model.",
            changes: [
                .init(.fixed, "A lyric sheet no longer opens with a line like [offset:-47682]. That is the header an LRC file carries about itself, and your server hands it over with everything else, so it was being shown as though the song said it. It is removed now \u{2014} and where it sets a timing offset, that offset is applied to the scroll-along instead of being thrown away with it. One file's was 47 seconds."),
                .init(.added, "Settings, Transcription has a Model field. Without it the phone asked every host for whisper-1 while your Mac asked the same host for the model you actually configured, so a server that maps whisper-1 onto whatever it loaded first answered the phone with a smaller one, and the same episode came out visibly worse here than on the Mac."),
                .init(.improved, "The transcription footer says what actually decides quality on a song: WhisperX reads sung vocals, plain faster-whisper mostly does not."),
            ]
        ),
        ReleaseNote(
            version: "0.3.45",
            date: "August 2026",
            highlight: "Transcripts are reachable on every track, not only podcast episodes.",
            changes: [
                .init(.fixed, "The Transcript button on the player was hidden for anything that wasn't a podcast episode, so on the phone the feature simply did not exist for the music in your library, and there was no way to find out otherwise. It is shown for everything now, as the Mac's Transcript panel always has been. Nothing starts a transcription on its own, so the button was never the expensive part."),
                .init(.improved, "The transcript sheet says what it is looking at before it offers. On a song it now reads that this isn't spoken-word audio and that you can still transcribe it, rather than offering to transcribe this episode."),
            ]
        ),
        ReleaseNote(
            version: "0.3.44",
            date: "August 2026",
            highlight: "Settings now tells you whether each service is actually answering, rather than only what you typed into it.",
            changes: [
                .init(.added, "The transcription host is checked. The address just sat there before, with nothing on the phone able to say whether anything was listening at it, so the first sign of a wrong one was a podcast that never transcribed. It is asked when you open Settings and again whenever you tap the row."),
                .init(.fixed, "Scrobbling showed a green tick for anything at all in the ListenBrainz token field. A token with a character missing looked exactly like a working account, and the only place the difference appeared was a profile page with no listens on it. Baton now asks ListenBrainz whether the token is real. Last.fm is asked too, which catches a session you revoked from their own settings page \u{2014} that used to go on reading as connected while every scrobble was refused."),
                .init(.improved, "A refused password and a server that is not there now read differently, everywhere a connection is shown. They need different things from you: one is a credential to paste again, the other is a network to go and look at."),
                .init(.fixed, "Transcribing a song works again. The last release stopped asking the recogniser to skip non-speech audio when the track was music, and on one recogniser that turned a four-minute song into hundreds of repetitions of the word I, which Baton then discarded, leaving a track full of vocals reported as having no speech in it."),
            ]
        ),
        ReleaseNote(
            version: "0.3.43",
            date: "August 2026",
            highlight: "You can add a discovery key on the phone at last, and pick which services get asked.",
            changes: [
                .init(.added, "Find More Like This has a switch for each service, and somewhere to put a key. The key field only ever existed on the Mac, so the two sources that need an account could never be switched on from the phone at all, while the results sheet went on listing them as available. A key was also the only way to turn a source on, so having a Last.fm key and not wanting Last.fm results was unsayable, and there was no way at all to leave MusicBrainz out. Keys live in the Keychain now, and a Test button says whether one works before you save it."),
                .init(.fixed, "The music friend was being told the artist was Optional(\u{201C}Debussy\u{201D}). Every request carries a line about what is playing, and it passed the artist through unwrapped, so the friend read the debugger\u{2019}s spelling of the name, or nothing at all when a tag was missing. The placeholder [unknown] was reaching the like, rate and similar-songs replies the same way."),
                .init(.fixed, "All of these need the experimental audio engine switched on in Settings, Advanced. Mute did nothing. A route change while paused froze the playhead, so unplugging headphones and carrying on left the track stuck. A route change also threw away audio already on the phone and fetched it again. A dead stream could hang, or cost half a minute of silence before the queue moved on. And seeking inside a track your server does not transcode re-fetched it from the beginning, which on a long set made those tracks close to unplayable."),
            ]
        ),
        ReleaseNote(
            version: "0.3.42",
            date: "August 2026",
            highlight: "The player fits the screen, and lyrics actually turn up.",
            changes: [
                .init(.fixed, "The full-screen player pushed its bottom row past the edge of the screen \u{2014} on a smaller iPhone the star rating sat under the home indicator, or below it. The stack now shares its spare room top and bottom instead of pooling it in one place, and keeps a proper margin under the last control. Checked on the smallest iPhone and at the large accessibility text sizes."),
                .init(.improved, "Lyrics turn up far more often. A track tagged \u{201C}Wearing My Shoes (Louis Bailar\u{2019}s radio Chillout)\u{201D} by \u{201C}Aura feat. Dani Senior\u{201D} is filed under a slightly different remix name by just \u{201C}Aura\u{201D}, and an exact match cannot survive that. Baton now searches as well, and accepts a match only when the track length agrees \u{2014} so the right words scroll against the right song, or none do. Songs played from an album or the queue were never looked up at all before."),
                .init(.added, "Find More Like This, on any track. \u{201C}More like this\u{201D} has always meant the music you already have; this asks the public catalogues what else is out there and hands you a link. The music friend can do it too. Off until you turn it on in Settings: it sends the artist and title and nothing else, and two of its four sources need no account."),
                .init(.improved, "Unsubscribing from a podcast now travels between your iPhone and your Mac. It used to be handed straight back by whichever device still had the show."),
                .init(.fixed, "The Downloads row in Library counted the things you had saved for later rather than the things you had downloaded."),
            ]
        ),
        ReleaseNote(
            version: "0.3.41",
            date: "August 2026",
            highlight: "No more \u{201C}Unknown\u{201D} under the title.",
            changes: [
                .init(.improved, "An artist Baton doesn\u{2019}t know is simply not shown now, instead of the word \u{201C}Unknown\u{201D} sitting under the track title. The line is left out entirely, so the title gets the room."),
                .init(.fixed, "Titles imported from YouTube carried odd full-width lookalikes where quotes, pipes and slashes belong. A downloader substitutes those because they cannot go in a filename, and the filenames became tags. They read normally now. Emoji, capitals and long names are left exactly as they are \u{2014} those are yours."),
            ]
        ),
        ReleaseNote(
            version: "0.3.40",
            date: "August 2026",
            highlight: "Mixes shaped by mood now listen to your music.",
            changes: [
                .init(.improved, "Ask for something upbeat or something calmer and Baton uses tempo measured from your own audio, not just the BPM tag your server happened to have. Most libraries tag almost nothing, so those requests used to reorder a handful of tracks and leave the rest alone. It measures only tracks already on your device, and never downloads anything to do it."),
                .init(.improved, "The music friend on the Mac gained a microphone and spoken replies, so both apps now work the same way. What you rate in either still counts once."),
            ]
        ),
        ReleaseNote(
            version: "0.3.39",
            date: "August 2026",
            highlight: "Your music friend is on the Mac now too, and it is the same one.",
            changes: [
                .init(.added, "Baton on the Mac has a music friend window of its own. It is the same friend you talk to here: what it has learned about you it knows in both places, and a thumbs-down you give on one counts on the other."),
                .init(.improved, "Help gained a section about the music friend, covering the phone, the Mac and the Telegram and Discord bridges in one place."),
            ]
        ),
        ReleaseNote(
            version: "0.3.38",
            date: "August 2026",
            highlight: "Remove the track that's up next and the right one still plays.",
            changes: [
                .init(.fixed, "With gapless on, removing the track queued up next could leave its audio playing under the following track's name: the player showed one song and sounded another. Baton was matching the queued track by its position in the queue, and a removal shifts a different song into that position."),
            ]
        ),
        ReleaseNote(
            version: "0.3.37",
            date: "August 2026",
            highlight: "Scroll down and the bottom of the screen gets out of the way.",
            changes: [
                .init(.improved, "Scrolling down collapses the tab bar to the current tab's icon and tucks the mini player in beside it, so browsing a long list gives you one compact row instead of two stacked bars. Scroll up or tap to bring both back. The tabs themselves never change, and iPad keeps its own layout."),
                .init(.improved, "In that compact row the mini player keeps the artwork, the title and play/pause, and lets the next and close buttons go. It has about two-thirds of the width there, and those are the parts worth keeping."),
            ]
        ),
        ReleaseNote(
            version: "0.3.36",
            date: "August 2026",
            highlight: "Every list you can filter now puts the keyboard away the same way.",
            changes: [
                .init(.improved, "Typing to filter Albums, Artists, Folders, Genres, Playlists, Liked, Radio or Help all behave alike: scroll the list and the keyboard goes, which also brings back the tab bar it was covering. Each of those screens used to have its own idea, and three of them had no idea at all."),
                .init(.fixed, "Clearing a filter with the small x dropped the keyboard instead of leaving you typing, on the screens that manage their own search field."),
                .init(.improved, "At the largest accessibility text sizes the A\u{2013}Z letters down the edge are hidden rather than shrunk. They cannot grow without eating the list they point at, and every one of those screens now has a filter, which is the better way through a long list at that size."),
                .init(.fixed, "The send and microphone buttons in Music Friend had no names, so VoiceOver read the send button as \u{201C}arrow up circle fill\u{201D}."),
            ]
        ),
        ReleaseNote(
            version: "0.3.35",
            date: "August 2026",
            highlight: "The keyboard stops taking a row of the screen with it.",
            changes: [
                .init(.improved, "Typing in Search or in Music Friend no longer puts a \u{201C}Done\u{201D} bar above the keyboard. Drag the results or the conversation downward to put the keyboard away, tap the conversation in Music Friend, or press Search on the keyboard itself. The bar was a fourth way to do what those already did, and it cost a row of the screen every time you typed."),
            ]
        ),
        ReleaseNote(
            version: "0.3.34",
            date: "August 2026",
            highlight: "Square artist artwork, and one button where there were three outlines.",
            changes: [
                .init(.improved, "Artist pictures are square now, wherever they appear. The round crop crossed the edges off the group shots it was meant to flatter \u{2014} and artists were the only circular artwork in the app."),
                .init(.fixed, "The grid/list control drew a box inside the toolbar's own box, with a third around whichever side was selected. It is a single button showing the layout you would switch to, which also makes it a bigger thing to hit."),
            ]
        ),
        ReleaseNote(
            version: "0.3.33",
            date: "August 2026",
            highlight: "Genres reads like the rest of the library, and Artists fills the screen again.",
            changes: [
                .init(.improved, "Genres is a list now, like Folders. It was a grid of cards where an icon took a third of each one and the names were squeezed into what was left \u{2014} long genres came out as \u{201C}Castlevania\u{2026}\u{201D}. Full width, full names."),
                .init(.fixed, "Artists in grid layout showed one enormous circle at a time on smaller iPhones. Two columns again, and the tiles are the same ones the rest of the app uses \u{2014} which also gives them their artwork shadow and reads as a single item to VoiceOver."),
            ]
        ),
        ReleaseNote(
            version: "0.3.32",
            date: "August 2026",
            highlight: "Filter any long list, and an A\u{2013}Z rail that matches what it points at.",
            changes: [
                .init(.added, "Filter albums, genres and playlists by typing, the way Artists, Folders and Liked already could. Albums is the biggest list in the app and had no way to narrow it at all \u{2014} the header says how many of your albums match while you type."),
                .init(.fixed, "The A\u{2013}Z letters on Artists and Folders were built from track names rather than from your server's own index, so on a library with more than one alphabet they ran in an order the rows underneath them did not follow. Baton now uses the index the server already computed, which matches the list by definition."),
                .init(.fixed, "Genres and the Albums and Artists tabs of Liked drew A\u{2013}Z letters over lists that were not in alphabetical order \u{2014} genres are ordered by how much music you have in them \u{2014} so tapping a letter jumped somewhere arbitrary. Those lists have a filter instead."),
                .init(.fixed, "The letters sat on top of the arrows at the end of each row, because the rail was given less room than it takes up."),
            ]
        ),
        ReleaseNote(
            version: "0.3.31",
            date: "August 2026",
            highlight: "The A\u{2013}Z letters stop sitting on top of your lists.",
            changes: [
                .init(.fixed, "The A\u{2013}Z rail down the right edge of Artists, Folders, Liked, Playlists and Genres drew on top of the rows, with the letters landing on the arrows at the end of each line. The lists now leave the rail a column of its own."),
            ]
        ),
        ReleaseNote(
            version: "0.3.30",
            date: "August 2026",
            highlight: "Widgets that show your artwork, and a lock screen that keeps time.",
            changes: [
                .init(.fixed, "Tapping the Now Playing widget opened the app and restarted the track from the beginning, throwing away your queue. It takes you to the player now, which is what a tap on \u{201C}what is playing\u{201D} should do."),
                .init(.fixed, "The Lock Screen clock drifted behind podcasts played faster than 1\u{00D7}, falling further behind the longer an episode ran. Baton was telling iOS the wrong playback speed."),
                .init(.added, "The widget draws your cover art, in lock screen and StandBy sizes as well as on the Home Screen, with play/pause and next you can tap without opening the app."),
                .init(.added, "Skip back and forward 15 seconds on the Lock Screen for podcasts, and like the current track from there."),
                .init(.added, "Playback speed for podcasts in the player itself, instead of only from the show\u{2019}s page."),
                .init(.added, "Separate Wi\u{2011}Fi and cellular streaming quality. Baton has always been able to ask the server for a smaller stream and never did."),
                .init(.added, "Lyrics from LRCLIB when your files have none \u{2014} off by default, since it is the one lookup that leaves your own server."),
                .init(.improved, "Podcasts, Radio, Artists and Playlists in grid layout were missing their content, their refresh and their add button entirely."),
                .init(.improved, "Cover art is cached properly, so scrolling a large library stops re-downloading and re-decoding artwork it just showed."),
                .init(.improved, "The player fits at the largest text sizes instead of pushing the transport off the screen, and the mini bar\u{2019}s buttons are thumb-sized."),
                .init(.improved, "VoiceOver reads an album as one item rather than three, and your server address is behind a biometric check as the screen always claimed."),
                .init(.fixed, "Queueing the same song twice made the queue reorder and delete the wrong rows."),
                .init(.fixed, "Downloads updates while you watch it, and shows what is still downloading."),
                .init(.fixed, "A track over an hour long showed a nonsense time everywhere it appeared."),
                .init(.improved, "The player closes with a chevron rather than a \u{201C}Done\u{201D} button. Nothing was being finished \u{2014} the music keeps playing and the player drops back into the mini bar, which is what the arrow says and what the Mac has always done."),
                .init(.improved, "The Music Friend\u{2019}s composer lines up with the mini player and the tab bar below it. It was a full-width bar sitting under two floating capsules, so the send button looked like it was hanging off the edge."),
                .init(.added, "The A\u{2013}Z rail is on Liked, Playlists and Genres now, not just Albums, Artists and Folders. Liked is the list that grows without bound and was the one long alphabetical list with no way to jump."),
            ]
        ),
        ReleaseNote(
            version: "0.3.29",
            date: "August 2026",
            highlight: "Tell the music friend when it gets it wrong.",
            changes: [
                .init(.added, "A thumbs up or down under each of the friend's answers. A thumbs-down asks which of four things went wrong \u{2014} wrong track, misunderstood, too slow, too chatty \u{2014} because \u{201C}bad\u{201D} is not something anyone can act on."),
                .init(.added, "A Friend log, from the list button at the top of the Friend screen. Every conversation, what the friend actually did about it, what it was looking at when it chose, and whether you skipped the track straight away. Faults are counted so you can see what goes wrong most."),
                .init(.added, "It learns. Tell it \u{201C}I meant the Classic Trance playlist\u{201D} and that becomes something it knows about you, listed in the log and removable with a swipe."),
                .init(.improved, "The like heart moved to the bottom-right corner of the artwork in the player, where the Mac has always kept it \u{2014} and it no longer appears on every row of a list where everything is liked."),
                .init(.fixed, "The Lock Screen card could name a different track than the system did, when a track advanced on its own."),
                .init(.fixed, "On the experimental engine: pausing and immediately picking another track left the new one silent, a pause during loading was ignored while the app showed paused, and a stream that ended early could skip to the next track mid-song."),
            ]
        ),
        ReleaseNote(
            version: "0.3.28",
            date: "August 2026",
            highlight: "The experimental engine stops working when you stop listening.",
            changes: [
                .init(.improved, "With the experimental audio engine on, Baton kept its audio pipeline running while paused \u{2014} rendering silence for as long as the app was open. Measured on the Mac, paused cost more power than actually playing music. It now lets the pipeline sleep when nothing is playing."),
                .init(.improved, "The level meter no longer runs when the engine is not the one playing. It was analysing silence about forty times a second, for the life of the app."),
                .init(.improved, "Baton asks iOS for larger audio buffers, which roughly quarters how often the system has to wake up to feed it. Long-form music does not need the low latency a game or an instrument does."),
            ]
        ),
        ReleaseNote(
            version: "0.3.27",
            date: "August 2026",
            highlight: "A crash after phone calls, on the experimental engine.",
            changes: [
                .init(.fixed, "With the experimental audio engine on, a phone call could leave Baton unable to play again \u{2014} the next track you tapped could take the app down with it, often minutes later and with no obvious connection to the call. An interruption stops the audio engine, and nothing was starting it back up."),
                .init(.improved, "The equalizer now says where it actually applies. On the standard player it affects downloaded tracks only \u{2014} music streamed from your server is untouched, which has always been true and was never stated. Turn on the experimental audio engine to equalize streams too."),
            ]
        ),
        ReleaseNote(
            version: "0.3.26",
            date: "August 2026",
            highlight: "A volume control, at last.",
            changes: [
                .init(.added, "The full player has a volume slider. Baton has always had its own level \u{2014} the Mac has carried a slider for it all along \u{2014} but on the phone there was no way to see or change it, so if you asked the music friend to turn the music down there was nothing to turn it back up with."),
                .init(.fixed, "Starting a radio from a track listed that track twice at the top of the queue, with the playing indicator on both rows."),
                .init(.fixed, "Radios started by asking the music friend now skip tracks you have kept out of radios, like every other way of starting one."),
            ]
        ),
        ReleaseNote(
            version: "0.3.25",
            date: "August 2026",
            highlight: "Pausing is quiet again, and the lock screen stops collecting cards.",
            changes: [
                .init(.fixed, "On the experimental audio engine, pausing faded the music out and then let a fraction of a second back in at full volume before it stopped. The fade hands the volume back when it finishes, which is silent on the standard player because it has genuinely stopped \u{2014} the new engine still had a little audio in flight."),
                .init(.fixed, "Baton could leave more than one \u{201C}now playing\u{201D} card on the Lock Screen, with only the newest one updating. A card outlives the app that started it, so after reopening Baton it started a second one beside the first. It now adopts the card that is already there."),
                .init(.improved, "That Lock Screen card is quieter \u{2014} plainer text, one muted icon instead of two bright ones. It is a label, not an announcement."),
            ]
        ),
        ReleaseNote(
            version: "0.3.24",
            date: "August 2026",
            highlight: "The playhead no longer jumps when you skip to the next track.",
            changes: [
                .init(.fixed, "On the experimental audio engine, pressing Next briefly threw the progress bar to somewhere in the middle of the new track before it snapped back to the start. The old track's position was still being published by the system player's clock while the new engine played the new track \u{2014} two things writing one number. The system player now stands down while the engine is playing."),
            ]
        ),
        ReleaseNote(
            version: "0.3.23",
            date: "August 2026",
            highlight: "The experimental engine switch now actually does something.",
            changes: [
                .init(.fixed, "Turning on the experimental audio engine did nothing until you next launched Baton, so music kept playing through the standard player and equalizer presets stayed silent on streamed music \u{2014} which looked like a broken equalizer rather than a switch that wasn't connected. It now applies straight away, to whatever is playing, which is what the text under it always claimed."),
            ]
        ),
        ReleaseNote(
            version: "0.3.22",
            date: "August 2026",
            highlight: "An equalizer that works on music streamed from your server.",
            changes: [
                .init(.added, "Settings \u{2192} Advanced \u{2192} Experimental audio engine. Baton plays music streamed from your server through its own audio pipeline instead of the system player. This is what makes the equalizer and the moving bars work on streamed music \u{2014} until now they only ever affected downloaded tracks, on every version of Baton there has been. Podcasts, downloads and radio keep using the standard player. It is off by default, and while it is on, gapless and crossfade are skipped, so track changes are plain cuts."),
                .init(.improved, "It is genuinely experimental: it is new, it is off unless you turn it on, and if anything about it sounds wrong, turning it off puts you back on the player Baton has always used."),
            ]
        ),
        ReleaseNote(
            version: "0.3.21",
            date: "August 2026",
            highlight: "One mark for the playing track, everywhere.",
            changes: [
                .init(.fixed, "Up Next showed a speaker beside the playing track while the same track in search results showed moving bars. Every list in the app now uses the same mark, and it moves only while music is actually playing."),
            ]
        ),
        ReleaseNote(
            version: "0.3.20",
            date: "August 2026",
            highlight: "Real music in the demo, and a shuffle button that tells you where it stands.",
            changes: [
                .init(.improved, "The demo library is now a real recording: four movements of Bach's Goldberg Variations, played by Kimiko Ishizaka and released into the public domain. It replaces the synthesized tones that were there to avoid a licensing problem."),
                .init(.improved, "The Shuffle button shows whether shuffle is on, and pressing it again stops shuffling. Stopping part-way through an album keeps playing from where you are rather than starting the record again."),
                .init(.improved, "The mark beside the playing track is now moving bars rather than a still symbol, so a glance tells you whether music is running or paused."),
                .init(.improved, "An album page now says how many tracks, how long, what year and what genre; its artist opens the artist; and Download, Like, Play Next and Add to Queue moved into a menu so the track listing starts higher up the screen."),
                .init(.improved, "The music friend's message box is rounded like everything around it."),
            ]
        ),
        ReleaseNote(
            version: "0.3.19",
            date: "August 2026",
            highlight: "Shuffle that stays on, grids where you want them, and a player that fits the iPad.",
            changes: [
                .init(.added, "Artists, Playlists, Liked, Podcasts and Radio can each be shown as a grid or a list, the way Albums already could and the way the Mac has always offered. Each screen remembers your choice."),
                .init(.improved, "On iPad the player is a properly proportioned capsule instead of a band spanning the whole screen, cards are drawn at a size that suits the canvas, and text no longer runs the full width of a 13-inch display."),
                .init(.improved, "The search field matches the filter fields elsewhere in the app, and the music friend's message box is Baton's own rather than the stock iOS one."),
                .init(.fixed, "Pressing Shuffle on an album, artist, playlist or mix now turns shuffle on, instead of quietly playing a shuffled queue while the player's own shuffle button still read \"off\"."),
                .init(.improved, "The now-playing mark in track lists animates while music is actually playing and holds still when it isn't. Before, playing and paused looked identical."),
            ]
        ),
        ReleaseNote(
            version: "0.3.18",
            date: "August 2026",
            highlight: "Mix cards that look like the Mac's.",
            changes: [
                .init(.improved, "Mix cards now carry the same artwork as the Mac: the painted backdrops for Most Played, Just Added, Top Rated and the rest, and the same generated one for genre and server mixes. The phone was drawing a flat colour tile of its own invention."),
                .init(.improved, "The art and the code that draws it are now shared between the two apps, so a card can't look like one product on the Mac and another on the phone."),
            ]
        ),
        ReleaseNote(
            version: "0.3.17",
            date: "August 2026",
            highlight: "Album art you can see all of.",
            changes: [
                .init(.improved, "Artwork that isn't square is shown whole instead of cropped to the tile, over a softly blurred copy of itself, the way the Mac has always drawn its cards. A 16:9 thumbnail was losing its outer thirds on the phone."),
                .init(.improved, "Album grids, artist and album headers, and the full-screen player all draw this way. Small row thumbnails are unchanged."),
            ]
        ),
        ReleaseNote(
            version: "0.3.16",
            date: "August 2026",
            highlight: "Search remembers what you typed, on both devices.",
            changes: [
                .init(.added, "Search now keeps the queries you typed, not just the albums and artists you opened. Tap one to run it again."),
                .init(.added, "Both lists are shared with your Mac. A search made there is one tap away here, and the other way round."),
                .init(.improved, "The shared lists are merged rather than overwritten, so a search made on one device is never dropped because the other synced more recently."),
                .init(.improved, "Albums and artists you opened are remembered per server, so signing in to a second library doesn't show you rows that lead nowhere."),
            ]
        ),
        ReleaseNote(
            version: "0.3.15",
            date: "August 2026",
            highlight: "How long everything is, and a listening history that counts every device.",
            changes: [
                .init(.added, "Track lists show each song's length: search results, playlists, folders, liked songs, downloads, history and an album's track listing."),
                .init(.added, "Up Next shows how long each track runs and totals what's still to play: \"11 tracks left · 49m\"."),
                .init(.added, "Albums in list view and liked albums show their total play time alongside the artist and year."),
                .init(.added, "History now reads from your server by default, so Recent includes what you played on the Mac. Switch to \"This iPhone\" for the on-device log, which still works with no connection."),
                .init(.fixed, "Disconnecting from Settings left you looking at the settings of a server you had just disconnected from, instead of the setup screen."),
                .init(.improved, "Pausing, stopping and resuming now actually sound like fades. The previous ramp was short and linear, which the ear reads as a cut; in a car it was inaudible. It is longer now, shaped to how loudness is actually perceived, and resuming eases back in instead of snapping on."),
                .init(.fixed, "Changing the volume while a track was fading out snapped it back to full volume for the rest of the fade."),
                .init(.fixed, "Signing in to a different server inherited the previous account's History scope."),
            ]
        ),
        ReleaseNote(
            version: "0.3.14",
            date: "August 2026",
            highlight: "Browsing that scales to a real library: jump by letter, browse by folder, and make the Library list yours.",
            changes: [
                .init(.added, "An A–Z rail on Albums, Artists and Folders. Drag it to jump: 2,604 albums is no longer a flick marathon."),
                .init(.added, "Folders: browse the library the way it sits on disk, on both the Mac and the phone. Play any folder top to bottom."),
                .init(.added, "Go to Album and Go to Artist from the player and any song's menu. The player was a dead end."),
                .init(.added, "Search remembers the albums and artists you opened. They wait under the empty search field."),
                .init(.added, "Edit the Library tab: hide sections you never use, reorder the rest."),
                .init(.added, "The queue says what's feeding it (\"Playing from Albums\") on both apps."),
                .init(.improved, "Playlists show their play time and sort by name, songs or length; a filter field inside big playlists."),
                .init(.improved, "The player shows the stream's format and bitrate, and tapping the duration shows time remaining."),
                .init(.improved, "Albums can be a grid or a dense list, and sort by year. A keep-screen-awake switch in Settings."),
            ]
        ),
        ReleaseNote(
            version: "0.3.13",
            date: "August 2026",
            highlight: "A stuck track that nothing could stop, softer stops, and podcasts that follow you.",
            changes: [
                .init(.fixed, "A crossfade could leave a second track playing that no button could silence. Every song you picked afterwards played on top of it. It can't happen now."),
                .init(.improved, "Pausing and stopping fade over about a tenth of a second instead of cutting mid-waveform, which is what made them click."),
                .init(.added, "Podcast subscriptions travel between your Mac and your phone. Subscribe on one and the other picks it up; episodes are still fetched fresh on each device."),
            ]
        ),
        ReleaseNote(
            version: "0.3.12",
            date: "August 2026",
            highlight: "The album grid lines up again.",
            changes: [
                .init(.fixed, "Covers that aren't square (a lot of them, in a real library) made their grid cell wider than the column, so rows went ragged and album titles ran off the edge. Every cell is now the same square, whatever shape the artwork is."),
            ]
        ),
        ReleaseNote(
            version: "0.3.11",
            date: "August 2026",
            highlight: "Trying the public demo server is one tap, and it tells you when that server is down.",
            changes: [
                .init(.improved, "\"Use Navidrome's public demo server\" now checks the server and signs you in, instead of filling the form and leaving you to press Connect."),
                .init(.added, "If their server isn't answering, Baton says so, and offers the built-in demo, which needs no connection at all."),
            ]
        ),
        ReleaseNote(
            version: "0.3.10",
            date: "August 2026",
            highlight: "The microphone no longer crashes the app.",
            changes: [
                .init(.fixed, "Tapping the microphone in Music Friend crashed Baton outright. It asks for permission on a background queue, and the reply was being handled as though it were on the main one."),
                .init(.improved, "Settings moved out of the tab bar into Home's top-right corner, so Search is no longer hidden behind a \"More\" menu when the Friend tab is on."),
            ]
        ),
        ReleaseNote(
            version: "0.3.9",
            date: "August 2026",
            highlight: "You can put the keyboard away again.",
            changes: [
                .init(.fixed, "Music Friend and Search had no way to dismiss the keyboard, and since the keyboard covers the tab bar, no way off the screen either. Drag the list down, tap the background, or use Done above the keyboard."),
            ]
        ),
        ReleaseNote(
            version: "0.3.8",
            date: "August 2026",
            highlight: "The queue gets a screen, ratings show what they are, and Settings tells you whether your server is actually answering.",
            changes: [
                .init(.added, "Settings shows whether your server is really connected: checked by asking it, not by assuming. It tells a refused password apart from a server that isn't there."),
                .init(.improved, "Up Next opens as its own screen. It used to share the player with the artwork and controls, leaving about one and a half rows visible, not enough to reorder anything."),
                .init(.fixed, "The rating control showed a single star whatever a song scored, and its menu marked nothing as chosen. Five tappable stars now, as on the Mac; tap the star you're on to clear it."),
                .init(.fixed, "A song's context menu now marks its current rating and says the score rather than a bare \"Rate\"."),
            ]
        ),
        ReleaseNote(
            version: "0.3.7",
            date: "August 2026",
            highlight: "The quick ways to get set up are where you can actually see them.",
            changes: [
                .init(.fixed, "Setting up from a Mac and trying Navidrome's public demo server sat below the sign-in form, so the two routes for people with nothing to type were the hardest things on the screen to find. Both are at the top now."),
            ]
        ),
        ReleaseNote(
            version: "0.3.6",
            date: "August 2026",
            highlight: "Settings that explain themselves, Help you can navigate, and a public demo server to try Baton against.",
            changes: [
                .init(.added, "Try Baton against Navidrome's own public demo server (no server of your own required)."),
                .init(.added, "Help is a searchable list of topics now, instead of one very long page. Its contents links work."),
                .init(.added, "Every group of settings says in plain words what it does, with a link to the full explanation."),
                .init(.added, "The player gained a Related panel: songs your server thinks belong with this one."),
                .init(.added, "Downloads shows what failed and offers to retry, plus how much space they use."),
                .init(.fixed, "The equalizer's presets did nothing. Choosing one now actually changes the sound."),
                .init(.fixed, "The preset row went blank whenever you moved a slider. It names the curve you have."),
                .init(.fixed, "Connecting to a server from Settings opened a screen with no way back out."),
                .init(.fixed, "Setting up from a Mac pointed at menus that don't exist."),
            ]
        ),
        ReleaseNote(
            version: "0.3.5",
            date: "August 2026",
            highlight: "Every screen opens the same way, with the space given back to your music.",
            changes: [
                .init(.improved, "Home, Albums, Library, Search and Settings all share one header and open at the same height (about a tenth of the screen reclaimed)."),
                .init(.improved, "Each screen's header says what's on it: how many albums, how many playlists, which server."),
                .init(.fixed, "The mini player drew a second background inside the system one, leaving its rounded ends unpainted."),
            ]
        ),
        ReleaseNote(
            version: "0.3.4",
            date: "August 2026",
            highlight: "Bringing your Mac's setup across, without the file hunt.",
            changes: [
                .init(.added, "Settings → Set up from a Mac offers both scanning a code and importing a file, and says what each one needs."),
                .init(.fixed, "The pairing scanner was only reachable during first-run setup, so a phone that was already connected could never get to it."),
            ]
        ),
        ReleaseNote(
            version: "0.3.0",
            date: "August 2026",
            highlight: "Pair with a Mac, and settings that follow you between devices.",
            changes: [
                .init(.added, "Set up by scanning a code your Mac shows (no typing a server address or a password)."),
                .init(.added, "Equalizer, crossfade, radio bans and your music friend's setup can travel between devices through your Baton gateway."),
                .init(.added, "Face ID guards your music friend's API key and gateway token. Playing music never asks."),
                .init(.improved, "Every screen takes its colour from the cover that's playing, the way the Mac does."),
                .init(.improved, "All-time top tracks come from your server, so what you played on the Mac counts too."),
                .init(.fixed, "Disconnecting now really disconnects: downloads, history and accounts, and says what it will delete first."),
                .init(.fixed, "A dropped connection no longer sends you back to the sign-in screen."),
            ]
        ),
    ]
}
