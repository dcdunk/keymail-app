import AppKit
import SwiftUI
import WebKit
import UniformTypeIdentifiers
import EmailCore
import EventKit
import QuickLook

// MARK: Main

/// Window width class: narrow windows tighten up, wide ones keep reading width comfortable.
struct LayoutWidth { var width: CGFloat = 1200
    var compact: Bool { width < 1000 }
    var wide: Bool { width >= 1500 }
    var margin: CGFloat { compact ? 16 : 32 }
}
private struct LayoutWidthKey: EnvironmentKey { static let defaultValue = LayoutWidth() }
extension EnvironmentValues { var layout: LayoutWidth { get { self[LayoutWidthKey.self] } set { self[LayoutWidthKey.self] = newValue } } }

struct MainView: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        GeometryReader { geo in content(LayoutWidth(width: geo.size.width)) }
    }

    func content(_ layout: LayoutWidth) -> some View {
        HStack(spacing: 0) {
            // Folders sit beside the inbox (like the context panel on the right), so they can stay open while you work.
            if store.foldersVisible {
                Group { if store.calendarOpen { CalendarListPanel() } else { FolderPanel() } }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            if store.calendarOpen { CalendarScreen() } else if let t = store.toolScreen { ToolScreenView(screen: t) } else {
            VStack(spacing: 0) {
                Header().zIndex(1) // search dropdown must draw above the list below it
                    // Settings covers the top bar; its ✕ sits on the account capsule, which must not steal the click.
                    .allowsHitTesting(!store.settingsOpen).accessibilityHidden(store.settingsOpen)
                if store.searchFiltersOpen { SearchFilters() }
                if store.inboxLayout == "split" { SplitInbox() }
                else if store.inboxLayout == "stream" { StreamInbox() }
                else if store.inboxLayout == "film" { FilmstripInbox() }
                else if store.inboxLayout == "agent" { AgentInbox() }
                else if store.threadOpen, let c = store.selected { ThreadView(conversation: c) } else { ListView() }
            }
            // Sized to the space between the side panels, not the whole window: with both panels open the top bar
            // and toolbars used to think they had room they didn't, and pushed buttons off-screen.
            .environment(\.layout, LayoutWidth(width: layout.width - (store.foldersVisible ? 280 : 0)
                                                - (store.contextVisible && layout.width >= 1100 ? 290 : 0)))
            }
            // The context panel needs room; narrow windows hide it automatically.
            if store.contextVisible, layout.width >= 1100 {
                if store.calendarOpen { CalendarContextPanel().transition(.move(edge: .trailing).combined(with: .opacity)) }
                else if store.toolScreen == nil, let c = store.selected { ContextPanel(conversation: c).transition(.move(edge: .trailing).combined(with: .opacity)) }
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: store.sidebarOpen)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: store.contextOpen)
        .animation(.easeOut(duration: 0.2), value: store.calendarOpen)
        .animation(.easeOut(duration: 0.2), value: store.toolScreen)
        // Exactly the window's width: if the inbox asks for more, Settings, menus and popups still line up with the
        // window instead of the wider content (Settings lost its right edge and scroll bar in split view).
        .frame(width: layout.width, alignment: .leading)
        .overlayPreferenceValue(CoachAnchorKey.self) { anchors in
            GeometryReader { proxy in CoachTips(anchors: anchors, proxy: proxy) }
        }
        .environment(\.layout, layout)
        .overlay(alignment: .top) { if store.paletteOpen { PaletteView().padding(.top, 90) } }
        .overlay(alignment: .bottom) { StatusBar() }   // banner toast + busy pill float over the content, never push it
        .overlay { ModalLayer() }
        .overlay { SettingsPanel() }   // above drafts, so Settings opened from a draft (Edit signatures) is usable
        .overlay { PopupLayer() }
        .coordinateSpace(name: "main")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.mainFrame = $0 }
        .quickLookPreview($store.previewURL)
    }
}

