import AppKit
import SwiftUI

/// What a popup card shows. Every card the app puts in the top-right corner (Ready, Where should
/// this call go?, Join, the brief, Explain and Summary, Record this call?) is one of these, drawn by
/// one view (CardView) in one kind of window (PopupPanel), so they look and behave alike:
///
///   [icon] EYEBROW                         status  pin  ×
///   Title, up to two lines
///   when · how long · app
///   [chip ▾] [chip ▾]            what it is and where it went, each a menu to change it
///   “what was heard”
///   Body text
///   ⚠ notes
///   footer, small
///   ⋯  [Other]  [Main action]
///   ───────────── countdown bar
///
/// Every piece but the eyebrow is optional. Long text wraps and is cut with "…" at a fixed number
/// of lines, except the brief, shown whole and scrolling inside the card on a screen too short for
/// it; buttons that don't fit on one row go one under the other: nothing runs off the card.
struct CardContent {
    enum Kind {
        case ready, ask, join, brief, explain, summary, record, late, info, problem

        var symbol: String {
            switch self {
            case .ready: return "checkmark.circle.fill"
            case .ask: return "questionmark.circle.fill"
            case .join: return "video.fill"
            case .brief: return "person.text.rectangle.fill"
            case .explain: return "text.bubble.fill"
            case .summary: return "list.bullet.rectangle.fill"
            case .record: return "record.circle.fill"
            case .late: return "person.fill.questionmark"
            case .info: return "info.circle.fill"
            case .problem: return "exclamationmark.triangle.fill"
            }
        }
        var tint: Color {
            switch self {
            case .ready: return .green
            case .ask: return .orange
            case .join: return .blue
            case .brief: return .purple
            case .explain, .summary: return .teal
            case .record: return .red
            case .late: return .blue
            case .info: return .gray
            case .problem: return .yellow
            }
        }
        var label: String {
            switch self {
            case .ready: return "Ready to review"
            case .ask: return "Where should this call go?"
            case .join: return "Meeting"
            case .brief: return "Brief"
            case .explain: return "Explain"
            case .summary: return "Summary"
            case .record: return "Record this call?"
            case .late: return "Still waiting"
            case .info: return "Call Recorder"
            case .problem: return "Call Recorder"
            }
        }
    }

    /// A small coloured label: what the call is (its type), where it went. With `menu`, clicking it
    /// opens those actions (Change type…, Make private…), and it shows a ▾.
    struct Chip {
        var symbol: String
        var text: String
        var tint: Color
        var menu: [CardAction] = []
        var help: String = ""
    }

    /// One line with an icon under the body: a follow-up drafted, a destination that failed.
    struct Note {
        var symbol: String
        var text: String
        var tint: Color = .secondary
        /// Lines shown at most; 0: all of it (a warning the owner decides on is never cut).
        var lines = 3
    }

    var kind: Kind
    /// The small heading over the title; the kind's own label when nil.
    var eyebrow: String? = nil
    var title: String = ""
    var subtitle: String = ""
    var chips: [Chip] = []
    /// What was heard (Explain): shown in quotes, in italics, the end of it when long.
    var quote: String = ""
    var body: String = ""
    /// Body lines that start with a short "Label: " (the brief's "Last time (12 Nov): ", "Raise: ")
    /// get the label in bold.
    var labelled = false
    /// Lines of the body shown at most (the rest is cut with "…"); 0: no limit. Not for a labelled
    /// body (the brief), which is always shown whole.
    var bodyLines = 0
    /// The body is shown whole, and scrolls inside the card when the card would be taller than the
    /// screen (the brief): never cut, never off the card.
    var scrolls = false
    var notes: [Note] = []
    /// Boxes to tick before pressing a button (the "before it's shared" card): the buttons read them.
    var choices: CardChoices? = nil
    var footer: String = ""
    /// The covered card has no private text in the view or its accessibility labels.
    var reveal: (() -> CardContent)? = nil
    /// Buttons, the first one the main one (drawn filled, on the right). Pressing one closes the card.
    var actions: [CardAction] = []
    /// More actions, in the ⋯ menu beside the buttons.
    var more: [CardAction] = []
}

