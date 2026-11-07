import BatonDocuments
import CryptoKit
import Foundation
import OSLog
import UIKit
import UserNotifications

/// The phone's half of the book-ready push (specs/book-ready-push.md).
///
/// The Baton server pushes "Chapter 1 is ready" to the install that sent a book. This sends the
/// APNs token to that server, under the gateway's bearer, once and again only when the token, the
/// server or the build's environment changed; removes it on "Disconnect and delete my data"; and
/// remembers the book pushes this run received so the once-per-book announcer does not say it
/// twice. Everything here may be refused or fail: the activation collection and the background
/// refresh still bring chapter 1 down and announce it, as before.
@MainActor
final class BookPushRegistration {
    static let shared = BookPushRegistration(defaults: BatonStorage.defaults, client: { nil })

    static let deviceIDKey = "baton.books.push.deviceID"
    /// A fingerprint of the last upload the server accepted, never the token.
    static let uploadedKey = "baton.books.push.uploaded"
    /// The server and build environment that accepted the upload, never the APNs token.
    static let acceptedContextKey = "baton.books.push.acceptedContext"
    /// Until when a server that answered "no push here" is left alone.
    static let retryAfterKey = "baton.books.push.retryAfter"
    static let refusedKey = "baton.books.push.refused"
    /// Set when the first book is sent from this phone: the moment a "Chapter 1 is ready"
    /// notification becomes worth asking for, once a server can actually send one.
    static let wantsPermissionKey = "baton.books.push.wantsPermission"
    static let keys = [deviceIDKey, uploadedKey, acceptedContextKey, retryAfterKey, refusedKey, wantsPermissionKey]

    /// Development builds get sandbox tokens; TestFlight and the App Store get production ones.
    static var environment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    private let defaults: UserDefaults
    /// The Baton server's book client, when one is configured. Set by the app at launch.
    var client: @MainActor () -> GatewayBookClient?
    private let now: @MainActor () -> Date
    /// Asks iOS for notification permission (`MobileDocuments.requestNotificationPermission`).
    private let requestPermission: @MainActor () async -> Void
    private var receivedReferences: Set<String> = []
    private let log = Logger(subsystem: "io.tonebox.baton", category: "documents")

    init(defaults: UserDefaults, client: @escaping @MainActor () -> GatewayBookClient?,
         now: @escaping @MainActor () -> Date = { Date() },
         requestPermission: @escaping @MainActor () async -> Void = { await MobileDocuments.requestNotificationPermission() }) {
        self.defaults = defaults
        self.client = client
        self.now = now
        self.requestPermission = requestPermission
    }

    /// Whether the Baton server accepted this install's token: the only case in which a
    /// "Chapter 1 is ready" push can come, so the only case in which Baton asks to notify (O2,
    /// specs/self-hosted-services-gating.md). A server without the developer's push key answers
    /// 503, and the phone learns of a finished chapter when it next refreshes instead.
    var isAccepted: Bool {
        guard let client = client(), defaults.string(forKey: Self.uploadedKey) != nil else { return false }
        return defaults.string(forKey: Self.acceptedContextKey)
            == Self.fingerprint(token: Data(), server: client.baseURL, environment: Self.environment)
    }

    /// A book was sent from this phone. Ask to notify now if the server already accepted a
    /// registration, or later, the moment it does; never before.
    func bookSent() async {
        defaults.set(true, forKey: Self.wantsPermissionKey)
        if isAccepted { await requestPermission() }
    }

