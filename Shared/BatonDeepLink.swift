import Foundation
import BatonShareKit

/// What a `baton://` URL asks for, decided before anything is done about it.
///
/// Split out from `BatonMobileApp.route` so the decision can be tested without a running
/// app, a configured server or a network. The bug that motivated it is exactly the kind a
/// pure function pins down: the Now Playing widget pointed at `baton://play/<id>`, which is
/// a perfectly good link that means "play this song" — build a one-item queue and start it
/// from 0:00. Tapping a display of what is *already playing* therefore destroyed the queue
/// and lost the position, and nothing about the widget's own code looked wrong.
///
/// `.presentPlayer` exists so that intent has a spelling of its own.
///
/// Shared, because the Mac now claims `baton://` too. One vocabulary or two: a link that
/// opens the player on a phone and does something else on a desktop is worse than a link
/// that only works in one place, because you cannot tell which you have.
public enum BatonDeepLink: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Show the full player. Deliberately carries no id and starts nothing: the caller is
    /// looking at what is playing and wants a closer look at it.
    /// A received song or mixtape. `origin` is the server that made the link, which is where
    /// it is fetched from; nil for a `baton://` link, which names none.
    case share(id: String, key: Data?, origin: URL? = nil)
    case mixtape(id: String, key: Data?, origin: URL? = nil)
    case presentPlayer
    case playSong(id: String)
    case playAlbum(id: String)

    /// Returns nil for anything this app does not claim — a foreign scheme, a host with no
    /// meaning here, or an action whose id is missing.
    ///
    /// `shareServer` is the user's own share server: its links open in the app too, like those
    /// on `ShareLink.hosts` (O4, specs/self-hosted-services-gating.md). A share link from any
    /// other server is not claimed, so it goes to the browser and that server's own player.
    public init?(url: URL, shareServer: URL? = nil) {
        if let invitation = ShareInvitation(url: url, shareServer: shareServer) {
            // A whole-book link has no native receiver: it belongs to the browser player
            // (`isBrowserOnlyShare`), never to the song or mixtape screens.
            guard invitation.kind != .book else { return nil }
            self = invitation.kind == .mixtape
                ? .mixtape(id: invitation.id, key: invitation.key, origin: invitation.origin)
                : .share(id: invitation.id, key: invitation.key, origin: invitation.origin)
            return
        }
        guard url.scheme == "baton" else { return nil }
        let id = url.lastPathComponent
        switch url.host() {
        case "player":
            self = .presentPlayer
        case "play" where !id.isEmpty && id != "/":
            self = .playSong(id: id)
        case "album" where !id.isEmpty && id != "/":
            self = .playAlbum(id: id)
        default:
            return nil
        }
    }

    public var description: String {
        switch self {
        case let .share(id, _, _): "BatonDeepLink.share(\(id), key withheld)"
        case let .mixtape(id, _, _): "BatonDeepLink.mixtape(\(id), key withheld)"
        case .presentPlayer: "BatonDeepLink.presentPlayer"
        case let .playSong(id): "BatonDeepLink.playSong(\(id))"
        case let .playAlbum(id): "BatonDeepLink.playAlbum(\(id))"
        }
    }
    public var debugDescription: String { description }

    /// A share link the apps hand to the browser rather than open themselves: a whole book
    /// (`/b/`, specs/book-sharing.md Phase 2), which only the web player plays.
    public static func isBrowserOnlyShare(_ url: URL, shareServer: URL? = nil) -> Bool {
        ShareInvitation(url: url, shareServer: shareServer)?.kind == .book
    }

    /// The invitation a received share link stands for, with the server it came from.
    public var invitation: ShareInvitation? {
        switch self {
        case let .share(id, key, origin): ShareInvitation(id: id, key: key, kind: .song, origin: origin)
        case let .mixtape(id, key, origin): ShareInvitation(id: id, key: key, kind: .mixtape, origin: origin)
        case .presentPlayer, .playSong, .playAlbum: nil
        }
    }

    /// Whether acting on this link changes what is playing.
    ///
    /// The widget must only ever fire a link for which this is false. Stated as a property
    /// rather than left implicit so the test can assert it about `presentPlayer` directly,
    /// and so a future link has to answer the question.
    public var disturbsPlayback: Bool {
        switch self {
        case .presentPlayer, .share, .mixtape: false
        case .playSong, .playAlbum: true
        }
    }
}