/// The ticked boxes of a card, read by its buttons when pressed.
final class CardChoices: ObservableObject {
    struct Item: Identifiable { let id: String; let title: String; let help: String }
    let items: [Item]
    @Published var on: Set<String>
    init(_ items: [Item], on: Set<String>) { self.items = items; self.on = on }
}

private struct ChoicesView: View {
    @ObservedObject var choices: CardChoices
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(choices.items) { item in
                Toggle(item.title, isOn: Binding(get: { choices.on.contains(item.id) },
                                                 set: { v in if v { choices.on.insert(item.id) } else { choices.on.remove(item.id) } }))
                    .toggleStyle(.checkbox).font(.system(size: 12)).help(item.help)
            }
        }
    }
}

struct CardAction {
    var title: String
    /// The card stays, and the action changes what it shows (Share with team… asks on the same card).
    var staysOpen = false
    /// In a menu: a submenu with these, instead of an action of its own.
    var children: [CardAction] = []
    var run: () -> Void = {}
}

/// A card's time left. Read from a clock rather than counted in ticks, so late or missed ticks can't
/// leave the bar behind. `now` is seconds of `clock`, which stands still while the Mac sleeps.
struct CardCountdown: Equatable {
    let total: Double
    /// Seconds left at `since`, or for good while paused.
    private var left: Double
    /// When it last started running; nil: paused.
    private var since: Double?

    static var clock: Double { ProcessInfo.processInfo.systemUptime }

    init(total: Double, now: Double = clock) {
        self.total = total
        left = total
        since = now
    }

    func left(now: Double = clock) -> Double { max(0, left - (since.map { max(0, now - $0) } ?? 0)) }
    func fraction(now: Double = clock) -> Double { total > 0 ? left(now: now) / total : 0 }

    mutating func pause(now: Double = clock) {
        left = left(now: now)
        since = nil
    }

    mutating func resume(now: Double = clock) {
        if since == nil { since = now }
    }

    /// Seconds between redraws of the bar: about half a point of movement each, so it looks
    /// continuous without redrawing more than it has to. Paused, it doesn't move.
    var step: Double { since == nil ? 1 : min(1, max(1.0 / 30, total / (2 * PopupPanel.width))) }
}

/// The card an action belongs to, for actions made before their card is shown.
final class CardRef { weak var panel: PopupPanel? }

/// The card's state the view draws from; PopupPanel owns it and changes it.
final class CardModel: ObservableObject {
    @Published var content: CardContent
    /// The time before it closes by itself; nil: it stays.
    @Published var countdown: CardCountdown?
    @Published var working = false
    @Published var hovering = false
    @Published var kept = false
    /// A scrolling body's (the brief's) height before it scrolls; nil: the screen's (bodyMaxHeight).
    /// Lowered while cards stacked above leave less room, so the card shrinks instead of hiding.
    @Published var bodyCap: CGFloat?
    /// A scrolling body's height shown whole, measured when the content is set; 0 for other cards.
    private(set) var bodyHeight: CGFloat = 0
    var closable = true
    var onClose: () -> Void = {}
    var onKeep: () -> Void = {}
    var onReveal: () -> Void = {}
    var onAction: (CardAction) -> Void = { _ in }

    init(_ content: CardContent) {
        self.content = content
        measure()
    }

    /// Sets the content; a scrolling body is measured again.
    func set(_ content: CardContent) {
        self.content = content
        measure()
    }

    private func measure() {
        bodyHeight = content.scrolls && content.labelled && !content.body.isEmpty
            ? MainActor.assumeIsolated { CardView.rowsHeight(content.body) } : 0
    }

    /// The scrolling body's height on the card now: whole, or its cap when taller.
    var bodyShown: CGFloat { min(bodyHeight, bodyCap ?? CardView.bodyMaxHeight()) }
    /// The body scrolls: taller than its cap by more than a rounding error.
    var bodyScrolls: Bool { bodyHeight > (bodyCap ?? CardView.bodyMaxHeight()) + 1 }

