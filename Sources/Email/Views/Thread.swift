import AppKit
import SwiftUI
import WebKit
import UniformTypeIdentifiers
import EmailCore
import EventKit
import QuickLook

// MARK: Thread

struct ThreadView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.layout) private var layout
    let conversation: Conversation
    var embedded = false   // inside the split layout: the list stays on screen, so no Back button

    @AppStorage("threadNewestFirst") private var newestFirst = false
    @AppStorage("emailButtons") private var emailButtons = "text"   // "icons" or "text"
    @AppStorage("emailButtonKeys") private var showKeys = true
    @AppStorage("emailContentTheme") private var contentTheme = "auto"
    @Environment(\.colorScheme) private var scheme
    var contentDark: Bool { contentTheme == "dark" || (contentTheme == "auto" && scheme == .dark) }

    @ViewBuilder var inlineReply: some View {
        if let m = store.composing, m.inline, m.context?.id == conversation.id {
            ComposeView(model: m)
                .padding(.top, 8).padding(.bottom, 6)   // a little breathing room inside the card, top and bottom
                .frame(minHeight: 454).fixedSize(horizontal: false, vertical: true)
                .solidPanel(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.accent.opacity(0.35)))
                .environment(\.closeCard, CloseCard { store.composing = nil })
                .id(m.id)
        }
    }

    @ViewBuilder var readyDraft: some View {
        if store.composing?.context?.id != conversation.id { ReadyDraftCard(conversation: conversation) }
    }

    /// The email's action buttons (Reply … Summarize, Claude Code, next/previous).
    static let buttonHeight: CGFloat = 31
    /// Cards stop at this width on big monitors; the subject and buttons above them stop at the same edges.
    static let cardWidth: CGFloat = 960

    typealias Action = (key: String, label: String, icon: String, run: () -> Void)

    /// Above the email, in three groups: answer it, deal with it, let AI help. Claude Code and next/previous sit apart on the right.
    /// Narrow windows (a vertical monitor, split view) drop names, then key badges, so the row never pushes the window wider.
    var actionBar: some View {
        ViewThatFits(in: .horizontal) {
            actionRow(names: emailButtons == "text" && !layout.compact, keys: showKeys && !layout.compact, claudeName: !layout.compact)
            actionRow(names: false, keys: showKeys && !layout.compact, claudeName: !layout.compact)
            actionRow(names: false, keys: false, claudeName: false)
        }
        .font(.scaled(.callout)).foregroundStyle(.secondary)
        .padding(.horizontal, layout.compact ? 16 : 40).padding(.bottom, 12)
    }

    func actionRow(names: Bool, keys: Bool, claudeName: Bool) -> some View {
        HStack(spacing: 10) {
            group([(Hotkeys.label("r"), "Reply", "arrowshape.turn.up.left", { store.reply(all: false) }),
                   (Hotkeys.label("a"), "Reply all", "arrowshape.turn.up.left.2", { store.reply(all: true) }),
                   (Hotkeys.label("f"), "Forward", "arrowshape.turn.up.right", { store.forward() })], names: names, keys: keys)
            group([(Hotkeys.label("e"), "Done", "checkmark", { store.markDone() }),
                   (Hotkeys.label("h"), "Remind", "clock", { store.openPalette("remind") }),
                   (Hotkeys.label("b"), "Event", "calendar.badge.plus", { store.createEventFromEmail() }),
                   conversation.inSpam
                       ? (Hotkeys.label("!"), "Not junk", "tray.and.arrow.down", { store.markNotJunk() })
                       : (Hotkeys.label("!"), "Junk", "xmark.bin", { store.markJunk() }),
                   ("⌫", "Delete", "trash", { store.trash() })], names: names, keys: keys)
            group([("⇧R", "Instant reply", "sparkles", { store.instantReply() }),
                   (Hotkeys.label("i"), "Summarize", "text.append", { store.summarize() })], ai: true, names: names, keys: keys)
            Spacer(minLength: 0)
            Button { store.sendToClaudeCode() } label: {
                HStack(spacing: 6) { BrandLogo(brand: "claude", size: 15); if claudeName { Text("Claude Code") } }
                    .font(.scaled(.callout)).padding(.horizontal, 9).frame(height: Self.buttonHeight)
            }.buttonStyle(ToolStyle()).help("Send this email to Claude Code")
            HStack(spacing: 0) {
                Button { store.move(-1) } label: { Image(systemName: "chevron.up").frame(width: Self.buttonHeight, height: Self.buttonHeight) }.buttonStyle(ToolStyle()).help("Previous (\(Hotkeys.label("k")))")
                Button { store.move(1) } label: { Image(systemName: "chevron.down").frame(width: Self.buttonHeight, height: Self.buttonHeight) }.buttonStyle(ToolStyle()).help("Next (\(Hotkeys.label("j")))")
            }
        }
    }

    /// A set of related actions on one soft pill. The AI set is tinted and labelled so it reads apart from the rest.
    func group(_ actions: [Action], ai: Bool = false, names: Bool, keys: Bool) -> some View {
        HStack(spacing: 2) {
            if ai && (names || keys) {
                Text("AI").font(.scaled(size: 10, weight: .bold)).tracking(0.6).foregroundStyle(Theme.accent).padding(.leading, 6).padding(.trailing, 2)
            }
            ForEach(actions, id: \.label) { a in
                Button(action: a.run) {
                    HStack(spacing: 6) {
                        Image(systemName: a.icon).accessibilityLabel(a.label)
                        if names { Text(a.label) }
                        if keys { KeyHint(a.key) }
                    }.font(.scaled(.callout)).padding(.horizontal, 9).frame(height: Self.buttonHeight)
                }.buttonStyle(ToolStyle()).help("\(a.label) (\(KeyHint.display(a.key)))")
            }
        }
        .padding(2)
        .background(Capsule().fill(ai ? Theme.accent.opacity(0.10) : Color.primary.opacity(0.05)))
        .overlay(Capsule().strokeBorder(ai ? Theme.accent.opacity(0.25) : Color.primary.opacity(0.06)))
    }

    var body: some View {
        VStack(spacing: 0) {
          VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(conversation.latest.subject).font(.scaled(size: 22, weight: .semibold)).textSelection(.enabled).lineLimit(2)
                Spacer()
                if conversation.messages.count > 1 {
                    Button { newestFirst.toggle() } label: {
                        Label(newestFirst ? "Newest first" : "Oldest first", systemImage: "arrow.up.arrow.down").font(.scaled(.callout)).padding(.horizontal, 6)
                    }.buttonBorderShape(.capsule).help("Change the order of messages in this thread")
                }
                // Shows the email's current look; click to flip it (saved, same as Settings → Email content).
                Button { contentTheme = contentDark ? "light" : "dark" } label: {
                    Image(systemName: contentDark ? "moon.fill" : "sun.max.fill").font(.scaled(.callout)).frame(width: 18).padding(.horizontal, 2)
                }
                .buttonBorderShape(.capsule)
                .help(contentDark ? "Emails are dark. Click for light." : "Emails are light. Click for dark.")
                if !embedded {
                    Button { store.threadOpen = false } label: {
                        Label("Back", systemImage: "chevron.left").font(.scaled(.callout)).padding(.horizontal, 6)
                    }.buttonBorderShape(.capsule).help("Back to the list (Esc)")
                }
            }
            .padding(.horizontal, layout.compact ? 16 : 40).padding(.top, 4).padding(.bottom, 10)
            actionBar
            InstantReplyBar(conversation: conversation)
            UnsubscribeBar(conversation: conversation)
          }
          // Same edges as the email cards below: their width cap plus the side padding every row here adds.
          .frame(maxWidth: Self.cardWidth + 2 * (layout.compact ? 16 : 40))
          // The cards' right edge (this block's minus its side padding), so the top bar's buttons can end there too.
          .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("main")).maxX - (layout.compact ? 16 : 40) } action: { x in
              if abs((store.threadRightEdge ?? -1) - x) > 0.5 { store.threadRightEdge = x }
          }
          .frame(maxWidth: .infinity)
            ScrollView {
                // Not lazy: a lazy stack guesses the height of emails out of sight, and correcting the guess laid the window
                // out over and over (freezes.stack.txt, 1.0.63). shortcut: ⇧O loads every email at once; page threads past ~100.
                VStack(alignment: .leading, spacing: 12) {
                    let all = store.shownMessages(conversation), single = all.count == 1
                    // Inline reply (Settings → General): above the newest email when newest is on top, else below it.
                    // The ready draft sits where your reply would go: above the newest email or below it.
                    if newestFirst { inlineReply; readyDraft }
                    ForEach(newestFirst ? all.reversed() : all) { m in
                        if store.isOpen(m, in: conversation) || single { MessageCard(message: m, collapsible: !single) { store.threadToggled.formSymmetricDifference([m.key]) } }
                        else { CollapsedMessage(message: m) { store.threadToggled.formSymmetricDifference([m.key]) } }
                    }
                    if !newestFirst { inlineReply; readyDraft }
                }
                .frame(maxWidth: Self.cardWidth)    // emails stay readable on big monitors
                .frame(maxWidth: .infinity)
                .padding(.horizontal, layout.compact ? 16 : 40).padding(.top, 6).padding(.bottom, 60)
            }
        }
        .onAppear { store.openThreadViews += 1 }
        .onDisappear { store.openThreadViews -= 1; if store.openThreadViews <= 0 { store.openThreadViews = 0; store.threadRightEdge = nil } }
        .id(conversation.id) // fresh expand state per thread
    }
}

