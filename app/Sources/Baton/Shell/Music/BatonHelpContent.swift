import BatonPlaybackKit
import AppKit
import BatonSubsonicKit
import MarkdownUI
import SwiftUI

// Supporting content and views for the in-app Help window: the
// guided-tour and What's New models and their data, the "Open Settings"
// button, and the two detail-pane players. `BatonHelpView` owns the
// window, navigation, and search. Modeled on Tonebox's help center,
// adapted to Baton's stack (no design-token module, no embedder).

// MARK: - Settings deep-link

/// Opens the Baton Settings window straight to a specific pane, the same
/// way `BatonAppCommands` opens the Equalizer: write the selection, then
/// open the window.
@MainActor
func openBatonSettings(_ category: BatonSettingsCategory, using openWindow: OpenWindowAction) {
    BatonStorage.defaults.set(category.rawValue, forKey: BatonSettingsView.selectionKey)
    openWindow(id: BatonSettingsView.windowID)
    NSApp.activate(ignoringOtherApps: true)
}

// MARK: - Guided-tour model

/// A guided, multi-step walkthrough rendered in the Help detail pane.
struct HelpTour: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let steps: [HelpTourStep]
}

/// One step of a `HelpTour`.
struct HelpTourStep: Identifiable {
    let id = UUID()
    let symbol: String
    let title: String
    /// Markdown body, rendered with the shared Help theme.
    let body: String
    /// Settings pane this step invites the reader to open, if any.
    var settings: BatonSettingsCategory?
}

// MARK: - What's New model

// The Mac carried a near-copy of `ReleaseNote` — same three fields, same three change
// kinds — and this file is edited on *every* release because the publish gate refuses a
// release without a What's New entry. A duplicated model touched that often is a model
// that drifts. The names stay as aliases so the 174 existing entries below and the
// freshness tests keep reading the way they always have.
typealias HelpWhatsNewRelease = ReleaseNote
typealias HelpWhatsNewChange = ReleaseNote.Change
typealias HelpWhatsNewChangeKind = ReleaseNote.Kind

extension ReleaseNote.Kind {
    /// The badge colour. Lives here, not in the package: a package that imports SwiftUI to
    /// describe a changelog is doing someone else's job.
    var tint: Color {
        switch self {
        case .added: .green
        case .improved: .blue
        case .fixed: Color.warningTint
        }
    }
}

// MARK: - Guided-tour content

extension HelpTour {
    /// The guided tours offered in the Help sidebar. Each is a short,
    /// linear walkthrough that ends with the reader able to do the thing.
    ///
    /// Computed rather than stored because the MCP tour quotes the endpoint the server is on
    /// right now, and that can move off 8787. Tours are identified by their string
    /// id and steps by index, so rebuilding the array costs nothing in identity.
    static var all: [HelpTour] { [
        HelpTour(
            id: "get-connected",
            title: "Get connected and playing",
            subtitle: "From a fresh install to your library playing in Baton.",
            symbol: "cable.connector",
            tint: .batonOrange,
            steps: [
                HelpTourStep(
                    symbol: "hand.wave",
                    title: "What you'll do",
                    body: """
                    Baton plays music from a music server you run, such as \
                    Navidrome, so the first step is pointing it at that server. This short tour goes \
                    from an empty window to your library playing.

                    Leave any time by picking another topic in the sidebar.
                    """
                ),
                HelpTourStep(
                    symbol: "server.rack",
                    title: "Add your music server",
                    body: """
                    Enter your **server URL** (for example \
                    `https://music.example.com`) and sign in with either a \
                    **username and password** or an **API key**. Baton checks \
                    the connection before it saves anything, and stores your \
                    credentials in the macOS Keychain.

                    Already connected? Add or switch music servers any time \
                    in Settings, under Music Servers.
                    """,
                    settings: .servers
                ),
                HelpTourStep(
                    symbol: "music.note.list",
                    title: "Find your way around",
                    body: """
                    The left rail is your way in: **Home** for tap-to-play \
                    shelves, **Search** across songs, albums, and artists, \
                    **Mixes** that Baton builds from your listening, plus \
                    **Albums**, **Artists**, **Playlists**, and **Liked**.
                    """
                ),
                HelpTourStep(
                    symbol: "play.circle",
                    title: "Play, like, and rate",
                    body: """
                    Click anything to play it. Tap the **heart** to like a \
                    track or set a **star rating**, both stored on your \
                    music server so they follow you to any Subsonic client. The bar \
                    at the bottom is your transport, queue, and sleep timer.
                    """
                ),
                HelpTourStep(
                    symbol: "checkmark.seal",
                    title: "You're set",
                    body: """
                    That's the whole loop: connect, browse, play. Baton even \
                    picks sensible playback defaults from how you listen once \
                    you've played a few tracks. Explore gapless, crossfade, \
                    and the equalizer in Settings whenever you like.
                    """,
                    settings: .playback
                ),
            ]
        ),
        HelpTour(
            id: "agent-control",
            title: "Let an agent control your music",
            subtitle: "Connect Claude or another MCP client to drive playback.",
            symbol: "sparkles",
            tint: .purple,
            steps: [
                HelpTourStep(
                    symbol: "network",
                    title: "What this does",
                    body: """
                    Baton runs a small **control server** on your Mac that \
                    speaks MCP, the protocol AI agents use to talk to tools. \
                    With it, an agent like Claude can search your library, \
                    build a queue, start playback, rate tracks, and make \
                    playlists, all from a natural request.

                    You never need this to use Baton by hand, it's an extra \
                    surface on top.
                    """
                ),
                HelpTourStep(
                    symbol: "lock.shield",
                    title: "It's already on, and secured",
                    body: """
                    The server starts with Baton and listens only on your own \
                    Mac (`127.0.0.1`), so nothing on your network can reach \
                    it. Every request must carry a secret token Baton \
                    generates. Both are required together.
                    """
                ),
                HelpTourStep(
                    symbol: "doc.text",
                    title: "Find the endpoint and token",
                    body: """
                    Baton writes a discovery file at \
                    `~/Library/Application Support/Baton/mcp.json` while it's \
                    running. It holds the **endpoint URL** (right now \
                    `\(AgentAccessInfo.liveEndpointURL)`) and the **token**. \
                    The port is 8787 unless something else already had it, in \
                    which case Baton takes the next free one and shows it in \
                    Settings > Agents.
                    """
                ),
                HelpTourStep(
                    symbol: "link",
                    title: "Add it to your AI client",
                    body: """
                    In Claude Desktop or Claude Code, add an MCP server of the \
                    **Streamable HTTP** type pointing at that URL, and pass \
                    the token as a **bearer token**. Both values come \
                    straight out of `mcp.json`.
                    """
                ),
                HelpTourStep(
                    symbol: "checkmark.seal",
                    title: "You're connected",
                    body: """
                    Now ask the agent for what you want: *"play a focus \
                    mix," "what's this song, and like it," "make a playlist of \
                    this month's likes."* Keep Baton running (the menu-bar \
                    item keeps it alive with no window open) and the agent can \
                    drive it any time.
                    """
                ),
            ]
        ),
        HelpTour(
            id: "music-friend",
            title: "Your music friend",
            subtitle: "Ask for music in plain language, on any of your screens.",
            symbol: "bubble.left.and.bubble.right",
            tint: .orange,
            steps: [
                HelpTourStep(
                    symbol: "quote.bubble",
                    title: "What it's for",
                    body: """
                    Ask for what you want the way you'd say it to a person: \
                    *"something calmer," "what is this?," "play the live \
                    version instead."* It works out what you meant, then does \
                    it with your library and this Mac's player.

                    Open it with **Go, Music Friend**, or press **⌘⇧F**.
                    """
                ),
                HelpTourStep(
                    symbol: "key",
                    title: "You bring the brain",
                    body: """
                    Baton ships no API key and contacts no model provider until \
                    you set one up: Anthropic, OpenAI, or a model running on \
                    your own machine. Until then the window will say it has \
                    nothing to answer with.

                    That's also the answer to what it costs: whatever your \
                    provider charges. Baton adds nothing on top, and a local \
                    model costs nothing at all.
                    """
                ),
                HelpTourStep(
                    symbol: "slider.horizontal.3",
                    title: "Setting it up",
                    body: """
                    It lives in **Settings, Remote** (the same pane as the \
                    Telegram and Discord bridges, because they all run on the \
                    same brain), in the **Natural language** section below \
                    them.

                    1. Turn on **Understand plain English**. Leave *Enable remote control* at the top of the pane alone; that one is only for the chat apps.
                    2. Pick a **Provider**. It fills in a matching model and base URL for you.
                    3. Paste your **API key** and click **Save** beside the field. It saves on the button, not as you type.
                    4. Click **Test**. It sends one real request, so a pass means the next thing you say will work.
                    5. Turn on **Let it look around first**, or one message becomes one command decided blind.

                    A model on your own machine goes in **API base URL**, and \
                    then nothing leaves the Mac.
                    """,
                    settings: .remote
                ),
                HelpTourStep(
                    symbol: "bolt",
                    title: "Plain commands stay plain",
                    body: """
                    "Pause", "next", "louder" and their like are understood \
                    directly and answer immediately, without asking a model \
                    anything. The obvious things stay instant and free; the \
                    model is for requests that actually need thinking about.
                    """
                ),
                HelpTourStep(
                    symbol: "mic",
                    title: "Or just say it",
                    body: """
                    The composer has a microphone: click it, talk, click again \
                    to send. macOS asks for microphone and speech permission \
                    the first time, and if you decline, the window tells you \
                    rather than appearing to listen.
                    """
                ),
                HelpTourStep(
                    symbol: "rectangle.on.rectangle",
                    title: "One friend, every screen",
                    body: """
                    This window, the **Friend** tab on iPhone, and the Telegram \
                    and Discord bridges are all the *same* friend having one \
                    conversation. What it learns about you at your desk it \
                    knows on the train, and a thumbs-down you give here counts \
                    the same as one you give in Telegram.
                    """
                ),
                HelpTourStep(
                    symbol: "hand.thumbsdown",
                    title: "Tell it when it's wrong",
                    body: """
                    Every answer carries a quiet thumbs-up and thumbs-down. A \
                    thumbs-down asks what went wrong (wrong track, \
                    misunderstood, too slow, too chatty), and that correction \
                    goes into what it reads before answering next time.

                    **Settings, Friend Log** holds the whole history.
                    """
                ),
            ]
        ),
    ] }
}

// MARK: - What's New content