    var status: String {
        // The countdown itself is the bar along the bottom edge; words only when it stops.
        if working { return "Working…" }
        if countdown != nil, hovering, !kept { return "Paused" }
        return ""
    }
}

struct CardView: View {
    @ObservedObject var model: CardModel
    static let padding: CGFloat = 14

    var body: some View {
        let c = model.content
        VStack(alignment: .leading, spacing: 8) {
            header(c)
            if !c.title.isEmpty || !c.subtitle.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if !c.title.isEmpty {
                        Text(c.title)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(c.title)
                    }
                    if !c.subtitle.isEmpty {
                        Text(c.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            if !c.chips.isEmpty {
                FlowLayout(spacing: 6) { ForEach(Array(c.chips.enumerated()), id: \.offset) { chip($0.element) } }
            }
            if !c.quote.isEmpty {
                Text(Self.quoted(c.quote))
                    .font(.system(size: 11.5).italic())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) { Rectangle().fill(c.kind.tint.opacity(0.6)).frame(width: 2) }
            }
            if !c.body.isEmpty, c.labelled {
                if c.scrolls, model.bodyScrolls {
                    // Taller than its cap (measured: CardModel.bodyHeight): the cap's height, the rest a
                    // scroll away, faded over the bottom 24 pt to show there is more. The padding lets
                    // the last line clear the fade once scrolled to the end.
                    ScrollView(.vertical) {
                        Self.rowsView(c.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.trailing, 10)
                            .padding(.bottom, 28)
                    }
                    .scrollIndicators(.visible)
                    .frame(height: model.bodyShown)
                    .mask(VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .black.opacity(0.1)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 24)
                    })
                } else {
                    Self.rowsView(c.body)
                }
            } else if !c.body.isEmpty {
                Text(AttributedString(c.body))
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .lineLimit(c.bodyLines > 0 ? c.bodyLines : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let ch = c.choices { ChoicesView(choices: ch) }
            ForEach(Array(c.notes.enumerated()), id: \.offset) { _, n in
                Label {
                    Text(n.text).font(.system(size: 11.5)).lineLimit(n.lines > 0 ? n.lines : nil).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: n.symbol).foregroundStyle(n.tint)
                }
                .labelStyle(NoteLabelStyle())
            }
            if !c.footer.isEmpty {
                Text(c.footer).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if c.reveal != nil {
                HStack {
                    Spacer(minLength: 0)
                    Button("Show details") { model.onReveal() }
                        .buttonStyle(.borderedProminent).tint(c.kind.tint).controlSize(.regular)
                }
            }
            if !c.actions.isEmpty || !c.more.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { Spacer(minLength: 0); buttons(c) }
                    VStack(alignment: .trailing, spacing: 6) { buttons(c) }.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, Self.padding)
        .padding(.top, 12)
        .padding(.bottom, 13)
        .frame(width: PopupPanel.width, alignment: .leading)
        .overlay(alignment: .bottom) { countdownBar(c) }
    }

    private func header(_ c: CardContent) -> some View {
        HStack(spacing: 6) {
            Image(systemName: c.kind.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(c.kind.tint)
            Text((c.eyebrow ?? c.kind.label).uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .kerning(0.4)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if model.working {
                ProgressView().controlSize(.mini)
            }
            let s = model.status
            if !s.isEmpty {
                Text(s).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
            }
            if model.countdown != nil || model.kept {
                iconButton(model.kept ? "pin.fill" : "pin", help: model.kept ? "Kept open until you close it" : "Keep open") { model.onKeep() }
                    .disabled(model.kept)
            }
            if model.closable {
                iconButton("xmark", help: "Close") { model.onClose() }
            }
        }
    }

    private func iconButton(_ symbol: String, help: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func chip(_ chip: CardContent.Chip) -> some View {
        let label = HStack(spacing: 4) {
            Image(systemName: chip.symbol).font(.system(size: 10, weight: .semibold))
            Text(chip.text).font(.system(size: 11.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            if !chip.menu.isEmpty {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.7)
            }
        }
        .foregroundStyle(chip.tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(chip.tint.opacity(0.16)))
        .overlay(Capsule().strokeBorder(chip.tint.opacity(0.35), lineWidth: 0.5))
        .frame(maxWidth: PopupPanel.width - 2 * Self.padding, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .help(chip.help.isEmpty ? chip.text : chip.help)
        return Group {
            if chip.menu.isEmpty { label }
            else {
                Button { CardMenu.pop(chip.menu, then: model.onAction) } label: { label.contentShape(Capsule()) }
                    .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func buttons(_ c: CardContent) -> some View {
        if !c.more.isEmpty {
            Button { CardMenu.pop(c.more, then: model.onAction) } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).frame(width: 16, height: 16)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help("More")
        }
        ForEach(Array(c.actions.enumerated().reversed()), id: \.offset) { i, a in
            if i == 0 {
                Button(a.title) { model.onAction(a) }
                    .buttonStyle(.borderedProminent)
                    .tint(c.kind.tint)
                    .controlSize(.regular)
                    .lineLimit(1)
            } else {
                Button(a.title) { model.onAction(a) }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder private func countdownBar(_ c: CardContent) -> some View {
        if let countdown = model.countdown, !model.kept, !model.working {
            TimelineView(.periodic(from: .now, by: countdown.step)) { _ in
                Rectangle()
                    .fill(c.kind.tint.opacity(model.hovering ? 0.35 : 0.7))
                    .frame(width: PopupPanel.width * countdown.fraction())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 2)
        }
    }

    /// The end of what was heard, about three lines' worth, in quotes.
    nonisolated static func quoted(_ heard: String) -> String {
        guard heard.count > 160 else { return "“\(heard)”" }
        var tail = heard.suffix(160).drop { $0 != " " }.trimmingCharacters(in: .whitespaces)
        if tail.isEmpty { tail = String(heard.suffix(160)) }   // no space to cut at (a language without them, a link)
        return "“…\(tail)”"
    }

    /// "Label: text" lines with the label in bold (a label of up to 32 characters, without a full stop),
    /// "## Section" lines as a small heading with a little space above it (the brief's About, Where
    /// things stand, To raise), and "- point" lines with a bullet.
    nonisolated static func labelled(_ text: String) -> AttributedString {
        var out = AttributedString()
        let lines = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        for (i, line) in lines.enumerated() {
            if i > 0 { out += AttributedString("\n") }
            if let h = heading(of: line) {
                if i > 0 {
                    var gap = AttributedString("\n")
                    gap.font = .system(size: 5)
                    out += gap
                }
                var head = AttributedString(h.uppercased())
                head.font = .system(size: 10.5, weight: .semibold)
                head.foregroundColor = .secondary
                out += head
            } else if let point = bullet(of: line) {
                out += AttributedString("•  " + point)
            } else if let (head, rest) = label(of: line) {
                var label = AttributedString(head)
                label.font = .system(size: 12.5, weight: .semibold)
                out += label
                out += AttributedString(rest)
            } else {
                out += AttributedString(line)
            }
        }
        return out
    }

    struct Row { var text: String; var point: Bool; var heading: Bool; var index: Int }

    /// A labelled body's rows: one per non-empty line, a point without its bullet. All of them: the
    /// brief is never cut (the model keeps it short, brief.py drops its least important lines).
    nonisolated static func rows(_ text: String) -> [Row] {
        let lines = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.enumerated().map { i, line in
            let p = bullet(of: line)
            return Row(text: p ?? line, point: p != nil, heading: heading(of: line) != nil, index: i)
        }
    }

    /// A labelled body, one row a line, so a point wraps under its own text (a hanging indent) and
    /// items get a little air between them.
    @ViewBuilder static func rowsView(_ body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(Self.rows(body).enumerated()), id: \.offset) { _, r in
                Group {
                    if r.point {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                            Text(r.text)   // as written: a point's "Ask about X: …" is no label
                        }
                    } else {
                        Text(Self.labelled(r.text))
                    }
                }
                .padding(.top, r.heading && r.index > 0 ? 8 : 0)
            }
        }
        .font(.system(size: 12.5))
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    /// The height of a labelled body shown whole, at the card's width.
    @MainActor static func rowsHeight(_ body: String) -> CGFloat {
        let v = NSHostingView(rootView: rowsView(body).frame(width: PopupPanel.width - 2 * padding))
        return ceil(v.fittingSize.height)
    }

    /// The tallest a scrolling body is shown before it scrolls: the screen's height less room for the
    /// rest of the card (header, a two-line title, footer, buttons: about 140), the recording badge
    /// (32, whether or not it shows, so the card doesn't change as a call starts) and the margins (20).
    nonisolated static func bodyMaxHeight(screen: CGFloat? = nil) -> CGFloat {
        let h = screen ?? MainActor.assumeIsolated { NSScreen.main?.visibleFrame.height } ?? 800
        return max(200, h - 192)
    }

    /// "About" for "## About" (one to four #); nil when the line isn't a heading.
    nonisolated static func heading(of line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("#") else { return nil }
        let h = t.drop(while: { $0 == "#" })
        guard t.count - h.count <= 4, h.first == " " else { return nil }
        let name = h.trimmingCharacters(in: CharacterSet(charactersIn: " #*_:"))
        return name.isEmpty ? nil : name
    }

    /// "the pilot" for "- the pilot" (or "• ", "* "); nil when the line isn't a point.
    nonisolated static func bullet(of line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespaces)
        for mark in ["- ", "• ", "* "] where t.hasPrefix(mark) {
            let rest = t.dropFirst(mark.count).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// ("Raise: ", "the pilot.") for "Raise: the pilot."; nil when the line has no short label first.
    nonisolated static func label(of line: String) -> (String, String)? {
        guard let r = line.range(of: ": "), line.distance(from: line.startIndex, to: r.lowerBound) <= 32,
              !line[..<r.lowerBound].contains(".") else { return nil }
        return (String(line[..<r.upperBound]), String(line[r.upperBound...]))
    }
}

private struct NoteLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.font(.system(size: 11))
            configuration.title
        }
    }
}

/// Chips side by side, onto the next line when they don't fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            let w = min(size.width, width)
            if x > 0, x + w > width { y += row + spacing; x = 0; row = 0 }
            x += w + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            let w = min(size.width, bounds.width)
            if x > bounds.minX, x + w > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: w, height: size.height))
            x += w + spacing
            row = max(row, size.height)
        }
    }
}

/// A plain menu at the pointer, for a chip's and the ⋯ button's actions.
enum CardMenu {
    private final class Target: NSObject {
        let action: CardAction
        let then: (CardAction) -> Void
        init(_ a: CardAction, _ then: @escaping (CardAction) -> Void) { action = a; self.then = then }
        @objc func fire() { then(action) }
    }

    static func pop(_ actions: [CardAction], then: @escaping (CardAction) -> Void) {
        let menu = make(actions, then)
        // After the click is over, so the same mouse-up doesn't close it again.
        RunLoop.main.perform(inModes: [.common]) {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private static func make(_ actions: [CardAction], _ then: @escaping (CardAction) -> Void) -> NSMenu {
        let menu = NSMenu()
        for a in actions {
            if !a.children.isEmpty {
                let item = NSMenuItem(title: a.title, action: nil, keyEquivalent: "")
                item.submenu = make(a.children, then)
                menu.addItem(item)
                continue
            }
            let t = Target(a, then)
            let item = NSMenuItem(title: a.title, action: #selector(Target.fire), keyEquivalent: "")
            item.target = t
            item.representedObject = t   // the menu keeps its target alive
            menu.addItem(item)
        }
        return menu
    }
}

/// A floating card in the top-right corner. It never takes focus from the call, shows over
/// full-screen meetings and on every Space, stacks under the recording badge and earlier cards
/// (newest on top), and closes itself after a countdown that pauses while the pointer is on it.
/// macOS is asked to leave it out of screen sharing and screenshots; not every sharing app honours it.
final class PopupPanel: NSPanel {
    static var open: [PopupPanel] = []
    static let width: CGFloat = 380

    let model: CardModel
    private let hosting: NSHostingView<CardView>
    private var timer: Timer?
    /// Where the pointer was when last looked at, to tell a moving pointer from one left lying there.
    private var lastPointer = NSEvent.mouseLocation
    /// The pointer was on the card at some time (Keep open and the buttons need it there too).
    private var touched = false
    /// Run when the countdown closes the card and the owner never touched it: nobody may have seen it.
    private var onUnseen: (() -> Void)?
    /// Counts the answers asked for on this card: only the newest one is shown.
    var job = 0
    /// The helper working on the newest answer: stopped when the card closes or a press asks for a longer one.
    var process: Process?
    var isKept: Bool { model.kept }
    var isShown: Bool { Self.open.contains { $0 === self } }
    /// Waiting for an answer (no countdown running yet).
    var isWorking: Bool { model.working }

    /// `countdown`: seconds before it closes by itself; nil: it stays. `working` (default: no
    /// countdown) shows a spinner: an answer is on its way. `closable: false` leaves out the ×, for a
    /// card that must be answered with one of its buttons. `onUnseen`: run once if the card closes by
    /// its countdown without the pointer ever on it.
    @discardableResult
    static func show(_ content: CardContent, countdown: Int?, working: Bool? = nil, closable: Bool = true,
                     onUnseen: (() -> Void)? = nil) -> PopupPanel {
        let p = PopupPanel(content, closable: closable)
        p.onUnseen = onUnseen
        p.update(content, countdown: countdown, working: working)
        open.append(p)
        p.orderFrontRegardless()
        layout()
        return p
    }

    private init(_ content: CardContent, closable: Bool) {
        model = CardModel(content)
        model.closable = closable
        hosting = FirstClickHostingView(rootView: CardView(model: model))
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .darkAqua)   // one look over any meeting, light or dark
        sharingType = .none

        let bg = HoverView()
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        bg.layer?.cornerCurve = .continuous
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        bg.onPointer = { [weak self] in self?.checkPointer() }
        contentView = bg
        hosting.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: bg.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])

        model.onClose = { [weak self] in self?.dismiss() }
        model.onKeep = { [weak self] in self?.keep() }
        model.onReveal = { [weak self] in
            guard let self, self.isShown, let details = self.model.content.reveal?() else { return }
            self.touched = true
            self.update(details, countdown: self.model.countdown.map { Int($0.total) }, working: self.model.working)
        }
        model.onAction = { [weak self] a in
            self?.touched = true
            if !a.staysOpen { self?.dismiss() }
            a.run()
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Before the event does its work, so a card whose menu it opens is held by then.
    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .scrollWheel].contains(event.type) { checkPointer(used: true) }
        super.sendEvent(event)
    }

    /// Replace the card's content; a countdown (seconds) starts the timer, nil leaves it as it is
    /// waiting (working, by default: a spinner shows).
    func update(_ content: CardContent, countdown: Int?, working: Bool? = nil) {
        model.set(content)
        model.working = working ?? (countdown == nil)
        if let c = countdown, !model.kept {
            model.countdown = CardCountdown(total: Double(c))
            checkPointer()
            timer?.invalidate()
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)   // also while a menu is open or a card is dragged
            timer = t
        } else if countdown == nil {
            timer?.invalidate(); timer = nil   // working again (pressed again): no closing meanwhile
            model.countdown = nil
        }
        fit()
    }

    /// As tall as the content (as wide as the card); again once SwiftUI has laid the new content out.
    private func fit() {
        let resize = { [weak self] in
            if self?.resizeToContent() == true { Self.layout() }
        }
        resize()
        DispatchQueue.main.async(execute: resize)
    }

    /// Sets the height to the content's; true when it changed.
    @discardableResult private func resizeToContent() -> Bool {
        hosting.layoutSubtreeIfNeeded()
        let h = max(56, ceil(hosting.fittingSize.height))
        guard abs(frame.height - h) > 0.5 else { return false }
        setContentSize(NSSize(width: Self.width, height: h))
        invalidateShadow()
        return true
    }

    /// A card with a scrolling body (the brief) takes the room left below the cards above it: its
    /// body's cap is lowered to fit (to 120 pt at least), or raised back to the screen's as room frees.
    private func fitScrollingBody(room: CGFloat) {
        guard model.content.scrolls, model.bodyHeight > 0 else { return }
        let chrome = frame.height - model.bodyShown
        let cap = max(120, min(CardView.bodyMaxHeight(), floor(room - chrome)))
        let current = model.bodyCap ?? CardView.bodyMaxHeight()
        guard abs(cap - current) > 0.5 else { return }
        model.bodyCap = cap >= CardView.bodyMaxHeight() ? nil : cap
        resizeToContent()
    }

    /// The pointer pauses the countdown while it is on the card. Looked up each time instead of kept
    /// from enter and exit events: macOS can leave out the exit when the card moves, resizes or hides
    /// under the pointer, and the countdown then stayed paused for good.
    /// `used`: the owner clicked or scrolled on the card, which holds it like moving the pointer there.
    private func checkPointer(used: Bool = false) {
        let pointer = NSEvent.mouseLocation
        let on = Self.pointerHolds(held: model.hovering, inside: isVisible && frame.contains(pointer),
                                   moved: used || pointer != lastPointer,
                                   tracking: RunLoop.current.currentMode == .eventTracking)
        lastPointer = pointer
        if on { touched = true }
        if on != model.hovering { model.hovering = on }
        guard var c = model.countdown else { return }
        if on { c.pause() } else { c.resume() }
        if c != model.countdown { model.countdown = c }
    }

    /// Whether the pointer holds the card open: it has to have moved, clicked or
    /// scrolled on the card. A card that opens
    /// under a pointer left lying there counts down as usual. `tracking`: a menu is open or the card
    /// is being dragged; a card already held stays held, as its own menu can reach outside it.
    nonisolated static func pointerHolds(held: Bool, inside: Bool, moved: Bool, tracking: Bool = false) -> Bool {
        (held && tracking) || (inside && (held || moved))
    }

    private func tick() {
        checkPointer()
        guard !model.hovering, !model.kept, let c = model.countdown else { return }
        if c.left() <= 0 {
            // A covered brief (hideBriefDetails) never revealed wasn't seen, whatever the pointer did.
            let unseen = touched && model.content.reveal == nil ? nil : onUnseen
            dismiss()
            unseen?()
        }
    }

    private func keep() {
        model.kept = true
        touched = true
        timer?.invalidate(); timer = nil
    }

    @objc func dismiss() {
        timer?.invalidate(); timer = nil
        onUnseen = nil   // closed: by the owner, by the app, or by the countdown (which took it first)
        process?.terminate(); process = nil
        orderOut(nil)
        Self.open.removeAll { $0 === self }
        Self.layout()
    }

    /// Newest at the top-right, older ones below it, all under the recording badge when it shows.
    /// A card that must be answered (no ×: Record this call?) goes first and is never pushed off the
    /// screen; the others that don't fit wait off screen until there is room.
    static func layout() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        RecordingBadge.place(on: screen)
        var top = vf.maxY - 10 - RecordingBadge.reserved
        let ordered = open.reversed().filter { !$0.model.closable } + open.reversed().filter { $0.model.closable }
        for p in ordered {
            p.fitScrollingBody(room: top - vf.minY - 8)   // 8: off the screen's bottom edge
            let h = p.frame.height
            if top - h < vf.minY, p.model.closable { p.orderOut(nil); continue }
            p.setFrameOrigin(NSPoint(x: vf.maxX - width - 12, y: top - h))
            if !p.isVisible { p.orderFrontRegardless() }
            top -= h + 8
        }
    }
}

/// Buttons work on the first click, without making the card (or the app) active.
private final class FirstClickHostingView: NSHostingView<CardView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class HoverView: NSVisualEffectView {
    /// The pointer moved on the card or left it.
    var onPointer: (() -> Void)?
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard area == nil else { return }   // .inVisibleRect: it follows the view's size by itself
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onPointer?() }
    override func mouseMoved(with event: NSEvent) { onPointer?() }
    override func mouseExited(with event: NSEvent) { onPointer?() }
}