/// One line per older message: who, when, and a preview. Click to expand.
struct CollapsedMessage: View {
    let message: Message
    let expand: () -> Void
    var body: some View {
        Button(action: expand) {
            HStack(spacing: 10) {
                Avatar(address: parseAddresses(message.from).first, size: 26)
                Text(parseAddresses(message.from).first?.display ?? message.from).fontWeight(.medium).lineLimit(1)
                Text(message.snippet).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(shortDate(message.date)).font(.scaled(.callout)).foregroundStyle(.secondary)
            }
            .font(.scaled(size: 14))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.04)))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// The sender's company logo when their site has one (see SenderLogos), otherwise their initial.
struct Avatar: View {
    let address: Address?
    var size: CGFloat = 34
    @ObservedObject private var logos = SenderLogos.shared
    @AppStorage("loadSenderLogos") private var showLogos = true
    var body: some View {
        let key = address?.email ?? "?"
        let domain = logoDomain(for: key)
        Group {
            if let logo = logos.images[SenderLogos.personKey(key)] ?? domain.flatMap({ showLogos ? logos.images[SenderLogos.key($0, senderName: address?.name)] : nil }) {
                Group {
                    // The circle takes the icon's own background color (white for bare marks), with the mark centered on it.
                    if logo.photo {   // a profile photo fills the circle
                        Image(nsImage: logo.image).resizable().interpolation(.high).scaledToFill()
                    } else {
                        Circle().fill(Color(nsColor: logo.background ?? .white))
                            .overlay(Image(nsImage: logo.image).resizable().interpolation(.high).scaledToFit()
                                .padding(size * (logo.background == nil ? 0.18 : 0.08)))
                    }
                }
                .frame(width: size, height: size).clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
            } else {
                Circle().fill(Theme.chip(key).opacity(0.2)).frame(width: size, height: size)
                    .overlay(Text(String((address?.display ?? "?").prefix(1)).uppercased())
                        .font(.scaled(size: size * 0.42, weight: .semibold)).foregroundStyle(Theme.chip(key)))
            }
        }
        .task(id: "\(key)\(showLogos)") { logos.loadPhoto(key); if let domain { await logos.load(domain, senderName: address?.name) } }
    }
}