struct Header: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.layout) private var layout
    @State private var rightEdge: CGFloat = 0   // this bar's right end in the window; padding doesn't move it
    @FocusState private var searchFocused: Bool
    private var tabs: some View {
        let members = store.tabMembers
        return HStack(spacing: 6) {
        ForEach(store.shownTabs, id: \.self) { name in
            let on = name == store.tabName
            Button { store.goTab(name) } label: {
                HStack(spacing: 7) {
                    Text(name).font(.scaled(size: 15, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                    let n = store.count(name, in: members)
                    if !n.isEmpty { Text(n).font(.scaled(size: 13)).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .modifier(SelectedGlass(on: on))
                .contentShape(Capsule())
            }.buttonStyle(.plain)
        }
        Button { store.splitSettingsOpen = true } label: { Image(systemName: "rectangle.split.3x1").frame(width: 34, height: 34).contentShape(Circle()) }
            .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
            .padding(.leading, 6).help("Edit split inboxes")
        }
        .coachAnchor("tabs")
    }

    var body: some View {
        HStack(spacing: 6) {
            if !store.foldersPinned {   // pinned in Settings: the folders are always there, so no button
                Button { if !store.foldersPinned { store.sidebarOpen.toggle() } } label: { Image(systemName: "line.3.horizontal").frame(width: 34, height: 34).contentShape(Circle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
                    .help("Folders (←)").padding(.trailing, 8)
            }
            if store.searchOpen || (store.folder?.hasPrefix("Search: ") ?? false) {
                TokenSearchBar()
            } else if let f = store.folder {
                HStack(spacing: 10) {
                    Text(f).font(.scaled(size: 15, weight: .semibold)).lineLimit(1)
                    KeyHint("Esc")
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .glass(Capsule())
            } else {
                // Tabs that don't fit scroll sideways. They used to widen the bar past the window on wide windows, which
                // moved the open email, which moved this bar's buttons, about 50 times over for every change of width.
                ViewThatFits(in: .horizontal) {
                    tabs
                    ScrollView(.horizontal, showsIndicators: false) { tabs }
                }
                .layoutPriority(1)   // all the room the buttons don't need; the Spacer gets what's left
            }
            // Compose and Fetch mail sit with the inbox controls on the left; app-wide buttons stay on the right.
            if store.showsTopBarButton("Compose") {
            Button { store.compose() } label: {
                Image(systemName: "square.and.pencil").font(.scaled(size: 15, weight: .medium))
                    .frame(width: 34, height: 34).contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(.primary).glass(Circle(), interactive: true)
            .help("New email (\(Hotkeys.label("c")))").coachAnchor("compose")
            }
            if store.showsTopBarButton("Fetch mail") {
            Button { Task { await store.tick() } } label: {
                Group {
                    if store.syncing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.triangle.2.circlepath") }
                }.frame(width: 34, height: 34).contentShape(Circle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
            .disabled(store.syncing).help("Fetch mail (⌘R)")
            }
            Spacer()
            let away = store.vacations.filter { (store.state.activeAccount == nil || $0.key == store.state.activeAccount) && $0.value.isActive() }
            if !away.isEmpty {
                Button { store.openSettings() } label: {
                    Label("Out of office", systemImage: "airplane").font(.scaled(.callout)).foregroundStyle(.orange)
                        .padding(.horizontal, 10).padding(.vertical, 6).background(Capsule().fill(Color.orange.opacity(0.12)))
                }.buttonStyle(.plain).handCursor().help("Auto-reply is on for " + away.keys.map(store.label).joined(separator: ", ") + ". Change it in Settings → Gmail.")
            }
            // Search button: an entry point for mouse users, and something for the search tip to point at.
            if store.showsTopBarButton("Search") {
            Button { store.searchOpen = true } label: { Image(systemName: "magnifyingglass").frame(width: 34, height: 34).contentShape(Circle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
                .help("Search (/)").coachAnchor("search")
            }
            if store.showsTopBarButton("Settings") {
            Button { store.openSettings() } label: { Image(systemName: "gearshape").frame(width: 34, height: 34).contentShape(Circle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
                .help("Settings (⌘,)")
            }
            if store.showsTopBarButton("Packages") { PackagesButton() }
            if store.calendarEnabled && store.showsTopBarButton("Calendar") { ViewSwitchButton(toCalendar: true) }
            AccountCapsule().coachAnchor("palette")
        }
        .glassGroup(spacing: 10)
        .contentShape(Rectangle())
        .contextMenu {
            Section("Show in top bar") {
                ForEach(AppStore.topBarButtons, id: \.self) { b in
                    Toggle(b, isOn: Binding(get: { store.showsTopBarButton(b) }, set: { _ in store.toggleTopBarButton(b) }))
                }
            }
        }
        .padding(.leading, layout.margin).padding(.top, 34).padding(.bottom, 12)
        // With an email open, the buttons end at the email card's right edge instead of the window's.
        .padding(.trailing, store.threadRightEdge.map { max(layout.margin, rightEdge - $0) } ?? layout.margin)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("main")).maxX } action: { rightEdge = $0 }
    }
}

/// The account menu at the right end of the top bar, in mail and in the calendar.
struct AccountCapsule: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        MenuButton(width: 320, trailing: true, entries: { store.accountEntries() }) {
            HStack(spacing: 10) {
                if store.state.accounts.count > 1 {
                    Circle().fill(store.state.activeAccount.map(store.accountColor) ?? Theme.chip("all")).frame(width: 7, height: 7)
                }
                Text(store.state.activeAccount.map(store.label) ?? (store.state.accounts.count > 1 ? "All accounts" : store.state.accounts.first.map(store.label) ?? ""))
                Image(systemName: "chevron.down").font(.scaled(size: 10, weight: .semibold))
            }
            .font(.scaled(size: 14)).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .glass(Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).handCursor().fixedSize()
    }
}

/// Packages (G P), with how many arrive today.
struct PackagesButton: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        let today = Self.arrivingToday(store)
        Button { store.openTool(.packages) } label: {
            Image(systemName: "shippingbox").font(.scaled(size: 14)).frame(width: 34, height: 34).contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).glass(Circle(), interactive: true)
        .overlay(alignment: .topTrailing) {
            if today > 0 {
                Text("\(today)").font(.scaled(size: 9.5, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16).background(Capsule().fill(Theme.accent))
                    .offset(x: 9, y: -8).zIndex(1).allowsHitTesting(false)
            }
        }
        .help(today > 0 ? "Packages (G P): \(today) arriving today" : "Packages (G P)")
        .accessibilityLabel("Packages")
    }
    @MainActor static func arrivingToday(_ store: AppStore) -> Int { store.allPackages.filter { !store.arrived($0) && $0.arrivesToday() }.count }
}

/// Mail ⇄ Calendar. Sits in the same spot in both top bars, so one click flips back and forth.
/// In the calendar it shows the inbox's unread count.
struct ViewSwitchButton: View {
    @EnvironmentObject var store: AppStore
    let toCalendar: Bool
    var body: some View {
        Button { toCalendar ? store.openCalendar() : store.closeCalendar() } label: {
            Image(systemName: toCalendar ? "calendar" : "envelope").font(.scaled(size: 14, weight: .medium))
                .frame(width: 34, height: 34).contentShape(Circle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary).glass(Circle(), interactive: true, tint: Theme.accent.opacity(0.25))
        .overlay(alignment: .topTrailing) {
            let unread = toCalendar ? 0 : store.inboxShown.filter(\.isUnread).count
            if unread > 0 {
                Text(unread > 99 ? "99+" : "\(unread)").font(.scaled(size: 9.5, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16).background(Capsule().fill(Theme.accent))
                    .offset(x: 9, y: -8).zIndex(1).allowsHitTesting(false)   // clear of the envelope (issue #8)
            }
        }
        .help(toCalendar ? "Calendar (G C). Drop an email here to block time for it." : "Inbox (G I)")
        .accessibilityLabel(toCalendar ? "Calendar" : "Inbox")
        .dropDestination(for: String.self) { ids, _ in
            guard toCalendar, let id = ids.first else { return false }
            store.startPlacing(id)
            return true
        }
    }
}

/// A floating toast ("Moved to Trash. ⌘Z to undo."). It floats over the bottom of the window instead of sitting in
/// the layout, so showing or closing it never shifts the inbox.
struct BannerView: View {
    let text: String; let close: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Text(text).font(.scaled(.callout)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Button(action: close) { Image(systemName: "xmark").font(.scaled(size: 10, weight: .semibold)).frame(width: 20, height: 20) }
                .buttonStyle(ToolStyle()).help("Dismiss")
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 7)
        .floatingPanel(Capsule())   // nearly solid: it sits over mail, which mustn't show through the text
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
        .frame(maxWidth: 560)
    }
}

struct ListView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.layout) private var layout
    var body: some View {
        let items = store.visible
        let selectedID = store.selected?.id
        if items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: store.searchResults == nil ? "checkmark.circle" : "magnifyingglass").font(.scaled(size: 34, weight: .light))
                Text(store.searchResults == nil ? "Inbox zero" : "No results").font(.scaled(.title3).weight(.medium))
                Text(store.searchResults == nil ? "Nothing left in \(store.tabName)." : "Try a different search.").foregroundStyle(.secondary)
            }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { c in
                            Row(c: c, selected: c.id == selectedID).id(c.id)
                                .coachAnchor(c.id == items.first?.id ? "row" : "")
                                .onTapGesture { store.open(c) }   // one click opens, like Superhuman
                        }
                        ShowMoreRow()
                    }
                    .padding(.horizontal, layout.compact ? 8 : 24).padding(.bottom, 48)
                }
                .onChange(of: store.selectedID) { _, id in if let id { proxy.scrollTo(id) } }
            }
        }
    }
}

/// Under search results when a server had more than it sent: asks every account for the next page.
struct ShowMoreRow: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        if store.searchResults != nil, store.searchMayHaveMore {
            Button { store.showMoreResults() } label: {
                Label("Show more results", systemImage: "arrow.down.circle").font(.scaled(.callout).weight(.medium))
            }
            .buttonStyle(.plain).foregroundStyle(Theme.accent)
            .frame(maxWidth: .infinity).padding(.vertical, 16)
            .help("Load older matches from the server")
        }
    }
}