extension HelpWhatsNewRelease {
    /// Release notes shown in the What's New panel, newest first.
    ///
    /// This list rots silently — it sat at 0.8.1 while 0.9.1 shipped, so three releases of
    /// user-visible change never reached the one surface built to announce them. Nothing
    /// enforced it. `WhatsNewFreshnessTests` now fails when the newest entry falls behind
    /// the shipping version, and `scripts/check-release.sh` blocks a release without one.
    static let all: [HelpWhatsNewRelease] = [
        HelpWhatsNewRelease(
            version: "0.20.32",
            date: "November 2026",
            highlight: "Safer webhook actions, and clearer settings.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A webhook action now sends a song's cover link only when you allow credentialed URLs for it, like the stream and download links, because all three carry your music server sign-in."),
                HelpWhatsNewChange(.fixed,
                    "Settings and messages name the right places: Settings, About, Sharing for your share server and Shared Links, and Collapse Sidebar or Expand Sidebar in the Go menu."),
                HelpWhatsNewChange(.improved,
                    "Read aloud says plainly what it keeps: a reading you stop part-way, for Resume Reading, and anything you choose to keep. Speech's Reset to Defaults says everything it resets."),
                HelpWhatsNewChange(.improved,
                    "The link field in Add Music no longer looks filled in before you type."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.31",
            date: "November 2026",
            highlight: "Your own sounds, and your own tracks.",
            changes: [
                HelpWhatsNewChange(.added,
                    "The Sound Machine takes your own sounds. Choose Your Sounds under the others to add one from a file or from a link to an audio file. Baton trims the silence, evens out the loudness and makes it loop without a click, and it plays and mixes like the rest."),
                HelpWhatsNewChange(.added,
                    "Add a track from a file or a link with File → Add Music…, or by dropping an audio file on the window. With your Baton server set up for it, the track goes into your music library; otherwise it stays on this Mac, under Added Music."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.30",
            date: "November 2026",
            highlight: "Neater timer buttons.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "The timer's time buttons are now pill-shaped, and the ring around the chosen one follows them."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.29",
            date: "November 2026",
            highlight: "A neater Sound Machine.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "The Sound Machine's buttons are now pill-shaped, and the ring around the chosen sound and time follows them."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.28",
            date: "November 2026",
            highlight: "How long comes first in the Sound Machine.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "The Sound Machine opens on how long to play, with the sounds below it."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.27",
            date: "November 2026",
            highlight: "Nine more Sound Machine sounds.",
            changes: [
                HelpWhatsNewChange(.added,
                    "New recordings: a lake, a sea cave, underwater, a shower, a summer night, a snowstorm, wind chimes and a clock."),
                HelpWhatsNewChange(.added,
                    "Hair Dryer, a bright, steady rush of air."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.26",
            date: "November 2026",
            highlight: "Seven more Sound Machine sounds.",
            changes: [
                HelpWhatsNewChange(.added,
                    "New in the Sound Machine: a clothes dryer, rain on a tent, a forest with birds, frogs at night, a purring cat, a Portuguese intercity train and an airplane cabin."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.25",
            date: "November 2026",
            highlight: "A Sound Machine for sleep and focus.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Sound Machine plays noise, a fan, rain, thunder, the ocean, a stream, a waterfall, a fireplace, crickets, wind or a steam train, on its own or under your music."),
                HelpWhatsNewChange(.added,
                    "Mix up to four sounds and save the mixes you like. Play it for a set time, until a time you choose or until your next alarm. It fades out at the end."),
                HelpWhatsNewChange(.added,
                    "Open it from the waveform button in the player bar, the moon menu or the menu bar. It stops when your Mac sleeps."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.24",
            date: "October 2026",
            highlight: "Album artwork in shared music.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "New song links keep available album artwork, including WebP and large covers."),
                HelpWhatsNewChange(.fixed,
                    "Music Friend follows find-and-play requests and reports when playback did not start."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.23",
            date: "October 2026",
            highlight: "One link when you share.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Sharing a song, mixtape, collection or book no longer repeats its link in the message. Your optional note is kept."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.22",
            date: "October 2026",
            highlight: "The full player, for shared music too.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Shared songs and mixtapes use the full-player layout, with Up Next and sharing details kept below the playback controls."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.21",
            date: "October 2026",
            highlight: "Internal testing for changing a book's voice.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Changing a book's narrator keeps your place when you press Resume."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.20",
            date: "October 2026",
            highlight: "Internal testing for book progress across devices.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Books show the place or Finished status received from your other device. Resume checks for a newer place before continuing."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.19",
            date: "October 2026",
            highlight: "Set up the optional servers you want to use.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Sharing now needs the HTTPS share server you enter in Settings, About, Sharing. "
                    + "Without one, Share explains the setup and uploads nothing. Links friends send you still play, "
                    + "and previous Shared Links stay manageable on their original server."),
                HelpWhatsNewChange(.improved,
                    "Speech and transcription server addresses start empty, with examples shown only as placeholders. "
                    + "Spoken summaries use the system voice when no speech server is set. "
                    + "An existing working local speech setup is preserved."),
                HelpWhatsNewChange(.added,
                    "Help and FAQ explain what works without extra servers and how to run your own share server."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.18",
            date: "October 2026",
            highlight: "Baton keeps playing when your sound output hiccups.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "If your speakers or headphones weren't ready when music started or resumed, Baton could quit. "
                    + "Now it waits a moment and carries on from the same spot. The level meter and voice input "
                    + "recover the same way, and voice input says to try again instead of failing silently."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.17",
            date: "October 2026",
            highlight: "Baton no longer quits when your speakers are not ready to play speech.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "When an assistant asked Baton to speak while the sound output was not ready, Baton could quit "
                    + "a minute or so after opening. Now that speech is skipped and Baton keeps running, and the next "
                    + "one starts normally."),
                HelpWhatsNewChange(.fixed,
                    "Authorize in browser in the Last.fm part of Settings now opens Last.fm's approval page. "
                    + "Before, clicking it did nothing. If Last.fm refuses the key or the approval, Settings now "
                    + "says why."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.16",
            date: "October 2026",
            highlight: "Your home server's password stays on your home network.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Baton never sends your home server's password over an unprotected connection to an address on "
                    + "the internet, and Settings tells you why when it holds back. Your home network, Tailscale and "
                    + "named servers work as before."),
                HelpWhatsNewChange(.improved,
                    "AI assistants connected to Baton no longer see where your files live or the addresses of your "
                    + "podcast feeds. Baton gives them private song ids instead, and old ids keep working for now."),
                HelpWhatsNewChange(.fixed,
                    "An album or playlist link you ended still shows how many songs it had in Shared Links, "
                    + "instead of 0 songs."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.15",
            date: "October 2026",
            highlight: "Downloads and podcasts pick up where you left off.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A downloaded song or podcast you come back to now plays from the place you stopped. Before, it could start "
                    + "again from the beginning while the clock showed your old place."),
                HelpWhatsNewChange(.fixed,
                    "Stop Speaking in the Playback menu now stops a reading as well as a summary, and Play on a spoken "
                    + "summary's notification plays it again instead of staying silent."),
                HelpWhatsNewChange(.fixed,
                    "If no speaker is available when Baton starts to talk, your music no longer stays turned down "
                    + "afterwards, and a reading you never heard keeps its place to resume."),
                HelpWhatsNewChange(.improved,
                    "Reading text aloud never says a password or key, even when a terminal has coloured part of it."),
                HelpWhatsNewChange(.fixed,
                    "When an alarm and a timer ring together, Stop silences both."),
                HelpWhatsNewChange(.fixed,
                    "Connecting to a server you already use updates it instead of adding a second copy."),
                HelpWhatsNewChange(.fixed,
                    "A document sent from your iPhone that never arrived now says so, with a note to send it again, "
                    + "instead of disappearing without a word."),
                HelpWhatsNewChange(.fixed,
                    "Likes and ratings you change quickly now always match what your server saved."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.14",
            date: "October 2026",
            highlight: "Share a whole album or playlist as one link.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Click Share… on an album or a playlist, in its header or its right-click menu, to send it as one link. "
                    + "Your friend plays it in any browser, with no app and no account: the cover, every song, and shuffle "
                    + "and repeat for a playlist. Switch off songs to leave out, reorder a playlist, and choose how many "
                    + "people can listen."),
                HelpWhatsNewChange(.improved,
                    "Share any two or more songs you select in Liked, Search or Downloads, not only up to 12 liked songs. "
                    + "A few short songs still go as a mixtape, and more go as one playlist link."),
                HelpWhatsNewChange(.improved,
                    "Help and the FAQ are rewritten in plain English and checked against the app, with a list of contents "
                    + "at the top and links between related answers."),
                HelpWhatsNewChange(.fixed,
                    "When an alarm or timer goes off, its card shows the label, the time, what plays and all three buttons in full. Before, it could open as a narrow strip with everything cut off."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.13",
            date: "October 2026",
            highlight: "Alarms that wake you gently.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Turn on Gentle Wake for an alarm and it starts quiet, then rises to your volume over 30 seconds, never louder than you set it. Change Baton's volume yourself and it stays where you put it."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.12",
            date: "October 2026",
            highlight: "Pick what wakes you from the last 50 songs you played.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "What to Play, in the alarm and timer popover, lists the last 50 songs you played, newest first and each once, with a ten-second preview on every row. Browse sits above them so it stays in reach."),
                HelpWhatsNewChange(.improved,
                    "A timer and an alarm can be set at the same time. The player bar shows a pill for each, and each ✕ cancels only its own."),
                HelpWhatsNewChange(.added,
                    "Share a whole book as one link. Choose Share… in a book's menu and pick The whole book: your friend plays every chapter in any browser, with no app and no account, and can follow the words if you include the text."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.11",
            date: "October 2026",
            highlight: "Change appearance directly from the player.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Click the Appearance button beside AirPlay to choose System, Light or Dark directly."),
                HelpWhatsNewChange(.fixed,
                    "Seeking through long M4A files resumes from the indexed position without decoding the whole beginning again."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.10",
            date: "October 2026",
            highlight: "The player follows your appearance, with a quick switch while you listen.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "The full player and Mini Player follow System, Light or Dark, just like the rest of Baton."),
                HelpWhatsNewChange(.added,
                    "Use the Appearance button beside AirPlay in the full player to change the app theme. "
                    + "It shares the setting in Settings and leaves your music and queue in place."),
                HelpWhatsNewChange(.fixed,
                    "Queue panels, tabs, ratings and playback controls are easier to read in Light and Dark."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.9",
            date: "October 2026",
            highlight: "Alarm and Timer in two clicks, from the player, and they wake you into it.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Click the clock beside the sleep timer in the player for a popover with Timer and Alarm. "
                    + "Pick 5, 10, 15 or 30 minutes or an hour and Start, or a time like 7:00 tomorrow and Save. "
                    + "Albums, playlists and books have Set Alarm… and Start Timer… in their menus too, and your "
                    + "alarms are listed in the popover rather than in Settings."),
                HelpWhatsNewChange(.added,
                    "Choose what plays from anything in your library, with nothing playing: search songs, albums, "
                    + "playlists, books and radio, or pick from Recently Played, with a ten-second preview from the "
                    + "round button on each row. A pill beside the clock counts a timer down, with an ✕ to cancel."),
                HelpWhatsNewChange(.improved,
                    "The ringing card offers Keep playing, open player (the Baton window comes forward with its "
                    + "full-screen player), Snooze 9 min and Stop."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.8",
            date: "October 2026",
            highlight: "A new voice plays without a restart, and song links from friends open in Baton.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "When you change a book's voice, you hear the new voice as soon as it is made, without restarting Baton. "
                    + "A chapter that is playing carries on from about the same place."),
                HelpWhatsNewChange(.improved,
                    "Song and mixtape links a friend sends you now open in Baton on your Mac, as they do on iPhone."),
                HelpWhatsNewChange(.fixed,
                    "New installations start with System appearance. Your saved Light or Dark choice stays unchanged."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.7",
            date: "October 2026",
            highlight: "Alarm and Timer, like the Clock app's, that wake you with Baton.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Set an alarm that plays a song, playlist, album or book. Right-click a song and choose Set Alarm…, "
                    + "or use the moon menu for what is playing. Pick the time, repeat days, a label and Snooze; "
                    + "Settings, Alarms & Timer lists them with a switch each."),
                HelpWhatsNewChange(.added,
                    "Start Timer… counts down and then plays what you chose, with Pause, Resume and Cancel. "
                    + "When either goes off, a card offers Stop, Snooze and Keep Playing. If Baton isn't running, "
                    + "a notification opens it and plays."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.6",
            date: "October 2026",
            highlight: "The Dock icon follows your Mac's appearance.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The Dock icon switches between porcelain and charcoal with macOS, independently of the app's Light or Dark setting."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.5",
            date: "October 2026",
            highlight: "A better-sized Dock icon in light and dark appearances.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The Dock icon now has more breathing room, matching the size of other Mac app icons in both light and dark appearances."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.4",
            date: "October 2026",
            highlight: "A new musical-note icon for Baton.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Baton has a distinct note icon on a warm light tile, with a softer charcoal version in Dark Mode. "
                    + "The Dock follows your Mac's appearance independently of the app theme."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.3",
            date: "October 2026",
            highlight: "Share a mixtape, Play turns into Pause while a collection is playing, and books have covers.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Share a mixtape. In Liked, select 2 to 12 songs and click the share button in the bar above "
                    + "them (Share selected as a mixtape), put them in order, add a note and pick how long the link lasts. Your friend gets one "
                    + "link that plays them in order, in a browser or in Baton on their iPhone. Like a single "
                    + "song, the tracks are encrypted on your Mac and the key is in the link."),
                HelpWhatsNewChange(.improved,
                    "The Play button on an album, playlist, artist, mix, folder or podcast now says Pause "
                    + "while that collection is playing and Resume while it is paused, so one button stops "
                    + "and starts it. Row pictures, cards and their menus work the same way."),
                HelpWhatsNewChange(.fixed,
                    "Play starts a collection in order and Shuffle starts it shuffled, on every screen. "
                    + "The Shuffle button beside Play lights up only while that collection is shuffling, "
                    + "and turning shuffle off goes back to the collection's own order."),
                HelpWhatsNewChange(.fixed,
                    "Songs you add to the queue or play next while shuffling are still there when you "
                    + "turn shuffle off."),
                HelpWhatsNewChange(.fixed,
                    "The play button on a mix card plays the mix instead of opening it."),
                HelpWhatsNewChange(.added,
                    "Books have covers. An EPUB keeps its own, and for any other book you can find one "
                    + "on Open Library, make one from the title and author, or choose a picture. The "
                    + "cover shows in Books, in Now Playing and on your iPhone too."),
                HelpWhatsNewChange(.improved,
                    "In an open book, the main button and the chapter that's playing say Pause or Resume "
                    + "and control the player directly, and how much you've heard moves as you listen."),
                HelpWhatsNewChange(.fixed,
                    "Read Along keeps up with a chapter Baton picked up where you left off at launch, "
                    + "and a sentence you click lights up straight away."),
                HelpWhatsNewChange(.fixed,
                    "A book made on this Mac counts as done on your Baton server only once all its "
                    + "chapters are there, and a book that got stuck partway is sent again."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.2",
            date: "October 2026",
            highlight: "Clearer names for your two servers, everywhere.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The message shown when no music server is connected now points to Settings, "
                    + "Music Servers, the pane's new name."),
                HelpWhatsNewChange(.added,
                    "Choosing a narrator now offers every voice, not only the suggested ones. All voices "
                    + "lists what your Baton server or this Mac has, as Made on says, grouped by accent "
                    + "and gender with names like Heart, American, female, with a search field and a "
                    + "play button on each. Change Voice and the cast's voices use the same list."),
                HelpWhatsNewChange(.improved,
                    "Baton remembers the narrator you last chose for each language and starts the next "
                    + "book in that language on it."),
                HelpWhatsNewChange(.fixed,
                    "A book made on this Mac with its own voices now goes to your Baton server as each "
                    + "chapter is done, so it shows up on your iPhone with every chapter, its read-along "
                    + "and your place. Books this Mac made before are sent once too."),
                HelpWhatsNewChange(.improved,
                    "With a Baton server set up, the import sheet starts on Baton server, and choosing "
                    + "This Mac says what happens to the book."),
                HelpWhatsNewChange(.added,
                    "Books is a new section in the sidebar. Each book made from a document has a row "
                    + "with its author, how far along you are and where it was made, and clicking it "
                    + "opens the book: its chapters, Play or Resume, Read Along, Change Voice and "
                    + "where its audio is kept."),
                HelpWhatsNewChange(.improved,
                    "Clippings now holds only the readings you keep, which play one after another. "
                    + "Import Document, Import Link, a file dropped on Books, Open With and the "
                    + "Services item all put the new book in Books."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.1",
            date: "October 2026",
            highlight: "Read along with a book, set its speed, and make one straight from Finder.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Baton now names its two servers plainly: your music server, where your library "
                    + "lives, and your Baton server, which makes books and keeps your place and "
                    + "settings in step between devices. The two servers Baton uses, in Help, explains both."),
                HelpWhatsNewChange(.added,
                    "Read along: while a book plays, open Read Along from its menu in Clippings, "
                    + "or the player's Read Along panel, to see the sentence you are hearing "
                    + "highlighted, and click any sentence to listen from there."),
                HelpWhatsNewChange(.added,
                    "Books and podcasts now have a playback speed, from 0.75x to 2x with the "
                    + "voice's pitch kept, and the sleep timer can stop at the end of a chapter."),
                HelpWhatsNewChange(.improved,
                    "In Clippings, the clipping or chapter you are listening to now shows the moving "
                    + "bars and stays highlighted, just like a song in a list. A book shows the bars "
                    + "while one of its chapters plays, even when its chapters are hidden."),
                HelpWhatsNewChange(.fixed,
                    "A sleep timer set for a number of minutes now stops playback even when the next "
                    + "clipping or chapter begins while the sound is fading out."),
                HelpWhatsNewChange(.added,
                    "You can now correct pronunciations in books made on your Baton server. Only "
                    + "the chapters that say the word are made again, and you keep your place."),
                HelpWhatsNewChange(.added,
                    "Change Voice in a book's menu makes the whole book again in another narrator's "
                    + "voice, on your Baton server or on this Mac. Each chapter plays in its old voice "
                    + "until the new one arrives, you keep your place, and a voiced cast stays as it is. "
                    + "A kept reading can be read again in another voice the same way."),
                HelpWhatsNewChange(.added,
                    "In Finder, Control-click a PDF, an EPUB, a web page, or a text or Markdown "
                    + "file and choose Open With, Baton, or Services, Make an Audiobook with Baton. "
                    + "It opens in the import sheet. Baton never becomes the default app for "
                    + "these files."),
                HelpWhatsNewChange(.added,
                    "A book made on your Baton server from your iPhone now shows up in Clippings "
                    + "on your Mac, marked Made on the Baton server, and picks up where you left off."),
                HelpWhatsNewChange(.improved,
                    "Your place in a book now reaches your other devices within seconds of pausing "
                    + "or stopping, and a finished book you start again picks up where you left off."),
                HelpWhatsNewChange(.improved,
                    "Play on a book now checks your other device's place first, even if Baton stayed open."),
                HelpWhatsNewChange(.improved,
                    "Remove from This Mac on a book made on your Baton server leaves it there for "
                    + "your other devices. Delete Everywhere still deletes it there too."),
                HelpWhatsNewChange(.fixed,
                    "A book now plays all its chapters in order while the rest are still being "
                    + "made. Each chapter joins as it is ready, Baton waits for one still being "
                    + "made, and a chapter that cannot be made stops the book there and says why."),
                HelpWhatsNewChange(.fixed,
                    "Playing a clipping plays the clippings after it, without the chapters of "
                    + "your books."),
                HelpWhatsNewChange(.fixed,
                    "A book or podcast set to a faster or slower speed keeps it after Next or a "
                    + "crossfade, instead of going back to 1x for the following chapter."),
                HelpWhatsNewChange(.fixed,
                    "Pressing Next and then seeking or pausing straight away no longer leaves the "
                    + "previous chapter playing under the new chapter's name."),
                HelpWhatsNewChange(.fixed,
                    "The model that suggests how names are said can no longer give two words "
                    + "the same sound. One book read neighbourhood as Netherfield. Baton also "
                    + "stops asking about British spellings."),
                HelpWhatsNewChange(.fixed,
                    "When Clippings is the first screen you open, the weekly suggestion about a "
                    + "finished book still appears."),
                HelpWhatsNewChange(.fixed,
                    "The Baton Server list in Settings, Storage now updates after Render Again or "
                    + "Download Again."),
                HelpWhatsNewChange(.fixed,
                    "A cleanup rule such as After 7 days now reaches books made on your Baton "
                    + "server as soon as Baton has heard from it, without opening Clippings first."),
                HelpWhatsNewChange(.improved,
                    "Voice the dialogue keeps two people taking turns in a conversation, so a "
                    + "husband's replies no longer go to his wife, and a picture caption is no "
                    + "longer read as a line of dialogue."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.20.0",
            date: "October 2026",
            highlight: "Turn a document into an audiobook that plays in Clippings.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Turn a PDF, an EPUB, a web page, or a text or Markdown file into a narrated "
                    + "book. Choose File, Import Document or File, Import Link, or drag the file "
                    + "onto Clippings. Baton shows the chapters it found and lets you hear the "
                    + "narrator first. Chapter 1 is usually ready in a minute or two, and the rest "
                    + "follows while you listen."),
                HelpWhatsNewChange(.added,
                    "Documents are on for everyone. If you have no use for them, turn off "
                    + "Documents in Settings, Speech. The import items and book rows go away at "
                    + "once, and you do not need to relaunch."),
                HelpWhatsNewChange(.added,
                    "Built-in voices let this Mac make books without a voice server, offline and "
                    + "privately. In a side-by-side listening test they sounded the same as the "
                    + "server. Download them once in Settings, Speech. They take 342 MB, need a "
                    + "Mac with Apple silicon, and nothing downloads until you ask."),
                HelpWhatsNewChange(.added,
                    "Voice engine for books, in Settings, Speech, chooses what reads a book made "
                    + "on this Mac: the built-in voices, your voice server, or Automatic, which "
                    + "uses the built-in voices when they have the book's voice. Each choice says "
                    + "what it needs and whether it is ready. Make books on decides whether a new "
                    + "book is made on this Mac or your home server, or asks each time."),
                HelpWhatsNewChange(.added,
                    "Voice the dialogue gives each speaking character a voice of their own. It is "
                    + "off for your first book, then starts the way you last left it. Turn it on "
                    + "in the import sheet and check the "
                    + "cast a model proposes. Baton then works out who speaks each line, first "
                    + "from the speech tags and then with a model for the lines without one."),
                HelpWhatsNewChange(.added,
                    "Remove Download frees a book's space and keeps your place. Download Again "
                    + "or Render Again brings the audio back, and a deleted book waits in "
                    + "Recently Removed for a week. The new Storage pane in Settings shows what "
                    + "each book takes and holds the cleanup rules. Nothing is removed until "
                    + "you choose a rule."),
                HelpWhatsNewChange(.added,
                    "At most once a week, Clippings may suggest removing the download of a book "
                    + "you finished. Answer Keep or Remove, or Always Do This to make it a rule."),
                HelpWhatsNewChange(.added,
                    "Baton asks before any of a book's text goes to a cloud model. You can change "
                    + "your answers in Settings, Agents, under Book text and cloud models. Models "
                    + "on this Mac and on your home server never need asking."),
                HelpWhatsNewChange(.added,
                    "Apple Intelligence on this Mac can suggest a narrator, propose how names "
                    + "are said and write a recap, and the book never leaves your Mac."),
                HelpWhatsNewChange(.added,
                    "When you come back to a book after a day or more, Baton offers a short "
                    + "recap of what you have heard so far. You can also export a finished book as one "
                    + "audiobook file with chapter marks, and correct how the narrator says a "
                    + "name."),
                HelpWhatsNewChange(.added,
                    "A document you send from your iPhone with Send to my Mac opens here in the "
                    + "import sheet. Any you set aside wait at the top of Clippings."),
                HelpWhatsNewChange(.improved,
                    "Searching Clippings stays quick with long books, and it ignores accents, so "
                    + "cafe finds Café."),
                HelpWhatsNewChange(.fixed,
                    "An LM Studio model that thinks before it answers now passes the model test "
                    + "in Settings. If the thinking uses up the whole reply, Baton says so."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.16",
            date: "October 2026",
            highlight: "Song sharing, meeting interpretation, and settings that stay put.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Coming from 0.19.12, this update brings the 0.19.13 through 0.19.15 cards below with it: share a song with a friend as a temporary encrypted link and manage those links, and play both directions of Tonebox meeting interpretation."),
                HelpWhatsNewChange(.fixed,
                    "Settings shared with your phone are no longer re-published by a device that merely received them, and a fresh install no longer clears settings it never held."),
                HelpWhatsNewChange(.improved,
                    "Clippings made from a document narrate with the suggested tone when the voice runs on a Chatterbox server, and the pronunciation list reaches Kokoro as written."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.15",
            date: "October 2026",
            highlight: "Send a friend a song they can play in their browser.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Share a song using a temporary encrypted link. Add a note, choose when it expires, and let your friend listen in their browser and send a reaction."),
                HelpWhatsNewChange(.added,
                    "Manage your links in Shared Links: copy a link again, see listening counts, extend it or revoke it."),
                HelpWhatsNewChange(.improved,
                    "This update also includes the meeting interpretation changes described in the 0.19.13 and 0.19.14 cards below. Meeting interpretation remains experimental; verify it in a test call."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.14",
            date: "September 2026",
            highlight: "Play both directions of Tonebox meeting interpretation.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Tonebox can stream translated meeting voices to headphones and translated microphone speech to a virtual meeting microphone independently, including overlapping speech."),
                HelpWhatsNewChange(.added,
                    "Interpreter playback reports device and stream failures, supports per-direction cancellation and resume, and keeps ordinary agent announcements from interrupting the call. Use Tonebox’s Setup & help before a test call."),
                HelpWhatsNewChange(.improved,
                    "Use with Tonebox 0.1.353. Meeting interpretation is experimental; verify audio delivery and translation quality in a test call."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.13",
            date: "September 2026",
            highlight: "Play both directions of Tonebox meeting interpretation.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Tonebox can stream translated meeting voices to headphones and translated microphone speech to a virtual meeting microphone independently, including overlapping speech."),
                HelpWhatsNewChange(.added,
                    "Interpreter playback reports device and stream failures, supports per-direction cancellation and resume, and keeps ordinary agent announcements from interrupting the call. Use Tonebox’s Setup & help before a test call."),
                HelpWhatsNewChange(.improved,
                    "This is a companion test release for Tonebox 0.1.352. Physical meeting delivery and bilingual fidelity still need validation."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.12",
            date: "September 2026",
            highlight: "A song that fails to load stops downloading.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "When Baton gave up on a song it could not load, it told you so but carried on downloading the "
                    + "file in the background, all the way to the end of it. It now stops that download the moment it "
                    + "gives up, so a failed song no longer uses your network or slows down the one that plays next."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.11",
            date: "September 2026",
            highlight: "Clearer release notes.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "The notes for 0.19.6, 0.19.7 and 0.19.8 are rewritten in plainer words. Nothing else changes "
                    + "in how Baton works."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.10",
            date: "September 2026",
            highlight: "Agents and Shortcuts now see and control the music you are actually hearing.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Since 0.19.0, Baton quietly started two players when it launched. The window used one, and "
                    + "everything that controls Baton from outside used the other: agents over MCP, Shortcuts, and "
                    + "the Telegram and Discord bridges. Asking what was playing could get \u{201C}Nothing is playing\u{201D} "
                    + "while music played, and a command could reach a player you were not hearing. "
                    + "Baton now starts one player, and everything shares it."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.9",
            date: "September 2026",
            highlight: "A maintenance update that locks in the last two fixes.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Nothing changes in how Baton works. This update adds checks that catch the two problems fixed in "
                    + "0.19.7 and 0.19.8 if they ever come back: the menu bar menu freezing the app, and "
                    + "\u{201C}Continue where you left off?\u{201D} asking again after you said Not now."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.8",
            date: "September 2026",
            highlight: "Baton stops asking to continue a queue you already turned down.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "When you answered \u{201C}Continue where you left off?\u{201D} with Not now, Baton asked again at every launch "
                    + "for the same queue until you next paused something on this Mac. It now remembers your answer "
                    + "and asks again only when another device saves a different queue."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.7",
            date: "September 2026",
            highlight: "Clicking Baton in the menu bar no longer freezes the app.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "With crash reporting turned on, clicking the Baton icon in the menu bar could freeze the app. "
                    + "The menu never appeared, and Baton stopped responding until you quit it. "
                    + "The menu now opens normally."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.6",
            date: "September 2026",
            highlight: "You can choose the MCP server port, and Baton tells you when it had to move.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Settings now has a field for the port the MCP server listens on. "
                    + "Baton starts on that port, and the field shows the port it is actually using."),
                HelpWhatsNewChange(.improved,
                    "If the port you chose is already in use, Baton moves to the next free one, "
                    + "saves it, and posts a notice naming both ports so you can update your MCP client."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.5",
            date: "September 2026",
            highlight: "Waveforms stay accurate at every size, and Baton preserves damaged settings before starting over.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A waveform requested at one size no longer gets reused at a different size. "
                    + "Track rows and larger waveform views now keep the right number of bars."),
                HelpWhatsNewChange(.fixed,
                    "If a saved settings file is damaged, Baton now preserves the original file "
                    + "before it creates a clean replacement."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.4",
            date: "September 2026",
            highlight: "Lyrics and artwork now say why they failed, and a crash can no longer empty your downloads.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The Lyrics panel now says when it could not load lyrics instead of reporting "
                    + "that the track has none. A refused server sign-in and a rate-limited lyrics "
                    + "service each get their own line."),
                HelpWhatsNewChange(.fixed,
                    "Missing album artwork now says when the server refused your sign-in instead "
                    + "of leaving a blank grid, and a cover that fails to load once no longer keeps "
                    + "its backdrop grey for the rest of the session."),
                HelpWhatsNewChange(.fixed,
                    "The music friend's microphone turns off when you switch away mid-recording, "
                    + "and a microphone permission you granted after a refusal is picked up the "
                    + "next time you open the friend."),
                HelpWhatsNewChange(.fixed,
                    "A crash while Baton was saving its list of downloaded tracks no longer makes "
                    + "the downloaded library read as empty. The files are found again from the "
                    + "notes Baton keeps alongside them."),
                HelpWhatsNewChange(.improved,
                    "The equalizer no longer risks a glitch in the sound while you drag a slider. "
                    + "Transcribing a long track no longer holds a second copy of the audio in "
                    + "memory while it uploads."),
                HelpWhatsNewChange(.improved,
                    "Album art is downloaded once and reused, instead of fetched again every time "
                    + "the same cover comes up."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.3",
            date: "September 2026",
            highlight: "Settings, Remote and Friend Log work with the library window closed, and every control has a name for VoiceOver.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Settings, Remote and Settings, Friend Log showed nothing when the library "
                    + "window was closed and Baton was running from the menu bar. They now "
                    + "show their switches, memories and log whether or not that window is open."),
                HelpWhatsNewChange(.improved,
                    "The controls that only had an icon now have a VoiceOver label, and the "
                    + "full screen player hides what it covers from VoiceOver as well as from sight."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.2",
            date: "September 2026",
            highlight: "Cleared settings stay cleared on every device, and a server that cannot take an API key says so.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Clearing a shared setting now clears it on your other device too, "
                    + "instead of coming back from it at the next sync."),
                HelpWhatsNewChange(.fixed,
                    "Two devices whose clocks disagree no longer let the one that is ahead "
                    + "win every argument about a setting. The home gateway now keeps a "
                    + "revision of the shared document and both devices use its clock."),
                HelpWhatsNewChange(.improved,
                    "The Add and Edit Server sheets say when the server you are editing does "
                    + "not offer API key sign-in, and a failed API key connection now hints "
                    + "that this may be why."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.1",
            date: "September 2026",
            highlight: "Gapless playback is on by default, and Settings work with the player window closed.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Gapless playback is on by default for anyone who has not changed it. "
                    + "Turn it off in Settings, Playback, Sound if you would rather have plain "
                    + "track changes."),
                HelpWhatsNewChange(.fixed,
                    "Settings, Remote and Settings, Friend Log now work with the player "
                    + "window closed. They used to be empty until you opened it again."),
                HelpWhatsNewChange(.fixed,
                    "A sleep timer set to the end of the track now stops the music when "
                    + "gapless is on, instead of letting the next track start."),
                HelpWhatsNewChange(.improved,
                    "Every icon-only control in the app announces itself to VoiceOver, and "
                    + "the artwork accent no longer assumes a dark window in Light mode."),
                HelpWhatsNewChange(.improved,
                    "Crash reports, when you have turned them on, now reach Baton's own crash "
                    + "service. This is the first build that can report one."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.19.0",
            date: "September 2026",
            highlight: "Baton moves to batonmusic.app, the Friend Log shows what the music friend remembers, and a long list of things that used to fail quietly now say so.",
            changes: [
                HelpWhatsNewChange(.added,
                    "The Friend Log has a new section, What it remembers: everything the "
                    + "music friend has been told about you, each with the sentence you said it "
                    + "in, and a button to forget any one of them. Settings, Remote says how "
                    + "many memories are stored and asks before deleting them all."),
                HelpWhatsNewChange(.added,
                    "The Mac now picks up a queue your iPhone left off, the way the iPhone "
                    + "already picks up the Mac's."),
                HelpWhatsNewChange(.added,
                    "Scrobbling settings show how many plays are waiting to be sent, with a "
                    + "Send now button. Plays held back while a service is down now go out on "
                    + "their own when the wait is over."),
                HelpWhatsNewChange(.added,
                    "The Go menu lists every section, including Clippings and Folders, so "
                    + "hiding one from the sidebar no longer puts it out of reach."),
                HelpWhatsNewChange(.improved,
                    "Baton's home is now batonmusic.app, and new copies check for updates "
                    + "there. Copies already installed keep using the old address, which stays "
                    + "working."),
                HelpWhatsNewChange(.improved,
                    "Settings, Help, About and the connect screen follow your Light or Dark "
                    + "choice the way the library window already did, and choosing Light now "
                    + "gives you a light window."),
                HelpWhatsNewChange(.improved,
                    "Every playback control on the browse and detail screens announces itself "
                    + "to VoiceOver instead of reading out its icon name."),
                HelpWhatsNewChange(.fixed,
                    "Shared settings on your home gateway that cannot be read are now left "
                    + "alone instead of replaced, so a bad sync can no longer wipe podcast "
                    + "subscriptions, the music friend's memories or your clippings on your "
                    + "other device. Those settings also survive an update of the gateway "
                    + "itself."),
                HelpWhatsNewChange(.fixed,
                    "A music friend memory file that cannot be read is kept aside for "
                    + "recovery rather than replaced, its memories are no longer deleted from "
                    + "your other device, and the friend now says so when a memory could not be "
                    + "saved."),
                HelpWhatsNewChange(.fixed,
                    "Your play queue, your Later list and your saved servers survive a "
                    + "damaged file. Whatever can be read is kept, a backup is written "
                    + "alongside, and nothing is overwritten by a version of Baton that cannot "
                    + "read it. Listening history keeps lines it cannot read instead of erasing "
                    + "them."),
                HelpWhatsNewChange(.fixed,
                    "Baton no longer creates a second playlist, adds the same tracks twice or "
                    + "counts one play twice when the connection drops at the wrong moment."),
                HelpWhatsNewChange(.fixed,
                    "When a screen cannot load it says why instead of showing an empty album "
                    + "or empty rows. A locked keychain says the keychain is locked rather than "
                    + "that no server is configured, and Podcasts and Radio report a rejected "
                    + "sign-in the same way every other screen does."),
                HelpWhatsNewChange(.fixed,
                    "Podcast episodes stored on your server are no longer scrobbled to "
                    + "Last.fm or ListenBrainz as music, and a play those services refuse "
                    + "because the account needs reconnecting is no longer retried forever."),
                HelpWhatsNewChange(.fixed,
                    "A webhook action's saved header values survive a locked keychain, and "
                    + "removing a header removes its saved value instead of leaving it behind. "
                    + "The MCP configuration block hides the access token until you reveal it."),
                HelpWhatsNewChange(.fixed,
                    "Smaller dead ends. The no server bar goes away once you connect, and "
                    + "connecting for the first time clears a queue left over from another "
                    + "server. A baton link that cannot be opened says why. The Speech pane "
                    + "says a voice server is not set up rather than unreachable, Search waits "
                    + "until you have searched before showing its controls, and the mini "
                    + "player shows when playback has failed. The play queue is never shared "
                    + "through the public demo server."),
                HelpWhatsNewChange(.fixed,
                    "Crash reports, when you have turned them on, now have file paths and "
                    + "machine details stripped from every part of the report rather than only "
                    + "some of it."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.18.1",
            date: "September 2026",
            highlight: "Baton now says when it cannot read your saved passwords, instead of looking empty.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A locked keychain used to look exactly like having no password saved. "
                    + "Baton signed in with nothing and showed an empty library, with no hint of "
                    + "why. It now says the keychain is locked, and that typing your password in "
                    + "again will not fix it."),
                HelpWhatsNewChange(.fixed,
                    "Reading a password saved by a much older version of Baton could delete it "
                    + "if the keychain was locked at the time. The old copy is now kept until "
                    + "the new one is safely stored."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.18.0",
            date: "September 2026",
            highlight: "Your music friend remembers across devices, and there is a screen for what it knows.",
            changes: [
                HelpWhatsNewChange(.added,
                    "What the friend remembers about you, and the corrections you have made to "
                    + "it, now travel to Baton on iPhone and back. There is a screen for it too, "
                    + "so you can read what it has learned and remove anything you would rather "
                    + "it forgot."),
                HelpWhatsNewChange(.added,
                    "Setting up an iPhone from this Mac now tests every service it just "
                    + "configured and tells you which ones answered, instead of leaving you to "
                    + "find the buttons and press them one at a time."),
                HelpWhatsNewChange(.fixed,
                    "The app inside the download now carries its own notarization ticket. "
                    + "Copying Baton out of the disk image and opening it on a Mac that is "
                    + "offline could show a Gatekeeper warning before this."),
                HelpWhatsNewChange(.fixed,
                    "The close button in the full player works again. It was renamed in August "
                    + "and nothing noticed."),
                HelpWhatsNewChange(.improved,
                    "Every release from now on carries the exact commit it was built from, "
                    + "readable from the app itself. A crash report can name the source it came "
                    + "from rather than a version number that several builds could share."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.12",
            date: "August 2026",
            highlight: "Spoken summaries dim the music again, however quietly you were listening.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A spoken summary now lowers the music whatever volume it was at. If you "
                    + "were already listening at or below the level in Settings \u{2192} Playback "
                    + "\u{2192} Duck to, nothing dimmed at all and every announcement talked over "
                    + "music at full level."),
                HelpWhatsNewChange(.improved,
                    "Duck to still means what it says whenever it can. At a normal listening "
                    + "level a 20% duck lands on 20% exactly as before; only when that would "
                    + "not dim anything is the same figure applied to the level you are at."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.11",
            date: "August 2026",
            highlight: "Your iPhone now handles downloads the way this Mac already did.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Nothing changes on the Mac in this release. The rule it uses for Download "
                    + "and Remove Download now lives in the code both apps share, so Baton for "
                    + "iPhone offers the same choices instead of only ever saying Download."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.10",
            date: "August 2026",
            highlight: "A setting you change on the Mac now reaches your iPhone, and stays changed.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Settings changed on this Mac now travel to your iPhone. They never did: the "
                    + "Mac was not recording when you changed something, so every change it made "
                    + "looked to the sync like a setting nobody had touched."),
                HelpWhatsNewChange(.fixed,
                    "A setting changed here also stops reverting. The same missing record made "
                    + "the iPhone's copy look newer than yours, so your crossfade or EQ could go "
                    + "back to its old value a minute after you set it."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.9",
            date: "August 2026",
            highlight: "Rename or delete a clipping here and your iPhone follows.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Renaming a clipping now changes its name on your iPhone too, and deleting "
                    + "one can remove it from both. Until now each device kept its own idea of "
                    + "what a clipping was called and whether it still existed."),
                HelpWhatsNewChange(.added,
                    "Deleting a clipping asks what you mean: remove it from this Mac and leave "
                    + "whatever is on your iPhone, or delete it everywhere. A single Delete had "
                    + "to guess, and either guess is wrong half the time."),
                HelpWhatsNewChange(.improved,
                    "A clipping you delete stays deleted, even on a device that was switched off "
                    + "at the time and only catches up a week later."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.8",
            date: "August 2026",
            highlight: "Clippings: keep a reading as audio, and find it later by something it said.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Read something aloud, then choose File \u{2192} Keep Reading in Clippings. It "
                    + "is kept in a Clippings screen alongside your music, plays through the "
                    + "ordinary player, and works with no server and no network behind it."),
                HelpWhatsNewChange(.added,
                    "A clipping can be found by a phrase from the middle of it. The words are "
                    + "kept with the audio, so searching for what was said works even when you "
                    + "have forgotten what it was called. Nothing else in Baton can be found "
                    + "that way, and clippings turn up in the main Search too."),
                HelpWhatsNewChange(.added,
                    "If you run the home gateway, a clipping you keep travels to your iPhone and "
                    + "appears there under Library \u{2192} Clippings."),
                HelpWhatsNewChange(.improved,
                    "A clipping no longer offers a rating, a like, a download or radio. Every one "
                    + "of those needs a server and a clipping has none, so they were controls "
                    + "that could only ever look like they worked. Deleting one now says plainly "
                    + "that there is no other copy."),
                HelpWhatsNewChange(.fixed,
                    "When your speech server cannot be reached because macOS is blocking Baton "
                    + "from your local network, Baton now says so and points at the setting, "
                    + "instead of blaming a server that is running perfectly well."),
                HelpWhatsNewChange(.fixed,
                    "Reading a two-column page aloud no longer reads straight across the gap "
                    + "between the columns, which turned two paragraphs into one piece of "
                    + "fluent nonsense."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.7",
            date: "August 2026",
            highlight: "Send Baton several things to read and it reads them all, one after another.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "A new reading used to cancel whichever one was already going, so handing "
                    + "Baton three articles read only the third. They now queue and are read in "
                    + "turn, and the speaking window says how many are still to come. To stop "
                    + "everything, close that window."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.6",
            date: "August 2026",
            highlight: "The \u{201C}more waiting\u{201D} count now goes down and disappears, instead of getting stuck.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "After several summaries had all been read out, the speaking window could sit "
                    + "on \u{201C}7 more waiting\u{201D} with nothing playing and nothing left to "
                    + "play. It was counting two different things as though they were one: "
                    + "summaries queued to be spoken, and summaries waiting for you to press Play. "
                    + "It now counts only what is still going to be spoken."),
                HelpWhatsNewChange(.fixed,
                    "A summary that Baton reads out immediately no longer also leaves a Play "
                    + "button waiting for you. There was nothing left to agree to, so those piled "
                    + "up with no way to clear them."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.5",
            date: "August 2026",
            highlight: "Agent voices are a list you write, not a pool of five.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Settings, Speech, Agent voices is now a list you add to, as long as you "
                    + "like: a label, a voice, and a button to hear it. 0.17.4 gave you five "
                    + "slots and worked out which one each agent got from its name, which could "
                    + "not keep the promise that mattered: five names land on five different "
                    + "slots only about one time in twenty, so projects shared a voice and the "
                    + "remedy was to go and override it. Saying which voice you want is simpler "
                    + "than a rule that has to be corrected."),
                HelpWhatsNewChange(.added,
                    "Add one Baton has heard fills in the label from the agents that have "
                    + "already spoken, so you never have to guess the exact spelling one sends."),
                HelpWhatsNewChange(.improved,
                    "Anything not in the list speaks in a voice from outside it, the same one "
                    + "every time. A project you named never shares its sound with one you "
                    + "did not, and an unnamed one is still recognisable before you add it."),
                HelpWhatsNewChange(.fixed,
                    "Agent voices sits near the top of the Speech settings now. It was below "
                    + "the delivery and read-aloud settings, where it took three scrolls and a "
                    + "good guess to find."),
                HelpWhatsNewChange(.added,
                    "Stop half way through an article and Baton keeps your place. File "
                    + "\u{2192} Resume Reading carries on from the sentence you had reached. It "
                    + "holds up to five unfinished readings for seven days, and what it holds is "
                    + "the cleaned text you actually heard, so anything that looked like a "
                    + "password or a key was already gone. Finish an article and its entry goes; "
                    + "you can forget the lot whenever you like, from that menu or from Settings."),
                HelpWhatsNewChange(.fixed,
                    "When several agents spoke at once, only the last one left a message you "
                    + "could act on. Each new summary replaced the one waiting, so summaries "
                    + "quietly disappeared without ever being seen or heard \u{2014} and the "
                    + "agent that sent one was told it had been shown. They now take turns, and "
                    + "the speaking window says how many are still waiting."),
                HelpWhatsNewChange(.added,
                    "A reading you save as an audio file is offered to your other devices, if "
                    + "you run the home gateway. Nothing changes if you do not."),
                HelpWhatsNewChange(.fixed,
                    "Running Baton's own tests no longer speaks out loud. The test app is Baton, "
                    + "so a test run used to talk over whatever you were doing, which sounded "
                    + "exactly like Baton itself going wrong."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.4",
            date: "August 2026",
            highlight: "Every agent gets its own voice.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Closing the window during a long reading dismissed one sentence and the "
                    + "article carried on, opening the window again for the next one. Baton reads "
                    + "a document sentence by sentence, and closing the window stopped the "
                    + "sentence you could hear without stopping the ones being prepared behind "
                    + "it. Closing now ends the whole reading, which is what it looked like it "
                    + "was doing."),
                HelpWhatsNewChange(.improved,
                    "The name of the agent that sent a summary now appears at the top of the "
                    + "summary window instead of being read out before it. It used to be spoken "
                    + "only when the speaker changed, so it was missing from the summaries where "
                    + "you were already oriented and present on the ones where a name cost you a "
                    + "second of listening. Showing it puts it on every summary and gets you to "
                    + "the words sooner."),
                HelpWhatsNewChange(.added,
                    "Baton keeps five favourite voices, and every agent that sends a session "
                    + "name speaks in one of them. Which one comes from the name itself, so a "
                    + "project sounds the same today, tomorrow, and on your other Mac. With a "
                    + "few agents running you know who finished without looking at anything. "
                    + "Two projects can land on the same voice, which is ordinary with five of "
                    + "each; Settings shows you when it happens and you pin one to a different "
                    + "voice. The five also sit at the top of every voice picker, which helps "
                    + "when one server offers fifty-four of them. Settings, Speech, Favourite "
                    + "voices."),
                HelpWhatsNewChange(.fixed,
                    "The speech server badges in Settings told you the truth once and then "
                    + "stopped. They were checked when the window opened and never again, so a "
                    + "server you started afterwards went on reading unreachable until you "
                    + "pressed Refresh. That is backwards from what you are usually doing on "
                    + "that screen, which is bringing a server up. They now keep themselves "
                    + "current while the window is open, and re-check the moment you come back "
                    + "to Baton."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.3",
            date: "August 2026",
            highlight: "A long reading stays in the voice it started in.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Reading a long article could change voice part-way through and stay changed. "
                    + "Baton prepares each sentence a little ahead of the one being spoken, so "
                    + "between sentences it sits idle, sometimes long enough that a speech "
                    + "server closes the connection. The next sentence then failed instantly, and "
                    + "one failure was enough to hand the rest of the article to the built-in "
                    + "macOS voice. Short readings never paused long enough to hit it, which is "
                    + "why it only showed up on the long ones. Baton now retries, and only gives "
                    + "up on a server that fails twice in a row."),
                HelpWhatsNewChange(.fixed,
                    "The first word of a summary went missing on a Bluetooth speaker. A Bluetooth "
                    + "speaker powers its radio down when nothing is playing and takes a moment "
                    + "to wake, and that moment landed on the start of the line. Baton now holds "
                    + "a little silence first, and only over Bluetooth, so wired and built-in "
                    + "output are never delayed. Speakers vary a lot, so the wait is adjustable "
                    + "in Settings under Speech."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.2",
            date: "August 2026",
            highlight: "The read-aloud shortcut now works in a browser, and any reading can be saved as an audio file.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The keyboard shortcut did nothing in Chrome. A browser does not hand over "
                    + "its selection the way a terminal does, so Baton copies it instead. But "
                    + "it was sending the copy while you were still holding the shortcut's "
                    + "own keys, so the browser saw a different keystroke and copied nothing. "
                    + "Baton beeped and read nothing, which looked exactly like having nothing "
                    + "selected. Fixed, and the shortcut now works wherever you can select text."),
                HelpWhatsNewChange(.added,
                    "File \u{2192} Save Reading as Audio\u{2026} keeps a reading as an audio file. "
                    + "Read a long article at your desk and listen to it on a walk. Readings are "
                    + "still never saved on their own: the only thing written is the file you "
                    + "asked for, where you chose to put it."),
                HelpWhatsNewChange(.added,
                    "An agent can hand Baton a document to read. Pulling the article out of a web "
                    + "page rather than the navigation and the cookie banner is work an agent "
                    + "driving the browser has already done, so it passes Baton the text and "
                    + "Baton reads it. You do not need to grant anything or switch anything on."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.1",
            date: "August 2026",
            highlight: "A gateway address typed with a /v1 on the end now works instead of failing to connect.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Baton asks for two addresses on the same screen and they wanted opposite "
                    + "shapes: the model provider needs a /v1 at the end, the home gateway needs "
                    + "none. Copying the shape from one field to the other produced a doubled "
                    + "/v1, a failed connection, and a message saying the address was not a "
                    + "gateway \u{2014} which was true, and no help at all. A trailing /v1 is now "
                    + "simply dropped, on both the Mac and the phone, and both screens say which "
                    + "shape they want."),
                HelpWhatsNewChange(.fixed,
                    "The same address was used for shared settings between your Mac and your "
                    + "phone, so the identical mistake could stop the equalizer, podcasts and "
                    + "search history from travelling \u{2014} without ever saying so."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.17.0",
            date: "August 2026",
            highlight: "Baton can read what's on your screen out loud \u{2014} an article in Chrome, the tail of a long build \u{2014} in the same voices it uses for spoken summaries.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Select text anywhere and choose Services \u{2192} Speak with Baton, and it "
                    + "reads it aloud. Your music ducks underneath and comes back at the level it "
                    + "was. There is nothing to set up and nothing to grant: the system hands the "
                    + "text over."),
                HelpWhatsNewChange(.added,
                    "A keyboard shortcut for the same thing, in Settings \u{2192} Speech \u{2192} "
                    + "Read aloud. Deliberately not set out of the box, so Baton cannot take a "
                    + "combination you already use \u{2014} click the recorder and press what you "
                    + "want. It asks for Accessibility the first time you use it, and explains why."),
                HelpWhatsNewChange(.added,
                    "Anything shaped like a credential \u{2014} API keys, tokens, bearer headers, "
                    + "private keys \u{2014} is removed before a word is spoken. Terminal output is "
                    + "exactly where such things sit, so the check runs on every reading."),
                HelpWhatsNewChange(.added,
                    "Text is cleaned up for the ear first. Colour codes and shell prompts go, but "
                    + "the command you typed stays; a commit hash becomes \u{201C}a forty-character "
                    + "hash\u{201D}; a block of code is announced rather than having its punctuation "
                    + "read out; and web navigation and cookie banners are dropped. If a selection "
                    + "spans several commands, only the last one's output is read."),
                HelpWhatsNewChange(.added,
                    "The speaking window follows a reading sentence by sentence, scrolling as it "
                    + "goes, and pause, resume and stop work throughout. Readings are never saved: "
                    + "one plays and it is gone, and Spoken Summaries stays a record of what your "
                    + "agents told you."),
                HelpWhatsNewChange(.added,
                    "Optionally, a different voice per app, so a browser and a terminal sound "
                    + "different and you can tell where the text came from without looking. Off "
                    + "until you turn it on."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.25",
            date: "August 2026",
            highlight: "Your music friend's setup now follows you between this Mac and your iPhone, instead of quietly staying behind.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "The music friend's provider, model and API base URL never actually "
                    + "crossed between a Mac and a phone. Both devices reported a successful "
                    + "sync while storing that setting under different names, so each one kept "
                    + "its own copy and neither ever saw the other's. They now share it."),
                HelpWhatsNewChange(.fixed,
                    "Pairing a phone carries the music friend's API key along with everything "
                    + "else it already carried \u{2014} your server passwords, your ListenBrainz "
                    + "and Last.fm tokens, your discovery keys. Scanning the code should leave "
                    + "you with nothing to paste."),
                HelpWhatsNewChange(.improved,
                    "More of your settings keep themselves in step: whether to look up missing "
                    + "lyrics, which service you scrobble to, and the streaming quality you "
                    + "chose for Wi-Fi and for cellular."),
                HelpWhatsNewChange(.improved,
                    "Help explains how to turn the music friend on, step by step, and the "
                    + "window no longer sends you to a Settings pane that does not exist. "
                    + "Shared settings, the gateway that carries them, the iPhone widgets and "
                    + "Live Activity, Siri and Shortcuts, and lyrics are all written up for "
                    + "the first time."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.24",
            date: "August 2026",
            highlight: "Music that stopped after the Mac slept starts again on its own, instead of showing \u{201C}playing\u{201D} while nothing comes out.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Leaving Baton open overnight could leave it stuck: the transport said it "
                    + "was playing, the track sat at 0:00, and there was no sound. Pressing "
                    + "pause and play again did not help, and neither did skipping to another "
                    + "track \u{2014} only quitting and reopening did. macOS switches off the audio "
                    + "hardware when the Mac sleeps and does not always tell an app it has done "
                    + "so, and Baton went on believing it was playing."),
                HelpWhatsNewChange(.fixed,
                    "Baton now watches the playhead rather than only the buffer ahead of it. "
                    + "When audio is ready to play and the position stops moving, it restarts "
                    + "its audio output and carries on from where it was, using the audio it "
                    + "had already downloaded rather than fetching it again."),
                HelpWhatsNewChange(.improved,
                    "If that recovery cannot get sound flowing again, Baton now says so instead "
                    + "of sitting silent. A stall it cannot fix is at least one you can see."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.23",
            date: "August 2026",
            highlight: "A radio station and a track can no longer play at the same time \u{2014} on the phone they did, and on the Mac there was one way in.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "On the iPhone, tuning an internet-radio station stopped the music, but "
                    + "starting a track did not stop the station: tap a song while one was on "
                    + "the air and you heard both. The Mac has always ended the broadcast when "
                    + "a track starts; the phone was never taught to."),
                HelpWhatsNewChange(.fixed,
                    "Resuming mid-track no longer comes up underneath a live stream. Pressing "
                    + "play from anywhere that isn't radio-aware \u{2014} the phone's mini player, "
                    + "a resume sent over the chat or MCP control surface \u{2014} used to restart "
                    + "the library without the station noticing."),
                HelpWhatsNewChange(.improved,
                    "The phone now follows the Mac for the rest of it too: the play and next "
                    + "keys on your headphones, lock screen and car drive the station while it "
                    + "holds the output rather than the queue behind it, and a sleep timer "
                    + "takes the station off the air along with the music."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.22",
            date: "August 2026",
            highlight: "Lyrics no longer open with a line out of the file's own header, and where that header set a timing offset it is finally used.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "A lyric sheet could open with a line like [offset:-47682] above the first "
                    + "verse. That is part of the header an LRC file carries about itself, "
                    + "alongside the artist and the running time, and your server hands it "
                    + "over with everything else, so Baton showed it as though the song said "
                    + "it. The header is removed now. Section markers you actually wrote, like "
                    + "[Chorus], are left alone."),
                HelpWhatsNewChange(.improved,
                    "Where that header sets a timing offset, the offset is now applied to the "
                    + "scroll-along instead of being thrown away with the rest of the header. "
                    + "On the file that prompted this it was 47 seconds, which is the "
                    + "difference between lyrics that follow the song and lyrics that do not."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.21",
            date: "August 2026",
            highlight: "Every service you can configure now tells you whether it is actually answering, and a song transcribes to its lyric again.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Settings now says whether each service is actually answering. The music "
                    + "server, both speech hosts, the transcription host, ListenBrainz, "
                    + "Last.fm and the shared-settings gateway are all checked when you open "
                    + "the screen, and again whenever you ask. A green light always means a "
                    + "request that just happened, never that a key is filled in. Editing an "
                    + "address clears it, because it belonged to the address that was "
                    + "checked."),
                HelpWhatsNewChange(.fixed,
                    "A refused password and a server that is not there now read differently. "
                    + "They need different things from you: one is a credential to paste "
                    + "again, the other is a network to go and look at. Reporting both as not "
                    + "connected is how you spend an evening re-typing a password that was "
                    + "always correct."),
                HelpWhatsNewChange(.fixed,
                    "Scrobbling to ListenBrainz used to show a green tick for anything at all "
                    + "in the token field, so a token with a character missing looked exactly "
                    + "like a working account. Baton now asks ListenBrainz. Last.fm is asked "
                    + "too, which catches a session you revoked from their own settings page."),
                HelpWhatsNewChange(.fixed,
                    "Transcribing a song works again. The last release stopped asking the "
                    + "recogniser to skip non-speech audio when the track was music, on the "
                    + "theory that the filter was throwing the singing away. On one host that "
                    + "turned a four-minute song into four hundred repetitions of the word I, "
                    + "which Baton then correctly discarded, leaving a track full of vocals "
                    + "reported as having no speech in it. The filter is back on. If songs "
                    + "come out badly for you, the recogniser is the thing to change: WhisperX "
                    + "reads sung vocals, plain faster-whisper mostly does not."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.20",
            date: "August 2026",
            highlight: "A song no longer transcribes to a wrong sentence, summaries work on iPhone, and the transcript guide is findable by its own name.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Transcribing a song used to produce nonsense. Speech recognition does not "
                    + "go quiet over music, it invents: one track came back as the word Yeah "
                    + "repeated down the whole panel. Baton now asks the recogniser to skip "
                    + "everything that is not speech, and refuses to show a result that covers "
                    + "almost none of the track \u{2014} Riders on the Storm produced a single "
                    + "1.7-second fragment of a seven-minute song, reading as a garbled line of "
                    + "the lyric. It says there is no speech in the track instead, and points "
                    + "you at the Lyrics panel, which is what you wanted for a song."),
                HelpWhatsNewChange(.added,
                    "iPhone can summarize an episode now. The sheet could show a summary but "
                    + "gave you no way to make one, so on the phone it was a feature you could "
                    + "only ever look at."),
                HelpWhatsNewChange(.improved,
                    "The transcript guide is called Transcripts and summaries. It was filed "
                    + "under Reading what was said, which is a fine sentence and a poor label: "
                    + "the word transcript appeared nowhere in the heading, so scanning the "
                    + "contents for it found nothing."),
                HelpWhatsNewChange(.improved,
                    "The Transcription setting on iPhone has a Learn more link, and the guide "
                    + "now gives both settings paths rather than only the Mac's."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.18",
            date: "August 2026",
            highlight: "Podcasts can be read as well as heard: a timed transcript, tappable to jump anywhere, and a summary with chapter marks.",
            changes: [
                HelpWhatsNewChange(.added,
                    "A Transcript panel in the full-screen player, and a transcript button on "
                    + "iPhone. Send a podcast episode to a Whisper server you run and Baton "
                    + "keeps what comes back: every line carries a timestamp, the current one "
                    + "highlights and scrolls as the episode plays, and tapping any line jumps "
                    + "there. An hour of talk was the one thing in a library you could not skim."),
                HelpWhatsNewChange(.added,
                    "Summarize writes an overview plus timestamped sections that work as "
                    + "chapter marks, each one tappable. It summarizes the episode ten minutes "
                    + "at a time and then summarizes those, which is what lets a model with a "
                    + "small context handle a long episode at all."),
                HelpWhatsNewChange(.added,
                    "Two new agent tools, music_transcript and music_summarize_track, so you "
                    + "can ask what an episode said about something without listening to it "
                    + "again. Both take a start and end time, so an agent reads the part it "
                    + "needs instead of the whole hour."),
                HelpWhatsNewChange(.improved,
                    "Transcription stays off until you set a host in Settings, Speech, and "
                    + "it never runs on its own. There is no background pass over your "
                    + "library and nothing when you subscribe to a feed. Summarizing "
                    + "refuses a model that is not on your own network, because a "
                    + "transcript is everything that was said in something you listened to."),
                HelpWhatsNewChange(.improved,
                    "When the transcription server cannot be reached, the panel says "
                    + "unavailable rather than showing an error. On a phone away from home "
                    + "that is the ordinary state of affairs, not a fault."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.17",
            date: "August 2026",
            highlight: "Find More Like This asks only the services you choose, and the audio engine loses a long list of bugs.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Find More Like This has a switch for each service now. A key used to be "
                    + "the only way to turn one on, so having a Last.fm key and not wanting "
                    + "Last.fm results was unsayable, and there was no way at all to leave "
                    + "MusicBrainz out. On iPhone there was nowhere to enter a key, which left two "
                    + "of the four sources permanently off. Keys have moved to the Keychain, "
                    + "and a Test button says whether one works before you save it."),
                HelpWhatsNewChange(.fixed,
                    "The music friend was being told the artist was Optional(\"Debussy\"). "
                    + "Every request carries a line about what is playing, and it passed the "
                    + "artist through unwrapped, so the friend read the debugger\u{2019}s "
                    + "spelling of the name, or nothing at all when a tag was missing. The "
                    + "placeholder [unknown] was reaching the like, rate and similar-songs "
                    + "replies the same way."),
                HelpWhatsNewChange(.improved,
                    "Music ducking under a spoken summary is a slope now. It used to drop "
                    + "the instant the voice started and jump back the instant it finished, "
                    + "and because the music keeps playing through both moments, you heard "
                    + "each one."),
                HelpWhatsNewChange(.improved,
                    "Spoken summaries come out of the speaker you chose. The output picker "
                    + "moved music and nothing else, so routing Baton to a kitchen speaker "
                    + "and asking for a summary still played it out of the laptop."),
                HelpWhatsNewChange(.fixed,
                    "All of these need the experimental audio engine switched on in Settings, "
                    + "Playback. Mute did nothing from any of the "
                    + "four places that offer it. Changing the output device while paused "
                    + "froze the playhead. The per-app output picker appeared for podcasts "
                    + "and downloads, which it cannot route. A device change re-downloaded "
                    + "audio already on disk. A dead stream could hang, or cost half a minute "
                    + "of silence before the queue moved on. And seeking inside a track the "
                    + "server does not transcode re-fetched it from the beginning, which on "
                    + "an hour-long set made those tracks close to unplayable."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.16",
            date: "August 2026",
            highlight: "Help search works, lyrics turn up, and you can look past your own library.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Searching Help found nothing. Not \u{201C}nothing for that word\u{201D} \u{2014} "
                    + "nothing for any word, in every version that has shipped with the Help "
                    + "window. Type \u{201C}scrobb\u{201D} now and you get Scrobbling."),
                HelpWhatsNewChange(.improved,
                    "Lyrics turn up far more often. A track tagged \u{201C}Wearing My Shoes "
                    + "(Louis Bailar\u{2019}s radio Chillout)\u{201D} by \u{201C}Aura feat. Dani "
                    + "Senior\u{201D} is filed as a slightly different remix by just "
                    + "\u{201C}Aura\u{201D}, and an exact match can\u{2019}t survive that. Baton "
                    + "now searches as well, and only accepts a match whose length agrees \u{2014} "
                    + "so the right words scroll against the right song, or none do. Separately, "
                    + "songs played from an album or the queue were never looked up at all."),
                HelpWhatsNewChange(.added,
                    "Find More Like This, on any track. \u{201C}More like this\u{201D} has always "
                    + "meant your own library; this asks the public catalogues what else is out "
                    + "there, and hands you a link. Ask the music friend for it too. Off until "
                    + "you turn it on in Settings, Playback: it sends the artist and title and "
                    + "nothing else, and two of its four sources need no account at all."),
                HelpWhatsNewChange(.improved,
                    "Unsubscribing from a podcast now travels between your Mac and your iPhone. "
                    + "It used to be handed straight back by whichever device still had the "
                    + "show. Subscribing already worked, and still does."),
                HelpWhatsNewChange(.improved,
                    "Help covers what the app actually does. Later had no page at all; Folders "
                    + "predated the browser it became; Scrobbling explained itself thoroughly "
                    + "without ever saying what it is for. There is a guided tour of the music "
                    + "friend, the friend\u{2019}s window has a way into Help, and Settings\u{2019} "
                    + "Agents and Friend Log panes are documented."),
                HelpWhatsNewChange(.fixed,
                    "On iPhone: the full-screen player no longer pushes the star rating off the "
                    + "bottom edge, and the Downloads row counts downloads rather than the "
                    + "things you saved for later."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.15",
            date: "August 2026",
            highlight: "No more \u{201C}Unknown\u{201D}, and titles read the way they were written.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "An artist Baton doesn\u{2019}t know is simply not shown, instead of the "
                    + "word \u{201C}Unknown\u{201D} sitting under the title. The line is left "
                    + "out entirely, so the title gets the space."),
                HelpWhatsNewChange(.fixed,
                    "Titles imported from YouTube carried odd full-width lookalikes where "
                    + "quotes, pipes and slashes belong \u{2014} a downloader substitutes them "
                    + "because those characters can\u{2019}t go in a filename, and the "
                    + "filenames became tags. They read normally now. Nothing else about a "
                    + "title is changed: emoji, capitals and long names are yours."),
                HelpWhatsNewChange(.improved,
                    "The music friend says \u{201C}Clair de Lune is paused\u{201D} rather than "
                    + "\u{201C}Clair de Lune by [unknown] is paused\u{201D}."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.14",
            date: "August 2026",
            highlight: "Talk to your music friend, and it talks back.",
            changes: [
                HelpWhatsNewChange(.added,
                    "The music friend window has a microphone. Click it, say what you want, "
                    + "and click again to send \u{2014} the music ducks while you speak and "
                    + "comes back after. If you asked out loud, the answer is read back to "
                    + "you; if you typed it, it is not."),
                HelpWhatsNewChange(.improved,
                    "Mixes shaped by mood now use tempo measured from your own audio, not "
                    + "just the BPM tag your server happened to have. Most libraries tag "
                    + "almost nothing, so \u{201C}something upbeat\u{201D} used to reorder a "
                    + "handful of tracks and leave the rest alone. Baton measures tracks it "
                    + "already has on disk, and never downloads anything to do it."),
                HelpWhatsNewChange(.fixed,
                    "A thumbs-up or thumbs-down in the friend window is remembered when you "
                    + "reopen it, and an answer the friend gives on its own \u{2014} after "
                    + "picking between options for you \u{2014} now appears in the "
                    + "conversation instead of nowhere."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.13",
            date: "August 2026",
            highlight: "The music friend comes to the Mac.",
            changes: [
                HelpWhatsNewChange(.added,
                    "Talk to your music friend in its own window \u{2014} Go \u{203A} Music "
                    + "Friend, or Command-Shift-F. Ask for something to play, ask what this "
                    + "is, or tell it what you are in the mood for, and it drives this Mac's "
                    + "player. It is the same friend that has been answering on Telegram and "
                    + "Discord all along, so it already knows what you listen to, and what "
                    + "you rate here counts the same as what you rate there."),
                HelpWhatsNewChange(.improved,
                    "Plain commands like \u{201C}pause\u{201D} or \u{201C}next\u{201D} are "
                    + "understood directly and answer instantly, without asking a model."),
                HelpWhatsNewChange(.fixed,
                    "With gapless playback on, removing the track queued up next could leave "
                    + "its audio playing under the following track's name. Baton was "
                    + "matching the queued track by its position, and removing a track "
                    + "shifts a different song into that position."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.12",
            date: "August 2026",
            highlight: "The listening trend stops drawing dashes on a quiet week.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "History's trend strip drew a mark for every day you played nothing, "
                    + "so a week with a single play came out as a row of dashes with one "
                    + "block at the end. Quiet days are quiet now, along a single baseline "
                    + "\u{2014} and the strip stays out of the way entirely until there is "
                    + "more than one day's listening to show."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.11",
            date: "August 2026",
            highlight: "Housekeeping \u{2014} nothing on screen changes in this one.",
            changes: [
                HelpWhatsNewChange(.improved,
                    "Baton now keeps the alphabetical index your server sends with its "
                    + "artist and folder lists, instead of rebuilding one from the names. "
                    + "The iPhone app uses it today; on the Mac this is groundwork, and "
                    + "nothing you can see has changed."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.10",
            date: "August 2026",
            highlight: "The doors the Mac never had, and a brand that was never registered.",
            changes: [
                HelpWhatsNewChange(.fixed,
                    "Baton's orange was compiled into the app and never named as the accent, "
                    + "so every selection, link and control fell back to system blue \u{2014} "
                    + "beside orange badges."),
                HelpWhatsNewChange(.added,
                    "Shortcuts and Siri. The Mac had no App Intents at all, so Baton could be "
                    + "driven by an agent over its own socket but not by a two-step Shortcut. "
                    + "Play, pause, next, previous, like, and play-by-search."),
                HelpWhatsNewChange(.added,
                    "A `baton://` link opens the Mac app now, the way it already opened the "
                    + "phone. Drag a track onto a playlist in the sidebar or onto the queue "
                    + "button \u{2014} drag worked only *inside* a list before."),
                HelpWhatsNewChange(.added,
                    "A Friend Log in Settings. Every Telegram and Discord exchange has been "
                    + "recorded since the log shipped; there was simply no way to read one or "
                    + "tell it that it was wrong. Now there is, with what it has learned "
                    + "listed and removable."),
                HelpWhatsNewChange(.added,
                    "Lyrics from LRCLIB when your files have none \u{2014} off by default, "
                    + "since it is the one lookup that leaves your own server. And a "
                    + "System/Light/Dark setting: the library window was always dark while "
                    + "Settings followed the system, so the app disagreed with itself."),
                HelpWhatsNewChange(.improved,
                    "Arrow keys work in the grids, which are the default layout and were "
                    + "keyboard-dead. The focus ring is back for the whole window \u{2014} one "
                    + "line was suppressing it everywhere. VoiceOver announces the toasts that "
                    + "confirm queueing and downloading, and reads sidebar selection and counts."),
                HelpWhatsNewChange(.improved,
                    "Cover art is cached and decoded once. Every grid card was decoding the "
                    + "same image twice, across twenty screens, with no cache behind it."),
                HelpWhatsNewChange(.fixed,
                    "An hour-long mix showed a nonsense time \u{2014} 70:23 instead of 1:10:23 "
                    + "\u{2014} in the player, the track lists, and what the friend said back in "
                    + "chat."),
                HelpWhatsNewChange(.fixed,
                    "Queueing the same song twice made the queue reorder and delete the wrong "
                    + "rows, and starting a radio played your seed track twice."),
                HelpWhatsNewChange(.fixed,
                    "Hovering a volume or scrub slider swallowed every scroll event in the "
                    + "application, including in other windows."),
                HelpWhatsNewChange(.fixed,
                    "Continue listening showed a placeholder note for every podcast episode "
                    + "whose artwork was fine two screens away."),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.9",
            date: "August 2026",
            highlight: "Skip to the next track and the playhead starts where it should.",
            changes: [
                HelpWhatsNewChange(.fixed, "Clicking next while a track was playing loaded the new one but "
                        + "left the playhead part-way along, showing a position the new track "
                        + "had never reached. The experimental engine was fixed for this in "
                        + "0.16.6; the standard player had the same bug and kept it."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.8",
            date: "August 2026",
            highlight: "Correctness in the experimental engine, and a music friend that learns.",
            changes: [
                HelpWhatsNewChange(.fixed, "On the experimental audio engine: a stream that ended early "
                        + "could advance the queue mid-song with no recovery, pausing and "
                        + "immediately choosing another track left the new one silent, and "
                        + "a pause during loading was ignored while the app showed paused."
                ),
                HelpWhatsNewChange(.added, "The music friend keeps a record of what it was asked and what it "
                        + "did, and learns from a thumbs-down sent over Telegram or Discord. "
                        + "What you tell it you meant becomes something it remembers, "
                        + "alongside everything else in Baton's memory."
                ),
                HelpWhatsNewChange(.fixed, "Your stall timeout setting had no effect while the experimental "
                        + "engine was playing, and its retry counters never reset after a "
                        + "successful track."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.7",
            date: "August 2026",
            highlight: "The experimental engine no longer works while you are not listening.",
            changes: [
                HelpWhatsNewChange(.improved, "With the experimental audio engine on, Baton kept its audio "
                        + "pipeline running while paused, rendering silence for as long as "
                        + "the app was open: measurably more power paused than playing. "
                        + "The pipeline now sleeps when nothing is playing, and the level "
                        + "meter stops when the engine is not the one playing."
                ),
                HelpWhatsNewChange(.improved, "The equalizer now says where it actually applies: on the "
                        + "standard player it affects downloaded tracks, and music streamed "
                        + "from your server is untouched. That has always been true and was "
                        + "never stated. Settings used to claim the opposite."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.6",
            date: "August 2026",
            highlight: "An experimental audio engine, and a radio that no longer repeats itself.",
            changes: [
                HelpWhatsNewChange(.added, "Settings \u{2192} Advanced \u{2192} Experimental audio engine plays "
                        + "music streamed from your server through Baton's own pipeline. It is "
                        + "what makes the equalizer work on streamed music \u{2014} on the "
                        + "standard player the equalizer has only ever affected downloads. It "
                        + "also lets Baton send its own audio to a chosen speaker without moving "
                        + "every other app's. It costs noticeably more power, so it is off unless "
                        + "you turn it on."
                ),
                HelpWhatsNewChange(.fixed, "Starting a radio from a track listed that track twice at the top of "
                        + "the queue, with the playing indicator on both rows. The same fix "
                        + "removes it from the Related and Because You Liked shelves, which were "
                        + "quietly including the track you were already listening to."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.5",
            date: "August 2026",
            highlight: "The bars move with the music, and the heart is everywhere it should be.",
            changes: [
                HelpWhatsNewChange(.improved, "The bars on the playing track now follow the music itself rather "
                        + "than looping: a bassline pushes the left bar, a hi-hat flicks the "
                        + "right one."
                ),
                HelpWhatsNewChange(.improved, "Albums and artists can be liked, not just songs. The heart appears "
                        + "on any cover you point at, and on the Liked screen you can now "
                        + "un-like from the cover instead of hunting through a menu."
                ),
                HelpWhatsNewChange(.improved, "Hearts stay out of the way until you point at something, so a "
                        + "shelf of liked music is artwork again rather than a row of badges."
                ),
                HelpWhatsNewChange(.fixed, "The button that appears when you point at a cover now shows what "
                        + "pressing it will do \u{2014} pause while that track is playing, "
                        + "play otherwise. It used to offer to play the track you were "
                        + "already listening to."
                ),
                HelpWhatsNewChange(.fixed, "Radio cards no longer jump as the pointer crosses them; they ease "
                        + "like every other screen."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.4",
            date: "August 2026",
            highlight: "Folders, rebuilt as a proper part of the app.",
            changes: [
                HelpWhatsNewChange(.improved, "Folders now works like Albums and Artists: filter and sort, a list "
                        + "or a grid, hover to play, right-click for the full set of actions, "
                        + "and select several at once to queue, download or save them as a "
                        + "playlist."
                ),
                HelpWhatsNewChange(.fixed, "Playing a folder now plays everything inside it, subfolders "
                        + "included. Before, a folder whose music sat in album subfolders "
                        + "played nothing at all."
                ),
                HelpWhatsNewChange(.fixed, "Opening Folders no longer strands the window there \u{2014} the "
                        + "sidebar highlight moved but the page never changed, and it stayed "
                        + "that way after a restart."
                ),
                HelpWhatsNewChange(.improved, "\u{201C}Playing from\u{201D} in the player opens the folder you "
                        + "started, the way it already opened albums and artists."
                ),
                HelpWhatsNewChange(.improved, "Podcasts, Radio and Downloads highlight under the pointer the same "
                        + "way every other screen does."
                ),
                HelpWhatsNewChange(.fixed, "Clearing filter history in Settings now clears every screen's, and "
                        + "those filters travel between your Mac and iPhone. Ten screens were "
                        + "quietly missing from both."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.3",
            date: "August 2026",
            highlight: "Shuffle you can see, and cards that all behave alike.",
            changes: [
                HelpWhatsNewChange(.improved, "The Shuffle action shows whether shuffle is on, and choosing it "
                        + "again stops shuffling. Stopping part-way through a record keeps "
                        + "playing from where you are instead of starting it again."
                ),
                HelpWhatsNewChange(.improved, "The now-playing badge on a card moves while music is running and "
                        + "holds still when it isn\u{2019}t \u{2014} previously it looked the "
                        + "same either way."
                ),
                HelpWhatsNewChange(.fixed, "One mark for the playing track everywhere. Rows showed a speaker "
                        + "while cards showed a moving waveform \u{2014} the same state drawn "
                        + "two ways, sometimes on the same screen."
                ),
                HelpWhatsNewChange(.fixed, "Every card on Home now lifts the same way under the pointer. "
                        + "\u{201C}Jump back in\u{201D} and \u{201C}Continue listening\u{201D} "
                        + "didn\u{2019}t lift at all, and the mix cards lifted about a third as "
                        + "far as everything else."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.2",
            date: "August 2026",
            highlight: "Search history that follows you to the phone.",
            changes: [
                HelpWhatsNewChange(.added, "The Search field's history is now shared with your iPhone, and the "
                        + "phone keeps one too. A query typed on either device is one click "
                        + "away on the other."
                ),
                HelpWhatsNewChange(.added, "Search now also remembers the albums and artists you opened, shown "
                        + "under \u{201C}Recently Opened\u{201D} before you type \u{2014} usually "
                        + "the faster way back, since what you wanted was the record rather "
                        + "than the words you used to find it. Shared with the phone as well."
                ),
                HelpWhatsNewChange(.improved, "The shared lists merge rather than overwrite. Last-write-wins is "
                        + "right for a setting and wrong for a list \u{2014} it would drop "
                        + "everything searched on the quieter device the moment the other one "
                        + "synced."
                ),
                HelpWhatsNewChange(.fixed, "Shared settings now sync on their own \u{2014} at launch, when you "
                        + "switch to Baton, and periodically. Before, the Mac only ever synced "
                        + "when you pressed \u{201C}Sync now\u{201D} in Settings, so anything "
                        + "changed on your iPhone sat there until you happened to go and press "
                        + "a button you had no reason to press."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.1",
            date: "August 2026",
            highlight: "Stops you can hear.",
            changes: [
                HelpWhatsNewChange(.improved, "Pausing, stopping and resuming now actually sound like fades. The "
                        + "previous ramp was short and linear \u{2014} which the ear reads as a "
                        + "cut, because perceived loudness is logarithmic and a linear ramp "
                        + "drops most of its level in the last few milliseconds. It is longer "
                        + "now, shaped to how loudness is really heard, and resuming eases back "
                        + "in rather than snapping on."
                ),
                HelpWhatsNewChange(.fixed, "Changing the volume while a track was fading out snapped it back to "
                        + "full volume for the rest of the fade."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.16.0",
            date: "2026",
            highlight: "Browse by folder, hear what the queue is playing from, and a track that could never be silenced can be again.",
            changes: [
                HelpWhatsNewChange(.added, "Folders \u{2014} browse the library the way it sits on disk, not the "
                        + "way the tags describe it. Open a folder for its subfolders and "
                        + "tracks in file order, and play any folder top to bottom."
                ),
                HelpWhatsNewChange(.added, "Up Next says what is feeding it \u{2014} \u{201C}Playing from "
                        + "Albums\u{201D}. Baton has always known; the panel never said."
                ),
                HelpWhatsNewChange(.added, "Podcast subscriptions travel between this Mac and your iPhone. "
                        + "Subscribe on one and the other picks it up; each device still "
                        + "fetches its own episodes rather than inheriting a stale list."
                ),
                HelpWhatsNewChange(.added, "Albums can sort by year."
                ),
                HelpWhatsNewChange(.fixed, "A crossfade could leave a second track playing that nothing could "
                        + "stop \u{2014} every song chosen afterwards played on top of it. Two "
                        + "pieces of state could disagree about whether a fade was running; "
                        + "now the player itself is the authority."
                ),
                HelpWhatsNewChange(.improved, "Pausing and stopping fade over about a tenth of a second instead of "
                        + "cutting mid-waveform, which is what made them click \u{2014} most "
                        + "audible on bass and on good headphones."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.15.1",
            date: "2026",
            highlight: "Fixes for 0.15.0 \u{2014} the pairing code now appears, and the app ships with its entitlements intact.",
            changes: [
                HelpWhatsNewChange(.fixed, "\u{201C}Show pairing code\u{201D} did nothing. The code was being generated "
                        + "correctly \u{2014} the screen simply never redrew to show it."
                ),
                HelpWhatsNewChange(.fixed, "0.15.0 was signed without its entitlements, so the shipped app ran "
                        + "outside the sandbox it was built for. Releases are now signed with "
                        + "them and refuse to publish if they are missing."
                ),
                HelpWhatsNewChange(.fixed, "0.14.0 and 0.15.0 carried the same build number, so anyone on 0.14.0 "
                        + "was never offered the update. Fixed, and the release now checks."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.15.0",
            date: "2026",
            highlight: "Baton is on your iPhone now \u{2014} and setting it up takes one scan.",
            changes: [
                HelpWhatsNewChange(.added, "Settings \u{2192} Remote \u{2192} Devices shows a pairing code. Point the "
                        + "iPhone app at it and the phone is set up: server, sign-in and your "
                        + "scrobble accounts, without typing any of it on a phone keyboard. The "
                        + "code lasts ninety seconds, works once, and this Mac asks you to "
                        + "approve the device by name before it sends anything."
                ),
                HelpWhatsNewChange(.added, "Shared settings. Your equalizer, crossfade, loudness, radio bans and "
                        + "music-friend setup can follow you between this Mac and your iPhone "
                        + "through your Baton gateway. Optional \u{2014} leave it blank and nothing "
                        + "changes. Your likes, ratings, playlists and play counts already "
                        + "travelled: those live on your Navidrome server."
                ),
                HelpWhatsNewChange(.added, "Baton on Apple Watch. Download to the wrist and leave the phone behind."
                ),
                HelpWhatsNewChange(.improved, "The playback engine, the Subsonic client and the music-friend agent now "
                        + "live in shared frameworks that the Mac, the iPhone and the gateway all "
                        + "run. One implementation means a fix here is a fix everywhere, and the "
                        + "two apps can no longer drift apart in how they behave."
                ),
                HelpWhatsNewChange(.improved, "Downloads verify what they received before trusting it \u{2014} a truncated "
                        + "transcode or a server error dressed up as audio is caught and retried "
                        + "instead of poisoning your library."
                ),
                HelpWhatsNewChange(.fixed, "A stalled stream now recovers on its own instead of sitting silent, and "
                        + "Baton reaches servers behind a reverse proxy that needs custom headers."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.14.0",
            date: "2026",
            highlight: "Your chat remote knows what you listen to, and remembers what you tell it.",
            changes: [
                HelpWhatsNewChange(.added, "Ask it \u{201C}what kind of music do I listen to?\u{201D} and it answers "
                        + "properly \u{2014} your biggest genres, what you\u{2019}ve played most and how "
                        + "often, what you\u{2019}ve liked. It reads that from your own server each "
                        + "day and keeps none of it, so \u{201C}surprise me\u{201D} now comes from your "
                        + "collection instead of a coin flip."
                ),
                HelpWhatsNewChange(.added, "Tell it something that matters \u{2014} \u{201C}no vocals while I\u{2019}m "
                        + "working\u{201D}, \u{201C}the gothic playlists are my partner\u{2019}s\u{201D} \u{2014} "
                        + "and it keeps it. Always with the words you actually used, never a "
                        + "guess about you, and it tells you in the chat every time it writes "
                        + "one. Send `memories` to see everything it keeps, `forget 2` to remove "
                        + "one. There\u{2019}s a switch and a delete-all button in Settings, Remote."
                ),
                HelpWhatsNewChange(.added, "It has the occasional view. When something\u{2019}s worth mentioning \u{2014} "
                        + "that\u{2019}s the 34th play of this one \u{2014} it says so in passing and then "
                        + "plays what you asked for anyway. Never refuses, never lectures, and "
                        + "mentions any one thing at most once a day."
                ),
                HelpWhatsNewChange(.improved, "It sees far more of your library than it used to. Two thirds of what "
                        + "it asked for about your liked songs was being thrown away before it "
                        + "arrived; now it isn\u{2019}t, so recommendations have something to stand on."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.13.1",
            date: "2026",
            highlight: "Fixes a crash when the chat remote looks around your library.",
            changes: [
                HelpWhatsNewChange(.fixed, "With \u{201C}Let it look around first\u{201D} switched on, the first "
                        + "message you sent quit Baton instead of answering it. Nothing was "
                        + "lost and nothing had left your Mac \u{2014} it stopped while gathering "
                        + "the list of things it can do. If you turned the setting on in "
                        + "0.13.0 and gave up on it, it works now."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.13.0",
            date: "2026",
            highlight: "Your chat remote can look through your library before it answers.",
            changes: [
                HelpWhatsNewChange(.added, "Switch on \u{201C}Let it look around first\u{201D} in Settings \u{2192} "
                        + "Remote and plain-English requests stop being one blind guess. Ask for "
                        + "\u{201C}lazy music\u{201D} and instead of \u{201C}nothing matched\u{201D} it "
                        + "checks what your library actually calls things, finds the chillout "
                        + "you tagged \u{201C}chill\u{201D}, and plays it \u{2014} telling you that\u{2019}s "
                        + "what it did."
                ),
                HelpWhatsNewChange(.added, "When two answers are both reasonable \u{2014} two artists sharing a "
                        + "name, a six-hour mix beside a forty-minute set \u{2014} it offers them as "
                        + "buttons instead of guessing. Tap one, or type \u{201C}2\u{201D}. Say "
                        + "nothing and it starts the one it recommended rather than leaving you "
                        + "in silence."
                ),
                HelpWhatsNewChange(.added, "Six new things it (and any connected AI assistant) can read: your "
                        + "genres, your liked songs, similar tracks, artist details, and albums "
                        + "browsed by newest, most-played or random. That\u{2019}s what makes "
                        + "\u{201C}what should I put on?\u{201D} answerable."
                ),
                HelpWhatsNewChange(.improved, "\u{201C}search for dido\u{201D} searched for the word \u{201C}for\u{201D} "
                        + "too, quietly hiding every Dido album and artist. It now drops the "
                        + "word the verb implies."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.9",
            date: "2026",
            highlight: "Asking a chat remote for your playlists is useful again.",
            changes: [
                HelpWhatsNewChange(.improved, "With a big library, \u{201C}list my playlists\u{201D} answered with "
                        + "twenty-five near-identical rows and \u{201C}and 296 more\u{201D} \u{2014} a "
                        + "wall of text you could not act on. It now gives the count and how "
                        + "to open one, including that part of a name is enough: "
                        + "\u{201C}playlist trance\u{201D} finds the first match. Short lists are "
                        + "still printed in full."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.8",
            date: "2026",
            highlight: "The help now walks you through Telegram and Discord setup properly.",
            changes: [
                HelpWhatsNewChange(.improved, "Step-by-step walkthroughs for connecting both chat services, "
                        + "written from real setups: the Discord intent that silently breaks "
                        + "everything when missed, the exact invite permissions and why so few, "
                        + "and why a Telegram group bot ignores unprefixed messages. In this "
                        + "Help window and at batonmusic.app."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.7",
            date: "2026",
            highlight: "The chat remote now knows what\u{2019}s playing.",
            changes: [
                HelpWhatsNewChange(.added, "\u{201C}Add this artist to the queue\u{201D}, \u{201C}who is this\u{201D}, "
                        + "\u{201C}what album is this from\u{201D} \u{2014} references to the current "
                        + "track now resolve, because the player\u{2019}s state travels with every "
                        + "plain-English request. The full 106-query evaluation now routes "
                        + "correctly in every run."
                ),
                HelpWhatsNewChange(.improved, "The bot shows \u{201C}typing\u{2026}\u{201D} while a plain-English request "
                        + "is being worked out, so a local model taking a few seconds no longer "
                        + "looks like a dropped message."
                ),
                HelpWhatsNewChange(.fixed, "Very long replies were refused outright by Telegram and Discord, so "
                        + "the message never arrived at all. Replies are now trimmed to fit, "
                        + "cut on a whole line with a visible mark. Playing a playlist or a "
                        + "built mix also answers in plain words now, instead of a field dump."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.6",
            date: "2026",
            highlight: "A blocked local network no longer claims you\u{2019}re offline.",
            changes: [
                HelpWhatsNewChange(.fixed, "When macOS blocks an app from your local network, it reports it as "
                        + "\u{201C}The Internet connection appears to be offline\u{201D} \u{2014} which is "
                        + "plainly untrue when the chat message asking the question just arrived "
                        + "over the internet. Reaching a model on your own network now names the "
                        + "real cause and where to allow it, and a host that simply isn\u{2019}t "
                        + "answering is told apart from one you aren\u{2019}t permitted to reach."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.5",
            date: "2026",
            highlight: "Queueing by voice now lands in the right place.",
            changes: [
                HelpWhatsNewChange(.improved, "\u{201C}Add the Beatles to the queue\u{201D}, \u{201C}queue up Led "
                        + "Zeppelin\u{201D} and \u{201C}play Bowie next\u{201D} mean three "
                        + "different things, and plain English now tells them apart instead of "
                        + "sometimes replacing what you were listening to. Measured across "
                        + "forty-odd real phrasings against a local model, the routing went from "
                        + "35 in 39 to 42 in 43."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.4",
            date: "2026",
            highlight: "\u{201C}Play the second one\u{201D} now does what you meant.",
            changes: [
                HelpWhatsNewChange(.fixed, "A message starting with a command word was always taken literally, so "
                        + "\u{201C}play the second one\u{201D} searched for a song by that name and found "
                        + "nothing. When a literal reading comes up empty and plain English is "
                        + "switched on, Baton now asks what you meant \u{2014} with the conversation in "
                        + "hand, so a reference to what was just listed resolves."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.3",
            date: "2026",
            highlight: "Follow-up messages now know what you were just talking about.",
            changes: [
                HelpWhatsNewChange(.added, "Ask a chat remote to \u{201C}show me tracks for Dido\u{201D} and then "
                        + "\u{201C}play the second one\u{201D}, and it works. Each chat "
                        + "remembers its last few exchanges, so a follow-up refers to what was "
                        + "just listed instead of searching for the words you typed."
                ),
                HelpWhatsNewChange(.improved, "That memory is deliberately short: it lives only while Baton runs, "
                        + "covers a few recent exchanges, expires after a quiet half hour, and "
                        + "is separate for every chat. Send \u{201C}forget\u{201D} to clear it "
                        + "whenever you like."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.2",
            date: "2026",
            highlight: "Plain English can now run on any model \u{2014} including one on your own hardware.",
            changes: [
                HelpWhatsNewChange(.added, "Natural language now speaks two API dialects, so you can point Baton "
                        + "at whichever model you like: Anthropic, or anything serving the "
                        + "OpenAI chat-completions shape \u{2014} OpenAI, Groq, Together, "
                        + "OpenRouter, and self-hosted vLLM, Ollama, LM Studio or LiteLLM."
                ),
                HelpWhatsNewChange(.added, "A model running on your own machine or network is now a first-class "
                        + "option: nothing leaves your network, and there is no per-message cost. "
                        + "It needs to support tool calling, which the new Test button will tell "
                        + "you in one click."
                ),
                HelpWhatsNewChange(.added, "A Test button beside the connection settings sends one real request "
                        + "the same way a chat message would, so a pass means the next message "
                        + "will work \u{2014} not merely that something answered. When it fails it "
                        + "names the field to fix, rather than relaying a provider\u{2019}s "
                        + "internal wording."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.1",
            date: "2026",
            highlight: "Setting up a chat remote now tells you what to do next.",
            changes: [
                HelpWhatsNewChange(.fixed, "After connecting a Telegram or Discord bot, the Remote pane said "
                        + "\u{201C}No chats authorized yet\u{201D} without showing the link code "
                        + "you need to send \u{2014} it was further down the pane, below the other "
                        + "service. The code now sits with the message, where you read it."
                ),
                HelpWhatsNewChange(.improved, "When plain English is on and the model runs out of room before it "
                        + "picks a command, Baton now says so, instead of reporting that it "
                        + "couldn\u{2019}t understand a request that was perfectly clear."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.12.0",
            date: "2026",
            highlight: "Conduct your music from Telegram or Discord.",
            changes: [
                HelpWhatsNewChange(.added, "Baton can now take commands from a chat app, so the stereo answers "
                        + "to your phone from the couch or the far end of a train line. Connect "
                        + "a Telegram or Discord bot in Settings \u{2192} Remote and send it "
                        + "\u{201C}play kind of blue\u{201D}, \u{201C}vol 40\u{201D}, or "
                        + "\u{201C}next\u{201D} \u{2014} replies carry buttons, so skipping a "
                        + "track is a tap."
                ),
                HelpWhatsNewChange(.added, "Optionally, say it in your own words. Turn on plain English and "
                        + "\u{201C}put on something mellow\u{201D} or \u{201C}make me a "
                        + "40-minute driving mix\u{201D} work too. It needs an API key you "
                        + "provide, and stays off until you add one."
                ),
                HelpWhatsNewChange(.improved, "Nothing about this opens your Mac to the internet: Baton dials out "
                        + "and waits, so no port is opened and nothing needs forwarding. A chat "
                        + "controls nothing until you link it with a code Baton shows you \u{2014} "
                        + "a bot token on its own grants nobody anything."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.6",
            date: "2026",
            highlight: "Your listening history now reflects what you actually listened to.",
            changes: [
                HelpWhatsNewChange(.improved, "Baton now tells your server how much of a track actually played. "
                        + "Servers can only see how much was downloaded, and a long track "
                        + "downloads completely within minutes however briefly you stay \u{2014} so "
                        + "anything built on listening statistics was counting a few minutes of "
                        + "a long mix as having heard all of it."
                ),
                HelpWhatsNewChange(.fixed, "Tracks buffered ahead for gapless playback are now marked as such, so "
                        + "a track you never heard is no longer recorded as a complete play."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.5",
            date: "2026",
            highlight: "No more silent gaps between tracks after resuming or seeking.",
            changes: [
                HelpWhatsNewChange(.fixed, "After resuming a queue part-way through a track, or seeking in a long "
                        + "one, the next track could begin with about twenty seconds of silence "
                        + "before it recovered. The new track was being told it had already "
                        + "played most of the way through."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.4",
            date: "2026",
            highlight: "Seeking in a long mix now works however many times you do it.",
            changes: [
                HelpWhatsNewChange(.fixed, "0.11.3 fixed clicking the playbar in a long track, but only for the "
                        + "first few clicks \u{2014} after that it could still skip to the next "
                        + "track. Seeking again now always gets a fresh attempt."
                ),
                HelpWhatsNewChange(.fixed, "A long track no longer appears to get longer each time you seek in it, "
                        + "which made later clicks land somewhere other than where you aimed."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.3",
            date: "2026",
            highlight: "Clicking the playbar in a long mix goes where you clicked.",
            changes: [
                HelpWhatsNewChange(.fixed, "Clicking partway into a long DJ set or podcast could skip to the next "
                        + "track instead of seeking. A server encoding a track on the fly "
                        + "can\u{2019}t be jumped around in until it has finished, and Baton "
                        + "mistook that for the track ending. It now asks the server to start "
                        + "the stream where you clicked, and no longer treats a stream running "
                        + "out early as a track finishing."
                ),
                HelpWhatsNewChange(.improved, "Tracks your server can send as-is \u{2014} MP3 and AAC \u{2014} are no "
                        + "longer converted on the way to you. They start faster, sound closer to "
                        + "the original, and can be scrubbed freely from the first play."
                ),
                HelpWhatsNewChange(.fixed, "Reopening Baton mid-way through a long track now resumes at the right "
                        + "place, and toggling the equaliser no longer restarts the track."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.2",
            date: "2026",
            highlight: "Ask an assistant for the previous track and you get the previous track.",
            changes: [
                HelpWhatsNewChange(.improved, "An assistant asking for Previous now always steps back a track, "
                        + "however far into the current one you are. The back button in the app "
                        + "is unchanged \u{2014} it still restarts the current track first, the way "
                        + "every music player does."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.1",
            date: "2026",
            highlight: "Asking an assistant for the previous track now goes to the previous track.",
            changes: [
                HelpWhatsNewChange(.fixed, "Previous restarts the current track when you are more than a few "
                        + "seconds in \u{2014} right for a button, wrong for an assistant, whose "
                        + "request always arrives later than that. It can now ask to step back "
                        + "properly. The button behaves exactly as before."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.11.0",
            date: "2026",
            highlight: "Your server can now tell which playlist a track was played from.",
            changes: [
                HelpWhatsNewChange(.added, "Baton tags each stream request with the playlist, album or search "
                        + "it came from. Servers that don\u{2019}t care ignore it; ones that keep "
                        + "listening statistics can finally tell whether a playlist is working, "
                        + "rather than guessing from which tracks it happens to contain."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.10.4",
            date: "2026",
            highlight: "Internal reliability work \u{2014} nothing to see, which is the point.",
            changes: [
                HelpWhatsNewChange(.fixed, "Fixed a test that could fail at random on a busy machine and block a "
                        + "release for no real reason."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.10.3",
            date: "2026",
            highlight: "Genre cards stopped all showing a guitar.",
            changes: [
                HelpWhatsNewChange(.improved, "Each genre now picks an icon that suits it \u{2014} a waveform for Trance, "
                        + "a moon for Gothic, a controller for video-game music \u{2014} instead of "
                        + "every card showing the same pair of guitars."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.10.2",
            date: "2026",
            highlight: "The last two mix cards caught up with the rest.",
            changes: [
                HelpWhatsNewChange(.fixed, "Favorites Radio and Favorites Inbox were still showing a plain "
                        + "colour block while every other card had artwork. Both now have their "
                        + "own, and the fallback used by any future card is dimmer so it no "
                        + "longer stands out."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.10.1",
            date: "2026",
            highlight: "Every mix card now has its own artwork, not just the generated ones.",
            changes: [
                HelpWhatsNewChange(.improved, "Most Played, Just Added, Top Rated, On Repeat, Forgotten Favorites and "
                        + "Discover each got a bespoke backdrop, so the Mixes tab reads as one "
                        + "set rather than two."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.10.0",
            date: "2026",
            highlight: "Every generated playlist now has its own artwork.",
            changes: [
                HelpWhatsNewChange(.improved, "Focus, Daily and Deep Cuts cards each carry a bespoke backdrop chosen "
                        + "to match what the playlist is for \u{2014} steady light trails for Momentum, "
                        + "a desert ember for Lift, cold morning glass for Fresh."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.9",
            date: "2026",
            highlight: "A mix can now carry its own artwork.",
            changes: [
                HelpWhatsNewChange(.added, "Individual mixes can use a bespoke image instead of the generated "
                        + "backdrop. Focus \u{00B7} Deep uses one; every other card keeps its "
                        + "generated mesh."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.8",
            date: "2026",
            highlight: "Mix cards have their own artwork.",
            changes: [
                HelpWhatsNewChange(.improved, "Every mix card now carries a soft mesh-gradient backdrop that is unique "
                        + "to that mix and identical every time you open the app, so cards are "
                        + "recognisable at a glance. Nothing is downloaded to draw them."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.7",
            date: "2026",
            highlight: "Groundwork for better-looking mix cards.",
            changes: [
                HelpWhatsNewChange(.improved, "Reworked how mix cards draw their backdrop."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.6",
            date: "2026",
            highlight: "Playlists your server builds for you now have a home on the Mixes tab.",
            changes: [
                HelpWhatsNewChange(.added, "A \u{201C}From Your Server\u{201D} section on Mixes surfaces playlists that a "
                        + "nightly job or smart-playlist rule generates for you, so they aren\u{2019}t "
                        + "lost among hundreds of hand-made playlists in the sidebar."
                ),
                HelpWhatsNewChange(.fixed, "Genre mixes no longer offer a card for tags that describe nothing. A "
                        + "library where almost every file is tagged \u{201C}Music\u{201D} was showing that "
                        + "as a genre \u{2014} which just offered you the whole library."
                ),
                HelpWhatsNewChange(.improved, "Renamed the built-in \u{201C}Fresh Additions\u{201D} mix to \u{201C}Just Added\u{201D}, so it "
                        + "isn\u{2019}t confused with a server-generated playlist called \u{201C}Fresh\u{201D}."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.5",
            date: "2026",
            highlight: "Searching for a track with an accent or a stroked letter now finds it.",
            changes: [
                HelpWhatsNewChange(.fixed, "Searches containing characters like \u{00F8}, \u{00E9} or \u{00F6} returned nothing, "
                        + "because the server indexes a plain-letter version of every title. "
                        + "Baton now matches the way the server actually stores text, so "
                        + "\u{201C}\u{00F8}neheart\u{201D} or \u{201C}Ti\u{00EB}sto\u{201D} find their tracks."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.4",
            date: "2026",
            highlight: "Reliability work \u{2014} no new buttons, fewer ways for things to go wrong.",
            changes: [
                HelpWhatsNewChange(.improved, "Hardened the assistant control surface against awkward libraries: "
                        + "titles containing semicolons, plus signs or accented characters, "
                        + "duplicate track names, and files with no duration."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.3",
            date: "2026",
            highlight: "Skipping a track now sounds like a transition instead of a cut.",
            changes: [
                HelpWhatsNewChange(.improved, "Pressing Next or Previous blends briefly into the new track rather "
                        + "than cutting. The track you skipped to appears immediately \u{2014} only "
                        + "the sound crossfades."
                ),
                HelpWhatsNewChange(.improved, "Crossfade starts preparing the next track earlier, so the fade is the "
                        + "length you set even when a track takes a moment to load."
                ),
                HelpWhatsNewChange(.added, "What\u{2019}s New is now in the menu bar, next to Check for Updates \u{2014} "
                        + "so you can see what changed without opening a window."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.2",
            date: "2026",
            highlight: "These release notes are back up to date \u{2014} and can\u{2019}t quietly fall behind again.",
            changes: [
                HelpWhatsNewChange(.added, "What\u{2019}s New now covers the releases it had silently skipped, and a "
                        + "release can no longer be published without its entry."
                ),
                HelpWhatsNewChange(.fixed, "When the music server is unreachable, playing specific tracks now "
                        + "reports the connection problem instead of claiming the tracks don\u{2019}t exist."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.1",
            date: "2026",
            highlight: "Tracks now join smoothly even when the next one is still loading.",
            changes: [
                HelpWhatsNewChange(.fixed, "Crossfade no longer fades into silence. The outgoing track now holds "
                        + "its volume until the next one is actually audible, which matters when "
                        + "your server transcodes on the fly and a track takes a moment to start."
                ),
                HelpWhatsNewChange(.added, "An assistant connected over MCP can set the crossfade length, so you "
                        + "can just ask for longer or shorter transitions."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.9.0",
            date: "2026",
            highlight: "An assistant driving Baton can now be precise about what it plays \u{2014} "
                + "and tell you honestly when it couldn\u{2019}t do what you asked.",
            changes: [
                HelpWhatsNewChange(.fixed, "Building a mix no longer quietly ignores the genre or mood you asked "
                        + "for. If nothing in your library matches, it now says so instead of "
                        + "returning your liked songs as though they were the mix."
                ),
                HelpWhatsNewChange(.added, "An assistant can read a playlist back, so it can check what it just "
                        + "built instead of hoping."
                ),
                HelpWhatsNewChange(.improved, "Playlists and playback can be addressed by exact track, so adding "
                        + "\u{201C}that one song\u{201D} no longer sweeps in every similar title."
                ),
                HelpWhatsNewChange(.fixed, "Searches containing a semicolon or a plus sign no longer fail or "
                        + "silently look for the wrong thing."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.8.2",
            date: "2026",
            highlight: "Baton is now installable with Homebrew.",
            changes: [
                HelpWhatsNewChange(.added, "Install and update with \u{201C}brew install --cask baton\u{201D}."
                ),
                HelpWhatsNewChange(.improved, "When an assistant speaks a summary, it now says which assistant is "
                        + "speaking."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.8.1",
            date: "2026",
            highlight: "A small polish to keep these release notes clearer.",
            changes: [
                HelpWhatsNewChange(.improved, "What\u{2019}s New entries can now include a screenshot, so a new "
                        + "feature is easy to recognize at a glance."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.8.0",
            date: "2026",
            highlight: "The item you\u{2019}re playing now stands out at a glance, and you can "
                + "jump straight to it from the full-screen player.",
            image: "WhatsNew080",
            changes: [
                HelpWhatsNewChange(.improved, "The album, playlist, artist, or song you\u{2019}re playing shows as "
                        + "selected (an outline on cards, a highlight in lists), with a speaker "
                        + "badge that appears only while it\u{2019}s actually playing."
                ),
                HelpWhatsNewChange(.added, "In the full-screen player, tap \u{201C}Playing from\u{201D} to open "
                        + "the album, playlist, or artist you\u{2019}re playing."
                ),
                HelpWhatsNewChange(.improved, "Open an album, playlist, or your Liked songs and the playing track "
                        + "scrolls into view on its own, so you don\u{2019}t have to hunt for it."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.7.1",
            date: "2026",
            highlight: "Custom actions now run on any item \u{2014} songs, albums, artists, "
                + "playlists \u{2014} and across a selection, not just single podcast episodes.",
            changes: [
                HelpWhatsNewChange(.added, "Run a custom action from the \u{201C}Actions\u{201D} menu on any "
                        + "song, album, artist, or playlist, filled with that item\u{2019}s "
                        + "details \u{2014} not only podcast episodes."
                ),
                HelpWhatsNewChange(.added, "Run an action across a whole selection from the batch bar (Liked, "
                        + "Downloads, and podcast episodes). A selection over 25 asks first, "
                        + "so a select-all can\u{2019}t fire hundreds of requests by accident."
                ),
                HelpWhatsNewChange(.added, "For library tracks, an action can send the audio\u{2019}s stream or "
                        + "download URL \u{2014} but only if you turn on \u{201C}Allow "
                        + "credentialed URLs\u{201D} for that action, since those URLs carry "
                        + "your server login. Off by default."
                ),
                HelpWhatsNewChange(.improved, "The voice category field offers a dropdown of common categories, "
                        + "while still letting you type your own."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.7.0",
            date: "2026",
            highlight: "Custom actions are far easier to get right: test one from its editor, "
                + "pick its icon from a list, and see exactly why a request failed.",
            changes: [
                HelpWhatsNewChange(.added, "A Test button in the action editor sends one request with sample "
                        + "values \u{2014} without saving \u{2014} and shows the result, so you "
                        + "can confirm an action works instead of discovering it later on a "
                        + "real episode."
                ),
                HelpWhatsNewChange(.added, "Pick an action\u{2019}s icon from a searchable list of symbols with a "
                        + "live preview, instead of typing an exact symbol name. A name that "
                        + "doesn\u{2019}t exist now says so rather than showing nothing."
                ),
                HelpWhatsNewChange(.improved, "A failed action tells you why \u{2014} the server\u{2019}s own "
                        + "explanation, or the HTTP status \u{2014} instead of just "
                        + "\u{201C}failed\u{201D}, and stays on screen long enough to read."
                ),
                HelpWhatsNewChange(.fixed, "An action whose header had no name, or whose saved value could no "
                        + "longer be read, sent no header at all and failed with an "
                        + "unexplained authorization error. Both are now caught and named "
                        + "\u{2014} in the editor, and before the request is sent."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.9",
            date: "2026",
            highlight: "Housekeeping: podcast bookkeeping stays a sensible size, and the "
                + "MCP examples in Help show what Baton actually reports.",
            changes: [
                HelpWhatsNewChange(.fixed, "Baton remembers your server\u{2019}s podcast episodes so it can resume "
                        + "them. That list had no ceiling and grew for the life of the install; "
                        + "it\u{2019}s now capped, and episodes you\u{2019}re part-way through "
                        + "are never dropped."
                ),
                HelpWhatsNewChange(.fixed, "The agent-setup examples in Help showed a stale app version. They now "
                        + "make clear the value is whichever build you\u{2019}re running."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.8",
            date: "2026",
            highlight: "Baton now tells agents which version it actually is.",
            changes: [
                HelpWhatsNewChange(.fixed, "The MCP server reported Baton as version \u{201C}0.1.0\u{201D} to every "
                        + "connected agent \u{2014} in the connection handshake and in the "
                        + "discovery file agents read \u{2014} no matter which version was "
                        + "actually running. It now reports the real one."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.7",
            date: "2026",
            highlight: "Try the Navidrome demo server from Settings too, not just on the very "
                + "first screen.",
            changes: [
                HelpWhatsNewChange(.added, "Settings \u{2192} Servers \u{2192} Add Server now offers \u{201C}Try "
                        + "the demo server\u{201D}, the same one-click prefill as the first-run "
                        + "connect screen. Previously it was reachable only before you\u{2019}d "
                        + "connected anything, so there was no easy way to add the demo "
                        + "alongside your own library."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.6",
            date: "2026",
            highlight: "A fix for the full-screen player\u{2019}s artwork sitting still when it "
                + "should be gently breathing.",
            changes: [
                HelpWhatsNewChange(.fixed, "Opening the full-screen player while paused, then pressing play, left "
                        + "the artwork frozen instead of slowly breathing. It now starts and "
                        + "stops with playback \u{2014} and still holds completely still when "
                        + "Reduce Motion is on."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.5",
            date: "2026",
            highlight: "A big accessibility and keyboard release: browse with the arrow keys, "
                + "honour Reduce Motion, refresh the library with \u{2318}R, and podcasts that "
                + "remember where you left off on any server.",
            changes: [
                HelpWhatsNewChange(.added, "Keyboard navigation in song lists: \u{2191}/\u{2193} move through "
                        + "Liked, Search, album and playlist tracks; Return plays, "
                        + "\u{2318}Return plays next."
                ),
                HelpWhatsNewChange(.added, "Baton now respects the system Reduce Motion setting: the breathing "
                        + "artwork, equalizer bars, and hover zoom all hold still, while "
                        + "hover and selection stay clearly visible."
                ),
                HelpWhatsNewChange(.added, "Go → Refresh Library (\u{2318}R) refetches albums, artists, "
                        + "playlists, liked songs, stations, and podcast feeds, for a server "
                        + "whose content changed while Baton was open."
                ),
                HelpWhatsNewChange(.added, "A \u{201C}Continue listening\u{201D} shelf on Home puts every "
                        + "part-finished podcast episode first, showing how much is left."
                ),
                HelpWhatsNewChange(.added, "Playback → Like Current Track (\u{2303}\u{2318}L), plus Like in the "
                        + "menu-bar player."
                ),
                HelpWhatsNewChange(.added, "Get Info (\u{2318}I) shows a track\u{2019}s codec, bitrate, bit "
                        + "depth, sample rate, year, play count, and download location."
                ),
                HelpWhatsNewChange(.added, "The scroll wheel now works on the volume slider and the scrubber: "
                        + "scroll to change volume or seek."
                ),
                HelpWhatsNewChange(.added, "Hide sidebar sections you don\u{2019}t use (right-click the rail); "
                        + "show the track title in the menu bar; drag the equalizer curve "
                        + "directly to shape a band."
                ),
                HelpWhatsNewChange(.added, "Never used Navidrome? The connect screen can fill in a public demo "
                        + "server so you can try Baton before setting anything up."
                ),
                HelpWhatsNewChange(.improved, "Internet radio now appears properly in the menu-bar player and the "
                        + "mini player. Both show the station and control it, instead of a "
                        + "stale library track."
                ),
                HelpWhatsNewChange(.improved, "Podcasts on servers with their own podcast support (gonic, Airsonic) "
                        + "now resume where you left off, show listening progress, and can be "
                        + "marked played, matching Baton\u{2019}s own subscriptions."
                ),
                HelpWhatsNewChange(.improved, "VoiceOver can read and adjust the position and volume sliders "
                        + "everywhere they appear, and the main transport buttons announce "
                        + "themselves properly."
                ),
                HelpWhatsNewChange(.improved, "A playback error now offers Retry, not just Skip; the queue popover "
                        + "shows how many tracks and how long remain, resizes, and removes a "
                        + "row with the Delete key."
                ),
                HelpWhatsNewChange(.improved, "Clearing everything from Later now asks first, and podcast feeds "
                        + "refresh from a button in the header rather than only after "
                        + "selecting a show."
                ),
                HelpWhatsNewChange(.fixed, "Cover art no longer re-downloads every time a row or card is "
                        + "redrawn. Browsing large libraries is faster and thumbnails "
                        + "stop flickering."
                ),
                HelpWhatsNewChange(.fixed, "Podcast episodes are no longer scrobbled to Last.fm or ListenBrainz "
                        + "as music when they come from the server\u{2019}s own subscriptions."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.4",
            date: "2026",
            highlight: "Replay a spoken summary: the last one anytime, or any recent one from a new history list.",
            changes: [
                HelpWhatsNewChange(.added, "Playback → Replay Last Summary (\u{2303}\u{2318}R) re-speaks the "
                        + "most recent spoken summary anytime, even after the "
                        + "speaking HUD has closed."
                ),
                HelpWhatsNewChange(.added, "Playback → Recent Summaries opens a Spoken Summaries "
                        + "window listing your last 50, each with Replay (in its "
                        + "original voice) and Copy."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.3",
            date: "2026",
            highlight: "Move your whole Baton setup to another Mac: export your settings and import them safely.",
            changes: [
                HelpWhatsNewChange(.added, "Settings → About → Back up & restore: export your "
                        + "preferences (playback, equalizer, layouts, spoken-summary "
                        + "voices, webhooks, and your server list) to a file, and "
                        + "import them on another Mac."
                ),
                HelpWhatsNewChange(.added, "Optionally include server passwords and scrobbler logins. "
                        + "Doing so encrypts the file with a passphrase you set, so "
                        + "your secrets never travel in the clear."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.2",
            date: "2026",
            highlight: "Tune how quickly playback recovers from a stalled connection.",
            changes: [
                HelpWhatsNewChange(.added, "Settings → Playback → Stall timeout: choose how long "
                        + "playback waits on a stalled stream before it recovers. "
                        + "Lower it to recover faster on a flaky, filtered, or VPN "
                        + "network; raise it to tolerate a legitimately slow connection."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.1",
            date: "2026",
            highlight: "Playback recovers from a stalled connection instead of spinning forever (a fix for flaky, filtered, or VPN networks).",
            changes: [
                HelpWhatsNewChange(.fixed, "Playback no longer hangs on an endless buffering spinner "
                        + "when the connection is slow or blocked (a VPN, or corporate "
                        + "network filtering). Baton now detects the stall, retries the "
                        + "track where it left off, and moves on if it can't recover."
                ),
                HelpWhatsNewChange(.improved, "In-app Help now walks through setting up spoken-summary "
                        + "voices (Kokoro and Chatterbox) step by step, and covers "
                        + "connecting Cursor as an agent."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.6.0",
            date: "2026",
            highlight: "A floating speaking HUD you can move anywhere, richer library metadata across every screen, and sonic-aware mixes.",
            changes: [
                HelpWhatsNewChange(.added, "A floating speaking HUD: spoken-summary controls now "
                        + "live in a resizable, always-on-top mini-player card that "
                        + "follows you across Spaces and works even when the main "
                        + "window is closed \u{2014} with an auto-scrolling transcript, "
                        + "\u{00B1}10s seek, and Play / Pause / Replay."
                ),
                HelpWhatsNewChange(.added, "Richer library metadata: Genre, Year, and format/quality "
                        + "now appear as real, aligned columns in the Liked and "
                        + "Search lists and on album and song cards, and full "
                        + "multi-artist names show everywhere a track appears."
                ),
                HelpWhatsNewChange(.added, "New ways to narrow and order: filter the Albums browser "
                        + "by genre and liked, and sort a mix by play count."
                ),
                HelpWhatsNewChange(.improved, "Sonic-aware mixes \u{2014} music_build_mix and the "
                        + "built-in mixes now order tracks by tempo and space out "
                        + "the same artist, for a smoother listen."
                ),
                HelpWhatsNewChange(.fixed, "Rating or liking a track from an agent now updates the "
                        + "stars and heart in the UI right away, instead of waiting "
                        + "for a reload."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.5.0",
            date: "2026",
            highlight: "Take control of a spoken summary: pause, resume, or stop it, with a live progress bar.",
            changes: [
                HelpWhatsNewChange(.added, "A speaking HUD appears while a summary plays, with "
                        + "Pause / Resume and Stop, so a long read no longer has "
                        + "to run to the end."
                ),
                HelpWhatsNewChange(.added, "Pause / Resume / Stop Speaking are in the Playback menu "
                        + "too (Stop is \u{2303}\u{2318}.), and the HUD shows a "
                        + "progress bar for server-synthesized audio."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.4.0",
            date: "2026",
            highlight: "Drive Baton from the keyboard and the menu bar: a Go menu, ⌘F search, Space to play, and a tidier status menu.",
            changes: [
                HelpWhatsNewChange(.added, "A Go menu to jump to any section (⌘1–8), plus Now "
                        + "Playing (⌘0) and Toggle Sidebar (⌃⌘S). ⌘F jumps to "
                        + "Search, and Space plays/pauses."
                ),
                HelpWhatsNewChange(.added, "The Audio menu gained quick Gapless / Crossfade toggles "
                        + "and a Loudness picker next to the Equalizer."
                ),
                HelpWhatsNewChange(.improved, "The menu-bar controller no longer stretches to the width "
                        + "of a long track title, hides a blank \u{201C}Unknown\u{201D} "
                        + "artist, and adds Mute plus Settings, Check for Updates, "
                        + "and About."
                ),
                HelpWhatsNewChange(.added, "A configurable duck level (Settings → Playback) controls "
                        + "how far the music dims for a spoken summary or while an "
                        + "agent dictates."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.3.0",
            date: "2026",
            highlight: "Decide how spoken summaries reach you: announce right away, or wait quietly as a notification or banner.",
            changes: [
                HelpWhatsNewChange(.added, "Settings → Speech → Delivery: choose whether an "
                        + "agent's spoken summary is announced immediately or "
                        + "waits, and pick where it shows up: a macOS "
                        + "notification, an in-app banner, or both."
                ),
                HelpWhatsNewChange(.added, "A safety gate (off by default) controls whether an "
                        + "agent may speak a summary immediately without your "
                        + "confirmation, so a leaked token can't play audio at you."
                ),
                HelpWhatsNewChange(.improved, "speak_summary now reports every surface a summary "
                        + "reached (spoken, notified, banner), so an agent knows "
                        + "exactly what happened."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.2.0",
            date: "2026",
            highlight: "Filter Search and Liked by what you love, and three playback fixes from real-world use.",
            changes: [
                HelpWhatsNewChange(.added, "Filter Search and Liked results by liked state and "
                        + "star rating: a funnel next to Sort narrows songs and "
                        + "albums to just what you're looking for."
                ),
                HelpWhatsNewChange(.fixed, "Autoplay now keeps a continuous radio going at the end "
                        + "of the queue even on servers without similarity data, "
                        + "falling back to fresh tracks from your library."
                ),
                HelpWhatsNewChange(.fixed, "Turning the equalizer on or off now takes effect "
                        + "immediately on the playing track."
                ),
                HelpWhatsNewChange(.improved, "Settings, Agents adds a ready-to-paste MCP client "
                        + "configuration so any agent that speaks MCP over HTTP "
                        + "can connect with one copy."
                ),
            ]
        ),
        HelpWhatsNewRelease(
            version: "0.1.0",
            date: "2026",
            highlight: "The first standalone Baton: your self-hosted library, played with real depth, and controllable by an AI agent.",
            changes: [
                HelpWhatsNewChange(.added, "Plays any Navidrome or Subsonic-compatible server, "
                        + "with a full library browser: Home, Search, Mixes, "
                        + "Albums, Artists, Playlists, Liked, and History."
                ),
                HelpWhatsNewChange(.added, "Deep playback: true gapless, crossfade, ReplayGain "
                        + "loudness matching, and a 10-band parametric equalizer."
                ),
                HelpWhatsNewChange(.added, "Podcasts (server-hosted and by RSS feed), internet "
                        + "radio with live track info, and a Downloads manager "
                        + "with a global Offline mode."
                ),
                HelpWhatsNewChange(.added, "Multiple servers with quick switching, a floating "
                        + "mini-player, a menu-bar controller, media-key and "
                        + "AirPlay support, and scrobbling to ListenBrainz and "
                        + "Last.fm."
                ),
                HelpWhatsNewChange(.added, "An MCP control server so an AI agent can search, "
                        + "queue, and steer playback, build a mix to a length "
                        + "you ask for, and speak short summaries aloud."
                ),
                HelpWhatsNewChange(.added, "This in-app Help center: browse the full guide and "
                        + "FAQ, search by keyword, and take a guided tour. Open "
                        + "it any time with \u{2318}?."
                ),
                HelpWhatsNewChange(.added, "Auto-update via Sparkle: a Check for Updates item in "
                        + "the app menu and an Updates section in Settings, About."
                ),
                HelpWhatsNewChange(.added, "Opt-in crash reporting (Crashbox): off by default and "
                        + "scrubbed of personal data, in Settings, About, "
                        + "Diagnostics. It never sends your music, library, or "
                        + "server address."
                ),
            ]
        ),
    ]
}

// MARK: - Open-Settings button

/// An inline button that opens the Settings window straight to the pane
/// the surrounding help text is describing.
struct HelpSettingsButton: View {
    let category: BatonSettingsCategory

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            openBatonSettings(category, using: openWindow)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: category.symbol)
                Text("Open Settings: \(category.label)")
                    .fontWeight(.medium)
            }
            .padding(.horizontal, HelpTokens.Space.snug)
            .padding(.vertical, 7)
        }
        .buttonStyle(.plain)
        .foregroundStyle(HelpTokens.accent)
        .background(HelpTokens.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: HelpTokens.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: HelpTokens.Radius.control)
                .strokeBorder(HelpTokens.accent.opacity(0.3))
        )
    }
}

// MARK: - Guided-tour player

/// The detail-pane player for a guided tour: a progress bar, the current
/// step's content, and Back / Next controls.
struct TourDetailView: View {
    let tour: HelpTour
    let markdownTheme: Theme
    let onFinish: () -> Void

    @State private var stepIndex = 0

    private var step: HelpTourStep {
        tour.steps[min(stepIndex, tour.steps.count - 1)]
    }

    private var isLastStep: Bool {
        stepIndex >= tour.steps.count - 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        progressBar
                        stepCard
                    }
                    .id("tour-step-top")
                    .frame(maxWidth: 680, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, HelpTokens.Space.pane)
                    .padding(.vertical, HelpTokens.Space.wide)
                }
                .onChange(of: stepIndex) {
                    proxy.scrollTo("tour-step-top", anchor: .top)
                }
            }
            Divider()
            footer
        }
        .onChange(of: tour.id) { stepIndex = 0 }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: HelpTokens.Space.row6) {
            HStack(alignment: .center, spacing: HelpTokens.Space.tight) {
                Label(tour.title, systemImage: tour.symbol)
                    .font(HelpTokens.Fonts.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: HelpTokens.Space.tight)
                Text("GUIDED TOUR")
                    .font(HelpTokens.Fonts.tiny.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .frame(height: HelpTokens.rowHeight)
            Text(tour.subtitle)
                .font(HelpTokens.Fonts.small)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: HelpTokens.rowHeight)
        }
        .padding(.horizontal, HelpTokens.Space.regular)
        .padding(.vertical, HelpTokens.Space.medium)
    }

    private var progressBar: some View {
        HStack(spacing: 5) {
            ForEach(tour.steps.indices, id: \.self) { index in
                Capsule()
                    .fill(index <= stepIndex ? tour.tint : Color.primary.opacity(0.12))
                    .frame(height: 4)
            }
        }
    }

    private var stepCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: step.symbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(tour.tint)
                    .frame(width: 52, height: 52)
                    .background(tour.tint.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text("Step \(stepIndex + 1) of \(tour.steps.count)")
                        .font(HelpTokens.Fonts.tiny.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Text(step.title)
                        .font(.system(size: 19, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Markdown(step.body)
                .markdownTheme(markdownTheme)
                .textSelection(.enabled)
            if let category = step.settings {
                HelpSettingsButton(category: category)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .id(stepIndex)
        .transition(.opacity)
    }

    private var footer: some View {
        HStack {
            Button {
                withAnimation(HelpTokens.paneCurve) { stepIndex -= 1 }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text("Back")
                }
            }
            .disabled(stepIndex == 0)

            Spacer()

            if isLastStep {
                Button(action: onFinish) {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                        Text("Finish")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(tour.tint)
            } else {
                Button {
                    withAnimation(HelpTokens.paneCurve) { stepIndex += 1 }
                } label: {
                    HStack(spacing: 4) {
                        Text("Next")
                        Image(systemName: "chevron.right")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(tour.tint)
            }
        }
        .padding(.horizontal, HelpTokens.Space.pane)
        .padding(.vertical, HelpTokens.Space.element)
    }
}

// MARK: - What's New panel

/// The detail-pane panel that lists release notes, newest first.
struct WhatsNewDetailView: View {
    let releases: [HelpWhatsNewRelease]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(releases.enumerated()), id: \.element.id) { index, release in
                        releaseCard(release, isLatest: index == 0)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, HelpTokens.Space.pane)
                .padding(.vertical, HelpTokens.Space.wide)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: HelpTokens.Space.row6) {
            HStack(alignment: .center, spacing: HelpTokens.Space.tight) {
                Label("What's New", systemImage: "sparkles")
                    .font(HelpTokens.Fonts.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: HelpTokens.Space.tight)
                Text("RELEASE NOTES")
                    .font(HelpTokens.Fonts.tiny.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .frame(height: HelpTokens.rowHeight)
            Text("Every version of Baton, newest first.")
                .font(HelpTokens.Fonts.small)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: HelpTokens.rowHeight)
        }
        .padding(.horizontal, HelpTokens.Space.regular)
        .padding(.vertical, HelpTokens.Space.medium)
    }

    private func releaseCard(
        _ release: HelpWhatsNewRelease,
        isLatest: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Version \(release.version)")
                    .font(.system(size: 17, weight: .bold))
                if isLatest {
                    Text("LATEST")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .padding(.horizontal, HelpTokens.Space.row6)
                        .padding(.vertical, 2)
                        .background(Color.green, in: Capsule())
                }
                Spacer()
                Text(release.date)
                    .font(HelpTokens.Fonts.small)
                    .foregroundStyle(.secondary)
            }
            Text(release.highlight)
                .font(HelpTokens.Fonts.small)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let image = release.image {
                Image(image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    .accessibilityLabel("Screenshot of what's new in \(release.version)")
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                ForEach(release.changes) { change in
                    changeRow(change)
                }
            }
        }
        .padding(HelpTokens.Space.regular)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: HelpTokens.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: HelpTokens.Radius.card)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private func changeRow(_ change: HelpWhatsNewChange) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(change.kind.label.uppercased())
                .font(.system(size: 9, weight: .bold))
                .tracking(0.4)
                .foregroundStyle(change.kind.tint)
                .padding(.horizontal, HelpTokens.Space.row6)
                .padding(.vertical, 2)
                .background(change.kind.tint.opacity(0.14), in: Capsule())
                .frame(width: 72, alignment: .leading)
                .padding(.top, 1)
            Text(change.text)
                .font(HelpTokens.Fonts.small)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