/// Native header + the email body in its own isolated web view + native attachment buttons.
struct MessageCard: View {
    @EnvironmentObject var store: AppStore
    let message: Message
    let collapsible: Bool
    let collapse: () -> Void
    var showQuoted: Bool { store.quotedShown.contains(message.key) }
    @AppStorage("showQuotedHistory") private var showQuotedHistory = false
    @State private var showAllRecipients = false
    var loadImagesOnce: Bool { store.imagesShown.contains(message.key) }   // "Load images" for just this message
    @AppStorage("loadRemoteImages") private var loadRemoteImages = false
    @AppStorage("cardOpacity") private var cardOpacity = 1.0
    @AppStorage("emailContentTheme") private var contentTheme = "auto"   // auto (match app), light, dark
    @Environment(\.colorScheme) private var scheme
    var contentDark: Bool { contentTheme == "dark" || (contentTheme == "auto" && scheme == .dark) }

    var body: some View {
        let from = parseAddresses(message.from).first
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Avatar(address: from)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(from?.display ?? message.from).font(.scaled(size: 15, weight: .semibold))
                        if let e = from?.email, from?.name.isEmpty == false { Text(e).font(.scaled(.callout)).foregroundStyle(.secondary) }
                        if let e = from?.email, e.contains("@") {
                            Button { store.copyAddress(e) } label: { Image(systemName: "doc.on.doc").font(.scaled(size: 11)) }
                                .buttonStyle(.plain).foregroundStyle(.tertiary).handCursor()
                                .help("Copy \(e)").accessibilityLabel("Copy email address")
                        }
                    }
                    (Text(recipients).foregroundStyle(.secondary)
                        + (store.state.accounts.count > 1 ? Text("  ·  ").foregroundStyle(.tertiary)
                            + Text(store.label(message.account)).fontWeight(.medium).foregroundStyle(store.accountColor(message.account)) : Text("")))
                        .font(.scaled(.callout)).lineLimit(showAllRecipients ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .contentShape(Rectangle()).handCursor()
                        .onTapGesture { showAllRecipients.toggle() }
                        .help(showAllRecipients ? "Click to show less" : "Click to show every recipient and address")
                }
                Spacer()
                if message.labelIds.contains("DRAFT") && !message.labelIds.contains("SENT") {
                    // Your unsent reply in this conversation: marked clearly, one click to keep writing.
                    Text("Draft").font(.scaled(.caption).weight(.semibold)).foregroundStyle(.orange)
                        .padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill(Color.orange.opacity(0.14)))
                    Button {
                        if let c = store.allConversations.first(where: { $0.account == message.account && $0.threadId == message.threadId }) {
                            store.openDraft(c, message: message)
                        }
                    } label: { Label("Continue editing", systemImage: "pencil") }
                        .controlSize(.small).buttonBorderShape(.capsule).help("Open this draft in compose")
                }
                PhishingPill(senderReasons: senderWarnings(message, known: store.knownContacts),
                             links: message.html.map { EmailFacts.of($0).links } ?? [])
                Text(message.date.formatted(date: .abbreviated, time: .shortened)).font(.scaled(.callout)).foregroundStyle(.secondary)
                if !message.labelIds.contains("DRAFT") {
                    // Answer this email, not only the newest one in the thread (issue #7).
                    Menu {
                        Button("Reply") { store.reply(all: false, to: message) }
                        Button("Reply all") { store.reply(all: true, to: message) }
                        Button("Forward") { store.forward(message) }
                    } label: { Image(systemName: "arrowshape.turn.up.left") }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .foregroundStyle(.secondary).help("Reply to this email").accessibilityLabel("Reply to this email")
                }
                if collapsible {
                    Button(action: collapse) { Image(systemName: "chevron.up") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            // Clicking the header of an expanded older message collapses it again.
            .contentShape(Rectangle())
            .onTapGesture { if collapsible { collapse() } }
            .contextMenu {
                let people = store.copyableAddresses(message)
                if people.count == 1, let p = people.first { Button("Copy Email Address") { store.copyAddress(p.email) } }
                else if !people.isEmpty {
                    Section("Copy Email Address") {
                        ForEach(people, id: \.email) { p in Button(p.name.isEmpty ? p.email : "\(p.name) <\(p.email)>") { store.copyAddress(p.email) } }
                    }
                }
            }
            .help(collapsible ? "Click to collapse" : "")
            if message.calendar != nil || message.attachments.contains(where: { $0.mimeType == "text/calendar" || $0.name.lowercased().hasSuffix(".ics") }) {
                InviteCard(message: message)
            }
            bodyView
            let files = message.attachments.filter { !$0.isInline }
            let photos = files.filter { $0.mimeType.hasPrefix("image/") }
            if !photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(photos, id: \.id) { a in
                            let img = store.thumbnails[message.key + "|" + a.id]
                            Button { store.preview(account: message.account, messageId: message.id, attachmentId: a.id, name: a.name) } label: {
                                Group {
                                    if let img, img.size.width > 0 { Image(nsImage: img).resizable().scaledToFill() }
                                    else { ZStack { Color.primary.opacity(0.06); ProgressView().controlSize(.small) } }
                                }
                                .frame(width: 160, height: 120).clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
                            }
                            .buttonStyle(.plain).handCursor().help(a.name)
                            .onAppear { store.loadThumbnail(message, a) }
                        }
                    }
                }
            }
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(files, id: \.id) { a in
                            HStack(spacing: 2) {
                                Button { store.preview(account: message.account, messageId: message.id, attachmentId: a.id, name: a.name) } label: {
                                    Label {
                                        Text(a.name).lineLimit(1)
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file)).foregroundStyle(.secondary)
                                    } icon: { Image(systemName: icon(a.mimeType)) }
                                    .font(.scaled(.callout))
                                }.buttonStyle(.plain).handCursor().help("Click to preview")
                                Divider().frame(height: 16).padding(.horizontal, 6)
                                Button { store.preview(account: message.account, messageId: message.id, attachmentId: a.id, name: a.name) } label: {
                                    Image(systemName: "eye")
                                }.buttonStyle(.plain).handCursor().help("Preview")
                                Button { store.download(account: message.account, messageId: message.id, attachmentId: a.id, name: a.name) } label: {
                                    Image(systemName: "arrow.down.circle")
                                }.buttonStyle(.plain).handCursor().padding(.leading, 6).help("Download to your Downloads folder")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.08)))
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.035)))
    }

    var recipients: String { recipientLine(to: message.to, cc: message.cc, me: store.me, full: showAllRecipients) }

    @ViewBuilder var bodyView: some View {
        if let html = message.html {
            let facts = EmailFacts.of(html), images = store.inlineData[message.key] ?? [:]
            if !loadRemoteImages && !loadImagesOnce && facts.hasRemote {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                    Text("Remote images are blocked to protect your privacy.").font(.scaled(.callout)).foregroundStyle(.secondary)
                    Button("Load images") { store.imagesShown.insert(message.key) }.quiet().help("Load images (⌘K → Load images)")
                }
            }
            // HTML emails are designed for a light page, so they sit on a white "paper" card, like Apple Mail does.
            // Settings → General: hide the earlier conversation each reply carries (••• shows it). Forwards stay whole.
            let fwd = message.subject.lowercased().hasPrefix("fw")
            let whole = showQuotedHistory || fwd
            // Keyed the way the click arrives (WebKit lowercases the host and adds a trailing "/"), so a link whose text
            // shows one site and goes to another always asks first. Both web views get it, the earlier history too.
            let flagged = facts.flagged
            EmailWebView(html: facts.inlined(whole ? .whole : .body, images), cardOpacity: cardOpacity,
                         dark: contentDark, blockRemote: !loadRemoteImages && !loadImagesOnce, suspicious: flagged)
                .id(loadImagesOnce) // the blocker is set when the web view is made, so a new one loads the images
                .clipShape(RoundedRectangle(cornerRadius: 10))
            if !whole, facts.split.quoted != nil {
                quotedToggle
                if showQuoted {
                    EmailWebView(html: facts.inlined(.quoted, images), cardOpacity: cardOpacity,
                                 dark: contentDark, blockRemote: !loadRemoteImages && !loadImagesOnce, suspicious: flagged)
                        .clipShape(RoundedRectangle(cornerRadius: 10)).opacity(0.8)
                }
            }
        } else {
            let whole = message.text ?? message.snippet
            // A forward is the point of the email: keep it whole, as the HTML path does.
            let parts = showQuotedHistory || message.subject.lowercased().hasPrefix("fw") ? (body: whole, quoted: nil) : splitQuoted(whole)
            VStack(alignment: .leading, spacing: 8) {
                // Match app: plain text sits on the card in app colors. Forced light/dark: it gets the same "paper" as HTML emails.
                EmailWebView(html: plainToHTML(parts.body), dark: contentDark, themed: contentTheme == "auto")
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                if let q = parts.quoted {
                    quotedToggle
                    if showQuoted { EmailWebView(html: plainToHTML(q), dark: contentDark, themed: contentTheme == "auto").opacity(0.7) }
                }
            }
        }
    }

    var quotedToggle: some View {
        Button { store.quotedShown.formSymmetricDifference([message.key]) } label: {
            Text("•••").font(.scaled(size: 12, weight: .bold)).padding(.horizontal, 8).padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }.buttonStyle(.plain).handCursor().help(showQuoted ? "Hide earlier messages (.)" : "Show earlier messages (.)")
    }

    func icon(_ mime: String) -> String {
        if mime.hasPrefix("image/") { return "photo" }
        if mime.contains("pdf") { return "doc.richtext" }
        if mime.contains("spreadsheet") || mime.contains("excel") || mime.contains("csv") { return "tablecells" }
        if mime.contains("zip") { return "doc.zipper" }
        if mime == "text/calendar" { return "calendar" }
        return "paperclip"
    }
}

