import SwiftUI
import EmailCore

/// Outbox (G O, ⌘K, the folder panel): emails that haven't been confirmed as sent.
struct OutboxList: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.layout) private var layout

    var body: some View {
        let list = store.state.outbox
        VStack(spacing: 0) {
            if list.isEmpty {
                VStack(spacing: 6) {
                    Text("Nothing waiting to send").font(.scaled(size: 15, weight: .semibold))
                    Text("An email that can't go out right away waits here.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { i, item in
                                OutboxRow(item: item, current: item.id == store.currentOutboxItem?.id).id(item.id)
                                    .onTapGesture { store.outboxIndex = i }
                            }
                        }
                        .padding(.horizontal, layout.margin)
                    }
                    .onChange(of: store.outboxIndex) { _, _ in if let i = store.currentOutboxItem { proxy.scrollTo(i.id) } }
                }
                HStack(spacing: 12) {
                    HStack(spacing: 4) { KeyHint("S"); Text("send now") }
                    HStack(spacing: 4) { KeyHint("↵"); Text("edit") }
                    HStack(spacing: 4) { KeyHint("#"); Text("delete") }
                    Spacer()
                }
                .font(.scaled(.caption)).foregroundStyle(.secondary)
                .padding(.horizontal, layout.margin + 14).padding(.vertical, 12)
            }
        }
    }
}

struct OutboxRow: View {
    @EnvironmentObject var store: AppStore
    let item: OutboxItem, current: Bool
    @State private var hovering = false

    var body: some View {
        let d = item.draft, to = parseAddresses([d.to, d.cc, d.bcc].joined(separator: ",")).map(\.display).joined(separator: ", ")
        let (title, note, symbol, tint) = status
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.scaled(size: 16)).foregroundStyle(tint).frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(to.isEmpty ? "(no recipient)" : to).font(.scaled(size: 14, weight: .semibold)).lineLimit(1)
                    Text(d.subject.isEmpty ? "(no subject)" : d.subject).font(.scaled(size: 14)).foregroundStyle(.secondary).lineLimit(1)
                }
                (Text(title).fontWeight(.semibold).foregroundStyle(tint) + Text(note.isEmpty ? "" : "  \(note)").foregroundStyle(.secondary))
                    .font(.scaled(size: 12.5)).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.status != .sending {
                HStack(spacing: 6) {
                    action(store.beingChecked(item) ? "Check now" : item.status == .unconfirmed ? "Resend" : "Send now", store.beingChecked(item) ? "Check now (S)" : "Send now (S)") { store.sendNow(item) }
                    if !store.beingChecked(item) { action("Edit", "Edit (Return)") { store.editOutbox(item) } }
                    action("Delete", "Delete (#)") { store.deleteFromOutbox(item) }
                }.font(.scaled(size: 12.5)).fixedSize()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(current ? Theme.accent.opacity(0.14) : Color.primary.opacity(hovering ? 0.05 : 0)))
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }

    private var status: (String, String, String, Color) {
        switch item.status {
        case .sending: return ("Sending…", "", "paperplane", .secondary)
        case .waiting: return ("Waiting to send", "Goes out by itself when Keymail can reach the mail server.", "clock", .secondary)
        case .refused: return ("Not sent", item.error ?? "", "exclamationmark.circle", .red)
        case .unconfirmed:
            let gmail = store.beingChecked(item)
            return (gmail ? "Checking whether it was sent" : "May have been sent",
                    gmail ? "Keymail is asking Gmail and won't send it twice." : "The connection dropped before the mail server confirmed it. Check with the recipient before you resend.",
                    "questionmark.circle", .orange)
        }
    }

    private func action(_ title: String, _ help: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(title).padding(.horizontal, 8).frame(height: 26) }.buttonStyle(ToolStyle()).help(help)
    }
}
