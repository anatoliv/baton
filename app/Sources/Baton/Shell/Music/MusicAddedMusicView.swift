import AppKit
import BatonPlaybackKit
import BatonSubsonicModels
import SwiftUI

/// **Added Music**: tracks added with "Keep on this Mac" (`specs/add-music.md`).
///
/// They play through the ordinary player from their files, exactly as clippings do, and none of
/// the server's actions reach them; the note under the title says so where the tracks are.
struct MusicAddedMusicView: View {
    @Environment(MusicModel.self) private var model
    @Environment(BatonCommandRouter.self) private var router
    @State private var pendingDelete: AddedMusicStore.Item?

    private var store: AddedMusicStore { model.addedMusic }
    private var source: StreamingPlaybackController.QueueSource { .init(label: "Added Music", kind: .song) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Added Music").font(.largeTitle.weight(.bold))
                    Text(AddedMusicStore.deviceOnlyNote.replacingOccurrences(of: "this device", with: "this Mac"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    router.pendingAddMusic = AddMusicRequest()
                } label: {
                    Label("Add Music…", systemImage: "plus")
                }
                .help("Add a track from a file or a link (⇧⌘A)")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            if store.items.isEmpty {
                empty
            } else {
                List {
                    ForEach(store.items) { item in
                        row(item)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .onAppear { store.loadIfNeeded() }
        .confirmationDialog("Delete “\(pendingDelete?.track.title ?? "")” from this Mac?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let item = pendingDelete { store.remove(id: item.id) }
                pendingDelete = nil
            }
        } message: {
            Text("This is the only copy Baton has. The file you added it from is not touched.")
        }
    }

    private func row(_ item: AddedMusicStore.Item) -> some View {
        let current = model.music.nowPlaying?.id == item.asSong.id
        return HStack(spacing: 12) {
            Image(systemName: current ? "speaker.wave.2.fill" : "music.note")
                .foregroundStyle(current ? Color.accentColor : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.track.title).foregroundStyle(item.isPresent ? .primary : .secondary)
                Text([item.track.artist, item.track.album].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(item.track.format.uppercased()).font(.caption).foregroundStyle(.tertiary)
            Text(LibraryImportFlow.durationText(item.track.durationSeconds))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { play(from: item) }
        .contextMenu {
            Button("Play") { play(from: item) }.disabled(!item.isPresent)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                .disabled(!item.isPresent)
            Divider()
            Button("Delete from This Mac…", role: .destructive) { pendingDelete = item }
        }
    }

    private func play(from item: AddedMusicStore.Item) {
        let playable = store.items.filter(\.isPresent)
        guard let start = playable.firstIndex(where: { $0.id == item.id }) else { return }
        model.music.play(playable.map(\.asSong), startAt: start, source: source)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "laptopcomputer").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("Nothing added to this Mac yet").font(.headline)
            Text("Choose File → Add Music…, or drop an audio file on this window. Tracks go to your library when "
                 + "your Baton server is set up to add music, or stay here when you keep them on this Mac.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
            Button("Add Music…") { router.pendingAddMusic = AddMusicRequest() }.padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