/// What one email's HTML says about itself, worked out once. Thread views redraw on every change in the store (a banner, a
/// hover, a sync), and these are regexes over HTML that can run to megabytes, all on the main thread.
@MainActor final class EmailFacts {
    enum Part { case whole, body, quoted }
    let html: String
    let links: [SuspiciousLink]
    let flagged: [String: String]
    let hasRemote: Bool
    let split: (body: String, quoted: String?)
    private var inlinedParts: [Part: (images: Int, html: String)] = [:]

    private init(_ html: String) {
        let html = linkifyHTML(html)   // bare web addresses in the text become clickable, like the plain-text path
        self.html = html
        links = suspiciousLinks(html)
        flagged = Dictionary(links.map { (normalizedLink($0.href), $0.reason) }, uniquingKeysWith: { a, _ in a })
        hasRemote = hasRemoteContent(html)
        split = splitQuotedHTML(html)
    }

    /// The part with its cid: images filled in. Images only ever get added, so their count says when to redo it.
    func inlined(_ part: Part, _ images: [String: String]) -> String {
        let source = part == .whole ? html : part == .body ? split.body : split.quoted ?? ""
        if images.isEmpty { return source }
        if let hit = inlinedParts[part], hit.images == images.count { return hit.html }
        let out = inlineImages(source, images)
        inlinedParts[part] = (images.count, out)
        return out
    }