struct Row: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.layout) private var layout
    let c: Conversation
    let selected: Bool
    @State private var hovering = false

    func quick(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button { store.act(on: c, action) } label: {
            Image(systemName: icon).frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).help(help).handCursor()
    }
    /// Superhuman's dots: blue unread, purple returned reminder, yellow starred.
    var dot: Color {
        if c.isUnread { return Theme.accent }
        if let b = store.state.bumped[c.id], c.latest.date <= b { return .purple }
        if c.isStarred { return .yellow }
        return .clear
    }
    var body: some View {
        let unread = c.isUnread
        let chips = c.labels.compactMap { store.labelName($0, account: c.account) }.filter { !isAppLabel($0) }.sorted()
        HStack(spacing: 0) {
            Circle().fill(dot).frame(width: 7, height: 7).frame(width: 26)
            HStack(spacing: 6) {
                Text(participantsLabel(c, me: store.me)).lineLimit(1)
                let warnings = senderWarnings(c.latest, known: store.knownContacts)
                if !warnings.isEmpty {
                    Image(systemName: "exclamationmark.shield.fill").font(.scaled(size: 11)).foregroundStyle(.orange)
                        .help("Possible phishing: " + warnings.joined(separator: " "))
                }
                if c.messages.count > 1 { Text("\(c.messages.count)").foregroundStyle(.secondary) }
                if c.messages.contains(where: { $0.attachments.contains { !$0.isInline } }) {
                    Image(systemName: "paperclip").font(.scaled(size: 12)).foregroundStyle(.secondary).help("Has attachments")
                }
            }
            .font(.scaled(size: 15, weight: unread ? .semibold : .regular))
            .frame(width: layout.compact ? 170 : 260, alignment: .leading)
            HStack(spacing: 8) {
                ForEach(chips, id: \.self) { name in
                    Text(name.lowercased()).font(.scaled(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.chip(name))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.chip(name).opacity(0.12)))
                }
                if store.readyDraft(c) != nil {
                    Label("Draft", systemImage: "pencil.line").font(.scaled(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.accent.opacity(0.14))).help("A reply is written and waiting")
                }
                Text(c.latest.subject).font(.scaled(size: 15, weight: unread ? .semibold : .regular)).lineLimit(1).layoutPriority(1)
                Text(c.latest.snippet).font(.scaled(size: 15)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 16)
            if hovering {
                HStack(spacing: 2) {
                    quick("checkmark", "Done (E)") { store.markDone() }
                    MenuButton(width: 270, trailing: true, entries: { store.remindEntries(c, ifNoReply: false) }) {
                        Image(systemName: "clock").frame(width: 28, height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).handCursor().fixedSize().help("Remind me (\(Hotkeys.label("h")))")
                    quick(c.isStarred ? "star.fill" : "star", c.isStarred ? "Unstar (S)" : "Star (S)") { store.toggleStar() }
                    quick("trash", "Delete (⌫)") { store.trash() }
                }
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .trailing)
            } else {
                Text(shortDate(c.latest.date)).font(.scaled(size: 14).monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 130, alignment: .trailing)
            }
        }
        .padding(.vertical, 15).padding(.trailing, 14)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Theme.selection : hovering ? Color.primary.opacity(0.04) : .clear))
        .contentShape(Rectangle())
        .onHover { h in
            hovering = h
            if h { store.rightClickTarget = c } else if store.rightClickTarget?.id == c.id { store.rightClickTarget = nil }
        }
        // A row that scrolls away or is archived while hovered can't leave a stale right-click target behind.
        .onDisappear { if store.rightClickTarget?.id == c.id { store.rightClickTarget = nil } }
        // Drag onto the top bar's Calendar button to block time for this email.
        .draggable(c.id) { Label(c.latest.subject, systemImage: "envelope").padding(8).glass(Capsule()) }
    }
}

struct StatusBar: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        VStack(spacing: 8) {
            if let b = store.banner {
                BannerView(text: b) { store.banner = nil }.transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let b = store.busy {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(b).font(.scaled(.callout)) }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glass(Capsule())
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 16)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.banner)
    }
}
