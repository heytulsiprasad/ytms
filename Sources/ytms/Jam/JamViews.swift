import SwiftUI

/// Start a Jam, or Copy Jam Link and Leave Jam: in Up Next's ⋯ and the Controls menu.
struct JamMenuItems: View {
    let jam: JamSession
    /// Given, not from the environment: the Controls menu is a scene's, where there's none.
    let player: Player

    var body: some View {
        if jam.isOn {
            Button("Copy Jam Link", systemImage: "link", action: jam.copyLink)
                .disabled(jam.link == nil)
            Button("Leave Jam", systemImage: "rectangle.portrait.and.arrow.right", action: jam.leave)
        } else {
            Button("Start a Jam", systemImage: "person.2.wave.2", action: jam.start)
                .disabled(jam.relay == nil || player.current == nil)
                .help("Listen together: copies a link friends open in ytms")
        }
    }
}

/// Under Up Next's title while in a Jam: who's in it, or what's wrong.
struct JamStatusLine: View {
    let jam: JamSession

    var body: some View {
        HStack(spacing: 6) {
            Group {
                switch jam.status {
                case .live: Text("Jam · \(jam.peers) listening")
                case .connecting: Text(jam.peers > 0 ? "Jam · Reconnecting…" : "Jam · Connecting…")
                case .failed(let why): Text(why)
                case .off: EmptyView()
                }
            }
            .lineLimit(1)
            if jam.status == .live {
                Button("Copy Jam Link", systemImage: "link", action: jam.copyLink)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Copy Jam Link")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