    // ponytail: at most 50 emails remembered, which NSCache may drop at any time; only costs a recompute.
    private static let cache: NSCache<NSString, EmailFacts> = { let c = NSCache<NSString, EmailFacts>(); c.countLimit = 50; return c }()
    static func of(_ html: String) -> EmailFacts {
        if let hit = cache.object(forKey: html as NSString) { return hit }
        let made = EmailFacts(html)
        cache.setObject(made, forKey: html as NSString)
        return made
    }
}

/// One email's HTML in its own web view: its CSS can't leak into the app, JavaScript is off,
/// it sizes itself to the content, and scrolling passes through to the thread.
struct EmailWebView: NSViewRepresentable {
    let html: String
    var padding = "16px 20px"
    var cardOpacity = 1.0   // < 1 lets the window glass show through the email's background
    var dark = false        // HTML emails: invert colors (keeping photos as-is) to read on dark mode
    var themed = false      // plain-text emails: app font and light/dark colors, transparent background
    var blockRemote = true   // plain-text bodies have no remote content either way
    var suspicious: [String: String] = [:]   // href → why it looks like phishing; clicking asks first
    @State private var height: CGFloat = 120
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> PassThroughWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent() // no cookies or storage shared between emails
        if blockRemote, let blocker = RemoteContent.blocker {
            config.userContentController.add(blocker)
        }
        if !blockRemote { config.setURLSchemeHandler(ImageFetcher.shared, forURLScheme: "kmimg-https") }
        config.userContentController.addUserScript(WKUserScript(source: Coordinator.darkScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let v = PassThroughWebView(frame: .zero, configuration: config)
        v.navigationDelegate = context.coordinator
        v.pageZoom = Font.scale
        v.uiDelegate = context.coordinator
        if !themed { v.appearance = NSAppearance(named: .aqua) } // HTML emails render as their senders designed them (light)
        v.setValue(false, forKey: "drawsBackground") // the page's own background (below) decides how see-through it is
        context.coordinator.onHeight = { h in if abs(h - height) > 1 { height = h } }
        return v
    }
    func updateNSView(_ v: PassThroughWebView, context: Context) {
        context.coordinator.suspicious = suspicious
        // SwiftUI calls this on every redraw of the thread, and any change in the store redraws it. An unchanged email
        // stops here, before the regexes below run over all of its HTML.
        let input = Coordinator.Input(html: html, padding: padding, opacity: cardOpacity, dark: dark, themed: themed, blockRemote: blockRemote)
        guard context.coordinator.input != input else { return }
        context.coordinator.input = input
        // U+FFFC is a placeholder some senders (Apple, for its logo) leave in the text; the Mac draws it as an "OBJ" box.
        var html = html.replacingOccurrences(of: "\u{FFFC}", with: "")
        if !blockRemote { html = proxyRemoteImages(html) }
        let page = themed ? Self.wrapThemed(html) : Self.wrap(html, padding: padding, opacity: cardOpacity, dark: dark, blockRemote: blockRemote)
        // Emails that ship their own dark design only show it when the page is in dark appearance.
        if !themed { v.appearance = NSAppearance(named: dark && emailHasOwnDarkMode(html) ? .darkAqua : .aqua) }
        guard context.coordinator.last != page else { return }
        context.coordinator.last = page
        v.loadHTMLString(page, baseURL: nil)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassThroughWebView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 600, height: height)
    }

    /// Minimal reset only; never override the sender's layout (forcing image heights broke sprites and banners).
    static func wrap(_ html: String, padding: String = "16px 20px", opacity: Double = 1, dark: Bool = false, blockRemote: Bool = false) -> String {
        // Dark: an email with its own dark design gets it (the web view runs in dark appearance); then darkScript
        // recolors whatever is still light, element by element (images untouched).
        // Many senders' dark designs only cover part of the email (Apple's darkens the header and footer, not the body),
        // so darkScript still runs and darkens whatever stayed light. It skips anything already dark.
        let native = dark && emailHasOwnDarkMode(html)
        let recolor = dark
        let darkCSS = (recolor ? "img.lm-plate { background-color: #fff; border-radius: 3px; }" : "") + (native ? " :root { color-scheme: light dark; }" : "")
        let bg = dark ? "30,30,32" : "255,255,255"
        return """
        <!doctype html><html\(recolor ? " class=\"lm-dark\"" : "")><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">\(blockRemote ? "<meta http-equiv=\"Content-Security-Policy\" content=\"\(emailBlockRemotePolicy)\">" : "")
        <style>
        html, body { margin: 0; padding: 0; background: rgba(\(bg),\(String(format: "%.2f", opacity))); color: \(dark ? "#e8e8ea" : "#1d1d1f"); }
        \(darkCSS)
        body { padding: \(padding); font: 15px -apple-system, Helvetica, sans-serif; line-height: 1.45; overflow-wrap: anywhere; }
        img { max-width: 100%; }
        /* In a table cell a percentage max-width lets a neighbouring width="100%" cell squeeze the picture to nothing
           (a sender's logo banner vanished). Cap those by the window instead: 40px covers the widest page padding. */
        td img { max-width: calc(100vw - 40px); }
        /* Many templates set html/body to height:100%, which pins the measured height to the view's starting size
           and cuts the email off. Higher specificity than a sender's own !important rule on plain html/body. */
        html:root, html:root > body { height: auto !important; min-height: 0 !important; max-height: none !important; }
        a, a * { cursor: pointer; }
        table { max-width: 100%; }
        /* "anywhere" lets a table cell shrink to one letter wide, so a receipt's "$199.00" column stacked one character
           per line. break-word still wraps long words in a cell but keeps the column as wide as its longest word. */
        td, th { overflow-wrap: break-word; }
        pre { white-space: pre-wrap; }
        </style></head><body>\(html)</body></html>
        """
    }

