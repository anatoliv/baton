import BatonPlaybackKit
import SwiftUI

/// Library → On This iPhone: tracks added with "Keep on this iPhone" (`specs/add-music.md`).
/// They play through the ordinary player from their files; the note at the top says what they
/// cannot do, since none of the server's actions reach them.
struct AddedMusicView: View {
    let model: MobileModel

    private var store: AddedMusicStore { model.addedMusic }
    private var source: StreamingPlaybackController.QueueSource {
        .init(label: "On This iPhone", kind: .song)
    }

    var body: some View {
        List {
            Section {
                ForEach(store.items) { item in
                    row(item)
                }
                .onDelete { offsets in
                    for index in offsets { store.remove(id: store.items[index].id) }
                }
            } footer: {
                Text(AddedMusicStore.deviceOnlyNote)
            }
        }
        .overlay {
            if store.items.isEmpty {
                ContentUnavailableView {
                    Label("Nothing on this iPhone yet", systemImage: "iphone")
                } description: {
                    Text("Add a track from Files or a link and choose Keep on this iPhone.")
                } actions: {
                    Button("Add Music") { model.addMusicRequest = AddMusicRequest() }
                }
            }
        }
        .navigationTitle("On This iPhone")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.addMusicRequest = AddMusicRequest()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Music")
            }
        }
        .onAppear { store.loadIfNeeded() }
    }

    private func row(_ item: AddedMusicStore.Item) -> some View {
        let current = model.music.nowPlaying?.id == item.asSong.id
        return Button {
            play(from: item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: current ? "speaker.wave.2.fill" : "music.note")
                    .foregroundStyle(current ? Color.accentColor : .secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.track.title).foregroundStyle(item.isPresent ? .primary : .secondary)
                    Text([item.track.artist, item.track.album].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(LibraryImportFlow.durationText(item.track.durationSeconds))
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.isPresent)
        .accessibilityIdentifier("added-track-\(item.track.title)")
    }

    /// From this track onwards, like every other list here.
    private func play(from item: AddedMusicStore.Item) {
        let playable = store.items.filter(\.isPresent)
        guard let start = playable.firstIndex(where: { $0.id == item.id }) else { return }
        model.music.play(playable.map(\.asSong), startAt: start, source: source)
    }
}