    /// This install's id to its Baton server, made once.
    var deviceID: String {
        if let id = defaults.string(forKey: Self.deviceIDKey), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Self.deviceIDKey)
        return id
    }

    /// Ask iOS for a token when there is a server to give it to. A token needs no notification
    /// permission, and nothing is shown for it: the permission is asked for only once the server
    /// has accepted the token (`bookSent`, `didRegister`). The answer arrives at
    /// `didRegister(token:)` through the app delegate.
    func activate() async {
        guard client() != nil else { return }
        // Only for a phone that has sent a book, or whose token the server already has. A phone
        // that allowed notifications under an earlier build, which asked on the first book,
        // keeps its push without being asked again.
        if !(defaults.bool(forKey: Self.wantsPermissionKey) || isAccepted) {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
        }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func didRegister(token: Data) async {
        guard let client = client() else { return }
        let fingerprint = Self.fingerprint(token: token, server: client.baseURL, environment: Self.environment)
        let context = Self.fingerprint(token: Data(), server: client.baseURL, environment: Self.environment)
        if defaults.string(forKey: Self.uploadedKey) == fingerprint {
            // An older build stored only the full fingerprint. This callback proves its token,
            // server and environment still match before carrying that acceptance forward.
            let wasAccepted = isAccepted
            defaults.set(context, forKey: Self.acceptedContextKey)
            if !wasAccepted && isAccepted && defaults.bool(forKey: Self.wantsPermissionKey) { await requestPermission() }
            return
        }
        if let until = defaults.object(forKey: Self.retryAfterKey) as? Date, until > now(),
           defaults.string(forKey: Self.refusedKey) == fingerprint { return }
        do {
            try await client.registerPushDevice(deviceID: deviceID, token: token, environment: Self.environment)
            defaults.set(fingerprint, forKey: Self.uploadedKey)
            defaults.set(context, forKey: Self.acceptedContextKey)
            defaults.removeObject(forKey: Self.retryAfterKey)
            defaults.removeObject(forKey: Self.refusedKey)
            log.notice("book push: registered with the Baton server")
            if isAccepted && defaults.bool(forKey: Self.wantsPermissionKey) { await requestPermission() }
        } catch let GatewayBookError.http(status, _) where status == 404 || status == 503 {
            // No push on that server (an older one, no key, or a development build against a
            // production key): quiet, and asked again a day later.
            defaults.set(now().addingTimeInterval(86_400), forKey: Self.retryAfterKey)
            defaults.set(fingerprint, forKey: Self.refusedKey)
            log.info("book push: not available on this Baton server (\(status, privacy: .public))")
        } catch {
            log.info("book push: registration not sent, tried again when Baton opens")
        }
    }

    /// "Disconnect and delete my data": forget this install's id now, so a later session is a new
    /// device to the server, and tell the server with the client made before its token was
    /// deleted. Best effort: a server that is away keeps the registration until a push to it
    /// fails. The returned task is the request, for a caller that wants to wait for it.
    @discardableResult
    func forget(client: GatewayBookClient?) -> Task<Void, Never> {
        let device = defaults.string(forKey: Self.deviceIDKey)
        for key in Self.keys { defaults.removeObject(forKey: key) }
        receivedReferences.removeAll()
        return Task {
            guard let client, let device else { return }
            try? await client.removePushDevice(deviceID: device)
        }
    }

    // MARK: Receiving

    func received(reference: String) { receivedReferences.insert(reference) }

    /// Whether this run received the push for `jobID`'s chapter 1.
    func wasPushed(jobID: String) -> Bool {
        receivedReferences.contains(Self.reference(deviceID: deviceID, jobID: jobID))
    }

    /// Whether a push for `jobID` is still in Notification Centre: shown while Baton was not woken.
    func isShown(jobID: String) async -> Bool {
        let reference = Self.reference(deviceID: deviceID, jobID: jobID)
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        return delivered.contains { Self.reference(in: $0.request.content.userInfo) == reference }
    }

    /// The Baton server's `BookPush.reference`: ties a push to a book for this install only.
    nonisolated static func reference(deviceID: String, jobID: String) -> String {
        SHA256.hash(data: Data(("baton-book-push v1|" + deviceID + "|" + jobID).utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    /// The reference of a book push, nil for anything else (a reaction, a malformed one).
    nonisolated static func reference(in userInfo: [AnyHashable: Any]) -> String? {
        guard let baton = userInfo["baton"] as? [String: Any], baton["route"] as? String == "books",
              baton["v"] as? Int == 1, let reference = baton["ref"] as? String,
              reference.count == 32, reference.allSatisfy(\.isHexDigit) else { return nil }
        return reference
    }

    nonisolated static func fingerprint(token: Data, server: URL, environment: String) -> String {
        let text = token.map { String(format: "%02x", $0) }.joined() + "|" + server.absoluteString + "|" + environment
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24).description
    }
}

/// What tapping "Chapter 1 is ready" does. The tap used to only note the push,
/// so Baton came forward on whatever it was showing: after Make Audiobook that could be the
/// import screen of the very book the push was about, which read as though nothing had been made.
///
/// Now the tap takes the person to their books, and to the book when this phone knows it, and
/// closes an import screen whose book is already with the Baton server. An import screen whose
/// Make Audiobook was never pressed is left as it is: its choices are the person's, unsaved, and
/// it stays in front with the books behind it for when they close it.
struct BookPushTap: Equatable {
    /// The import screen, as a tapped book push sees it.
    enum ImportScreen: Equatable {
        case none
        /// Up, with Make Audiobook not pressed.
        case unsent
        /// Make Audiobook was pressed for the book with this job id; `answered` once the Baton
        /// server said it has it.
        case sent(jobID: String, answered: Bool)
    }

    /// Close the import screen: its book is on the Baton server, so nothing is lost.
    var closesImport: Bool
    /// The book to open in Books, by document id; nil opens the list of books.
    var documentID: String?

    /// - Parameters:
    ///   - books: the books this phone has sent or adopted, by job id.
    ///   - shelf: the document ids Books can open now.
    static func decide(reference: String, deviceID: String, books: [(jobID: String, documentID: String)],
                       shelf: Set<String>, importScreen: ImportScreen) -> BookPushTap {
        func pushed(_ jobID: String) -> Bool { BookPushRegistration.reference(deviceID: deviceID, jobID: jobID) == reference }
        let closes: Bool
        switch importScreen {
        case .none, .unsent: closes = false
        // Sent and answered: the book is on its way whichever one this push is about. Sent and
        // not answered: the server is making the pushed book's chapter 1, so it has the book even
        // when its answer never reached the phone (an upload cut off by the lock screen).
        case let .sent(jobID, answered): closes = answered || pushed(jobID)
        }
        // Only a book Books can open: one not on the shelf yet would say "This book is gone".
        let documentID = books.first { pushed($0.jobID) }?.documentID
        return BookPushTap(closesImport: closes, documentID: documentID.flatMap { shelf.contains($0) ? $0 : nil })
    }
}