    /// Plain text styled like the rest of the app, following light/dark mode.
    static func wrapThemed(_ html: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><style>
        :root { color-scheme: light dark; }
        html, body { margin: 0; padding: 0; background: transparent; color: CanvasText; }
        body { font: 15px -apple-system, sans-serif; line-height: 1.55; overflow-wrap: anywhere; }
        a { color: LinkText; cursor: pointer; }
        </style></head><body>\(html)</body></html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        /// Dark mode rules, applied to every element of the email:
        ///  1. Images are left to inkScript, below.
        ///  2. Light backgrounds become dark, keeping their hue.
        ///  3. Dark text and borders become light, keeping their hue (links stay blue).
        ///  4. Mid-tone and dark backgrounds (buttons, banners) stay as designed, except a near-black button that sat on
        ///     a light background: it gets lighter, or only its label would show on the dark page.
        ///  5. Anything drawn on a background image is left alone.
        /// Safe to run more than once: already-dark backgrounds and light text are skipped.
        static let darkScript = """
        (function(){if(!document.documentElement.classList.contains('lm-dark'))return;
        function rgb(c){var m=/rgba?\\(([\\d.]+),\\s*([\\d.]+),\\s*([\\d.]+)(?:,\\s*([\\d.]+))?/.exec(c||'');return m?[+m[1]/255,+m[2]/255,+m[3]/255,m[4]===undefined?1:+m[4]]:null}
        function lum(c){return .299*c[0]+.587*c[1]+.114*c[2]}
        function setL(c,L){var r=c[0],g=c[1],b=c[2],mx=Math.max(r,g,b),mn=Math.min(r,g,b),d=mx-mn,l=(mx+mn)/2,h=0,s=0;
        if(d){s=l>.5?d/(2-mx-mn):d/(mx+mn);h=mx==r?(g-b)/d+(g<b?6:0):mx==g?(b-r)/d+2:(r-g)/d+4;h/=6}
        function f(t){t=(t%1+1)%1;var q=L<.5?L*(1+s):L+s-L*s,p=2*L-q;return t<1/6?p+(q-p)*6*t:t<.5?q:t<2/3?p+(q-p)*(2/3-t)*6:p}
        return 'rgba('+Math.round(f(h+1/3)*255)+','+Math.round(f(h)*255)+','+Math.round(f(h-1/3)*255)+','+c[3]+')'}
        function dark(c){return setL(c,.12+(1-lum(c))*.5)}
        var media=/^(IMG|PICTURE|VIDEO|SVG|svg|CANVAS)$/;
        function onPicture(el){for(var p=el;p&&p.nodeType===1;p=p.parentElement){if(/url\\(/.test(getComputedStyle(p).backgroundImage))return true}return false}
        /* A small one-off background picture (a circle or logo in a corner) over most of a light design: the colour
           under it is what the text sits on (issue #11: black headline left on the darkened page). The browser already
           loaded the picture, so its size is known right away. ponytail: an area check, not pixel sampling; a large
           photo, a tiled pattern or one not loaded yet still counts as an unknown picture. */
        function decor(p,cs){if(!/no-repeat/.test(cs.backgroundRepeat)||/cover|contain|%/.test(cs.backgroundSize))return false;
        var u=/url\\((["']?)(.*?)\\1\\)/.exec(cs.backgroundImage);if(!u)return false;var im=new Image();im.src=u[2];
        var r=p.getBoundingClientRect();return im.complete&&im.naturalWidth>0&&r.width*r.height>0&&im.naturalWidth*im.naturalHeight<.5*r.width*r.height}
        /* The colour actually behind an element: its own or the nearest ancestor's (null = a picture). */
        function behind(el){for(var p=el;p&&p.nodeType===1;p=p.parentElement){var cs=getComputedStyle(p),bi=cs.backgroundImage;
        if(bi&&bi!=='none'){if(!/url\\(/.test(bi))return rgb(bi);if(!decor(p,cs))return null}
        var c=rgb(cs.backgroundColor);if(c&&c[3]>.5)return c}return [30/255,30/255,32/255,1]}
        var all=[].slice.call(document.querySelectorAll('html, body, body *')).filter(function(el){return !media.test(el.tagName)&&!onPicture(el)});
        /* 1. Light backgrounds become dark, keeping their hue, including gradients used as a solid fill (a common way
              senders block dark mode). Borders that would vanish get lighter. Images are never touched. */
        all.forEach(function(el){var cs=getComputedStyle(el),bg=rgb(cs.backgroundColor),bi=cs.backgroundImage;
        if(bg&&bg[3]>0&&lum(bg)>.6){el.style.setProperty('background-color',dark(bg),'important');el.setAttribute('data-lm-bg','1')}
        if(bi&&bi!=='none'&&!/url\\(/.test(bi)){var g=rgb(bi);if(g&&lum(g)>.6){el.style.setProperty('background-image','none','important');el.style.setProperty('background-color',dark(g),'important');el.setAttribute('data-lm-bg','1')}}
        ['top','right','bottom','left'].forEach(function(side){var w=parseFloat(cs['border-'+side+'-width']),bc=rgb(cs['border-'+side+'-color']);
        if(w>0&&bc&&lum(bc)<.35)el.style.setProperty('border-'+side+'-color',setL(bc,.45),'important')})});
        /* A near-black button (an element that is one link and nothing else) on a page that was light. */
        all.forEach(function(el){var bg=rgb(getComputedStyle(el).backgroundColor),t=el.textContent.trim();
        if(!bg||bg[3]<.5||lum(bg)>.22||!t||el.hasAttribute('data-lm-bg')||el.hasAttribute('data-lm-btn')||el.offsetHeight>90)return;
        var a=el.tagName==='A'?[el]:el.querySelectorAll('a');if(a.length!==1||a[0].textContent.trim()!==t)return;
        for(var p=el.parentElement;p;p=p.parentElement){var c=rgb(getComputedStyle(p).backgroundColor);
        if(c&&c[3]>.5){if(!p.hasAttribute('data-lm-bg')&&!p.hasAttribute('data-lm-btn'))return;break}}
        el.style.setProperty('background-color',setL(bg,.3),'important');el.setAttribute('data-lm-btn','1')});
        /* 2. Dark text becomes light only where the colour behind it really is dark now, so text can never end up
              light-on-light (or be changed on top of a picture). */
        [].slice.call(document.querySelectorAll('html, body, body *')).filter(function(el){return !media.test(el.tagName)}).forEach(function(el){var fg=rgb(getComputedStyle(el).color),bg=behind(el);
        if(fg&&bg&&lum(fg)<.6&&lum(bg)<.5)el.style.setProperty('color',setL(fg,.86-lum(fg)*.4),'important')});})();0
        """

        /// Dark mode for logos and icons with see-through backgrounds: ink too dark to see on the dark page is redrawn
        /// light with a hint of its own hue. Colors that already show, solid pictures and photos stay as sent.
        /// Works on each separate shape, so in one logo the black letters change and the orange carrot doesn't, and a
        /// dark shape with white inside it (an App Store badge) is left alone: lightening it would hide the white.
        /// The old white backing (lm-plate) is only for what can't be redrawn: pictures whose pixels can't be read
        /// (plain http), dark cut-out photos and GIFs. Skips tracking pixels, spacers and anything on a sender's own dark background.
        /// shortcut: a GIF without .gif in its address that has dark ink stops animating; pass the type from ImageFetcher if it comes up.
        static let inkScript = """
        if(document.documentElement.classList.contains('lm-dark'))document.querySelectorAll('img:not([data-lm-ink])').forEach(function(i){var w=i.clientWidth,h=i.clientHeight;
        if(!i.complete||!i.naturalWidth||w<=12||h<=12||w/h>=12||h/w>=12)return;
        for(var p=i.parentElement,n=0;p&&n<6;p=p.parentElement,n++){if(getComputedStyle(p).backgroundImage!=='none')return;}
        for(var q=i.parentElement;q&&q!==document.body;q=q.parentElement){var c=getComputedStyle(q).backgroundColor;
        if(c&&c!=='transparent'&&!/rgba\\([^)]*,\\s*0\\)$/.test(c)){if(!q.hasAttribute('data-lm-bg'))return;break}}
        i.setAttribute('data-lm-ink','1');
        function plate(){i.classList.add('lm-plate')}
        var W=i.naturalWidth,H=i.naturalHeight,N=W*H;if(N>4e6)return plate();
        var cv=document.createElement('canvas'),g=cv.getContext('2d'),im,d;cv.width=W;cv.height=H;
        try{g.drawImage(i,0,0,W,H);im=g.getImageData(0,0,W,H);d=im.data}catch(e){return plate()}
        /* Contrast with the page below 2.5:1 = too dark to see. a = how solid the ink is: the page shows through the rest. */
        function lin(v){v/=255;return v<=.04045?v/12.92:Math.pow((v+.055)/1.055,2.4)}
        var L=[];for(var v=0;v<256;v++)L.push(lin(v));
        function hidden(o,a){function on(v){return L[Math.round(v*a+30*(1-a))]}return .2126*on(d[o])+.7152*on(d[o+1])+.0722*on(d[o+2])<.108}
        var solid=0,dim=0,tones={},count=0;
        for(var o=0;o<d.length;o+=4){if(d[o+3]<26)continue;solid++;if(hidden(o,1))dim++;
        var k=(d[o]>>4)<<8|(d[o+1]>>4)<<4|d[o+2]>>4;if(!tones[k]){tones[k]=1;count++}}
        if(solid>N*.97)return;
        if(count>200){if(dim>solid/2)plate();return}
        /* One connected shape at a time, judged by its most solid part, so soft edges and shadows don't count as ink. */
        var seen=new Uint8Array(N),stack=new Int32Array(N),changed=false;
        for(var s=0;s<N;s++){if(seen[s]||!d[s*4+3])continue;
        var end=1,dark=0,light=0,top=0;stack[0]=s;seen[s]=1;
        for(var at=0;at<end;at++){var x=stack[at],X=x%W,f;top=Math.max(top,d[x*4+3]);
        for(var dy=-W;dy<=W;dy+=W)for(var dx=-1;dx<2;dx++){var y=x+dy+dx;
        if(y>=0&&y<N&&X+dx>=0&&X+dx<W&&!seen[y]&&d[y*4+3]){seen[y]=1;stack[end++]=y}}}
        if(top<64)continue;
        for(at=0;at<end;at++){f=stack[at]*4;if(d[f+3]<=top/2)continue;
        if(hidden(f,top/255))dark++;else if(d[f]>200&&d[f+1]>200&&d[f+2]>200)light++}
        if(!dark||light>dark*.05)continue;
        changed=true;
        for(at=0;at<end;at++){f=stack[at]*4;if(!hidden(f,top/255))continue;
        var m=.299*d[f]+.587*d[f+1]+.114*d[f+2];for(var j=0;j<3;j++)d[f+j]=228-m*.4+(d[f+j]-m)*.35}}
        if(!changed)return;
        if(/\\.gif([?#]|$)|^data:image\\/gif/i.test(i.currentSrc||i.src))return plate();
        g.putImageData(im,0,0);i.style.setProperty('content','url('+cv.toDataURL()+')','important')});0
        """
        struct Input: Equatable { let html, padding: String, opacity: Double, dark, themed, blockRemote: Bool }
        var input: Input?
        var last = ""
        var suspicious: [String: String] = [:]
        var onHeight: (CGFloat) -> Void = { _ in }
        func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
            // Images keep loading after "finish", so measure a few times as they arrive.
            w.evaluateJavaScript(Self.darkScript)
            for delay in [0.0, 0.4, 1.2, 3.0] { measure(w, after: delay, plates: true) }
        }
        /// "Finish" waits for every image, and one slow tracker or image server can hold it back for good,
        /// leaving the email stuck at its starting height. So measure while the page is still loading too.
        func webView(_ w: WKWebView, didCommit navigation: WKNavigation!) {
            for delay in [0.3, 1.0, 2.5, 5.0, 10.0] { measure(w, after: delay, plates: false) }
        }
        func measure(_ w: WKWebView, after delay: Double, plates: Bool) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak w] in
                if plates { w?.evaluateJavaScript(Self.inkScript) }
                w?.evaluateJavaScript("Math.ceil(Math.max(document.body.getBoundingClientRect().height, document.body.scrollHeight))") { r, _ in
                    if let h = r as? CGFloat { self?.onHeight(h) } else if let h = r as? Double { self?.onHeight(CGFloat(h)) }
                }
            }
        }
        func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Only our own initial page load renders inside the view; every click goes through openChecked.
            switch emailNavigation(url: a.request.url, startedByPage: a.navigationType == .other, hasTargetFrame: a.targetFrame != nil) {
            case .render: decisionHandler(.allow)
            case .block: decisionHandler(.cancel)
            case .open:
                decisionHandler(.cancel)
                if let url = a.request.url { openChecked(url) }
            }
        }

        /// Web links open directly unless flagged; flagged links, and anything that isn't http(s) or mailto,
        /// get one confirmation showing where they really go (linkWarning is an allowlist).
        func openChecked(_ url: URL) {
            // An email link inside an email: a new draft right here, not a round trip through the Mac's default mail app.
            if url.scheme?.lowercased() == "mailto" { Task { @MainActor in AppStore.current?.compose(mailto: url) }; return }
            let reason = suspicious[normalizedLink(url.absoluteString)]
                ?? linkWarning(href: url.absoluteString, shown: "")
            guard let reason else { NSWorkspace.shared.open(url); return }
            Task { @MainActor in AppStore.current?.linkPrompt = LinkPrompt(url: url, reason: reason) }
        }
        func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = a.request.url { openChecked(url) }
            return nil
        }
    }
}

