import BatonSubsonicKit
import Foundation

/// Which Library rows show, and in what order.
///
/// The Library was a fixed eight-row list, which is the average of everyone's needs and
/// nobody's actual ones — someone who never uses Radio still scrolled past it daily, and
/// someone living in Playlists couldn't put it first. Apple Music and Amperfy both make
/// this list editable; now Baton's is too.
///
/// The layout is stored as two lists of raw ids rather than anything cleverer, and the
/// merge rule is the part that matters: **a section this build knows about but the saved
/// layout doesn't gets appended, visible**. Otherwise every new feature ships hidden from
/// everyone who ever touched Edit — which is how "nobody found the Folders screen"
/// happens two releases from now.
enum LibrarySection: String, CaseIterable, Identifiable {
    case liked, playlists, artists, genres, later, history, downloads, onDevice, clippings, books, podcasts, radio, folders

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liked: "Liked"
        case .playlists: "Playlists"
        case .artists: "Artists"
        case .genres: "Genres"
        case .later: "Later"
        case .history: "History"
        case .downloads: "Downloads"
        case .onDevice: "On This iPhone"
        case .clippings: "Clippings"
        case .books: "Books"
        case .podcasts: "Podcasts"
        case .radio: "Radio"
        case .folders: "Folders"
        }
    }

    var symbol: String {
        switch self {
        case .liked: "heart"
        case .playlists: "music.note.list"
        case .artists: "music.mic"
        case .genres: "guitars"
        case .later: "bookmark"
        case .history: "clock.arrow.circlepath"
        case .downloads: "arrow.down.circle"
        case .onDevice: "iphone"
        case .clippings: "waveform.circle"
        case .books: "books.vertical"
        case .podcasts: "mic"
        case .radio: "dot.radiowaves.left.and.right"
        case .folders: "folder"
        }
    }
}

@MainActor
@Observable
final class LibraryLayout {
    static let orderKey = "baton.library.order"
    static let hiddenKey = "baton.library.hidden"

    private(set) var order: [LibrarySection]
    private(set) var hidden: Set<LibrarySection>

    private let defaults: UserDefaults

    init(defaults: UserDefaults = BatonStorage.defaults) {
        self.defaults = defaults
        order = Self.resolve(saved: defaults.stringArray(forKey: Self.orderKey) ?? [])
        hidden = Set((defaults.stringArray(forKey: Self.hiddenKey) ?? [])
            .compactMap(LibrarySection.init(rawValue:)))
    }

    /// What the Library actually lists.
    var visible: [LibrarySection] { order.filter { !hidden.contains($0) } }

    /// Saved order first (dropping ids this build no longer knows), then anything new
    /// appended visible — see the type comment for why appended-visible is load-bearing.
    /// The one exception is a section split off another: it goes straight after the section it
    /// came from, so Books lands next to Clippings rather than at the bottom.
    static func resolve(saved: [String]) -> [LibrarySection] {
        var out: [LibrarySection] = []
        for section in saved.compactMap(LibrarySection.init(rawValue:)) where !out.contains(section) {
            out.append(section)
        }
        for section in LibrarySection.allCases where !out.contains(section) {
            if let from = splitFrom[section], let at = out.firstIndex(of: from) {
                out.insert(section, at: at + 1)
            } else {
                out.append(section)
            }
        }
        return out
    }

    /// Sections that were split off another, and the one each came from.
    /// Tracks kept on this iPhone (Add Music) sit beside Downloads, the other
    /// "on this phone" list, rather than at the bottom of an edited Library.
    static let splitFrom: [LibrarySection: LibrarySection] = [.books: .clippings, .onDevice: .downloads]

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func setVisible(_ section: LibrarySection, _ visible: Bool) {
        if visible { hidden.remove(section) } else { hidden.insert(section) }
        // Hiding everything leaves a blank tab with no way to understand why. Keep at
        // least one row, and make it the one that was just about to vanish.
        if hidden.count == LibrarySection.allCases.count { hidden.remove(section) }
        persist()
    }

    func isVisible(_ section: LibrarySection) -> Bool { !hidden.contains(section) }

    private func persist() {
        defaults.set(order.map(\.rawValue), forKey: Self.orderKey)
        defaults.set(hidden.map(\.rawValue).sorted(), forKey: Self.hiddenKey)
    }
}