/// Sends scroll-wheel events to the thread instead of scrolling inside the email,
/// and shows the pointing hand over links (SwiftUI otherwise keeps resetting it to the arrow).
/// Fetches an email's images for its web view ("kmimg-https://x" → "https://x") and hands back only the bytes and type,
/// so a sender's "same-origin only" header can't hide them. Same request the web view would make, minus cookies.
final class ImageFetcher: NSObject, WKURLSchemeHandler {
    static let shared = ImageFetcher()
    private var live = Set<ObjectIdentifier>()
    /// Memory only: URLSession.shared would write every sender's image and its tracking address to an unencrypted cache on disk.
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let s = task.request.url?.absoluteString, s.hasPrefix("kmimg-"), let url = URL(string: String(s.dropFirst(6))) else {
            return task.didFailWithError(URLError(.badURL))
        }
        var req = URLRequest(url: url)
        req.setValue(task.request.value(forHTTPHeaderField: "User-Agent"), forHTTPHeaderField: "User-Agent")
        req.setValue("image/webp,image/avif,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        req.httpShouldHandleCookies = false
        let id = ObjectIdentifier(task)
        live.insert(id)
        session.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                guard self.live.remove(id) != nil else { return }   // the email closed; answering now would crash
                guard let data, let http = response as? HTTPURLResponse, error == nil else {
                    return task.didFailWithError(error ?? URLError(.badServerResponse))
                }
                let type = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                task.didReceive(HTTPURLResponse(url: task.request.url!, statusCode: http.statusCode, httpVersion: nil,
                                                headerFields: ["Content-Type": type, "Access-Control-Allow-Origin": "*"])!)
                task.didReceive(data)
                task.didFinish()
            }
        }.resume()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { live.remove(ObjectIdentifier(task)) }
}

final class PassThroughWebView: WKWebView {
    private var overLink = false
    private var pending = false

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas where t.owner === self && t.userInfo?["links"] != nil { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: ["links": true]))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !pending else { return } // one lookup in flight at a time
        let p = convert(event.locationInWindow, from: nil)
        let y = isFlipped ? p.y : bounds.height - p.y
        pending = true
        // Runs in the app's own script world, which works even though the email's scripts are off.
        evaluateJavaScript("(function(){var e=document.elementFromPoint(\(p.x),\(y));return !!(e&&e.closest('a[href]'));})()") { [weak self] r, _ in
            guard let self else { return }
            self.pending = false
            self.overLink = (r as? Bool) ?? false
            (self.overLink ? NSCursor.pointingHand : NSCursor.arrow).set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        (overLink ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        overLink = false
        NSCursor.arrow.set()
    }
}

/// When the sender supports one-click unsubscribe (RFC 8058), say so at the top of the thread.
/// Hidden for senders that failed authentication: unsubscribing would only confirm the address to a spammer.
struct UnsubscribeBar: View {
    @EnvironmentObject var store: AppStore
    let conversation: Conversation
    var body: some View {
        if let m = conversation.messages.last(where: { !$0.listUnsubscribe.isEmpty }), m.authFailed != true,
           case .oneClick = unsubscribeAction(header: m.listUnsubscribe, oneClickPost: m.listUnsubscribePost) {
            let sender = parseAddresses(m.from).first.map { $0.name.isEmpty ? $0.email : $0.name } ?? "this sender"
            HStack(spacing: 10) {
                Image(systemName: "hand.raised").foregroundStyle(Theme.accent)
                Text("You can unsubscribe from \(sender) with one click.").font(.scaled(.callout))
                Spacer()
                Button { store.unsubscribe() } label: {
                    HStack(spacing: 6) { Text("Unsubscribe"); KeyHint("⇧U") }.padding(.horizontal, 4)
                }.buttonBorderShape(.capsule)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent.opacity(0.18)))
            .padding(.horizontal, 40).padding(.bottom, 8)
        }
    }
}
