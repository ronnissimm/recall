import AppKit
import SwiftUI

enum StudioPalette {
    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.08, green: 0.11, blue: 0.14) : Color(red: 0.98, green: 0.97, blue: 0.95)
    }
    static func surface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.13, green: 0.17, blue: 0.20) : Color(red: 1, green: 0.995, blue: 0.98)
    }
    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.96, green: 0.96, blue: 0.94) : Color(red: 0.12, green: 0.17, blue: 0.20)
    }
    static func coral(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 1, green: 0.67, blue: 0.60) : Color(red: 0.62, green: 0.27, blue: 0.23)
    }
    static func sage(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.58, green: 0.78, blue: 0.65) : Color(red: 0.20, green: 0.42, blue: 0.31)
    }
    static func lavender(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.72, green: 0.64, blue: 0.88) : Color(red: 0.40, green: 0.32, blue: 0.58)
    }
}

/// A row of the window's sidebar: Home, or one part of Settings.
enum SidebarItem: Hashable {
    case home, meetings, people
    case settings(SettingsSection)
}

struct MainView: View {
    @ObservedObject var model: MainModel
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var workspace = WorkspaceModel()

    var body: some View {
        Group {
            if model.firstRun {
                FirstRunView(model: model)
            } else {
                NavigationSplitView {
                    // Home, then the four parts of Settings, each its own row (not tabs on the page).
                    List(selection: Binding<SidebarItem?>(
                        get: { model.page == .meetings ? .meetings : model.page == .people ? .people : model.page == .home ? .home : .settings(model.settingsSection) },
                        set: { item in
                            switch item {
                            case .home: model.page = .home
                            case .meetings: model.page = .meetings
                            case .people: model.page = .people
                            case .settings(let s): model.settingsSection = s; model.page = .settings
                            case nil: break
                            }
                        })) {
                        Label("Home", systemImage: "house").tag(SidebarItem.home)
                        Label("Meetings", systemImage: "calendar").tag(SidebarItem.meetings)
                        Label("People", systemImage: "person.2").tag(SidebarItem.people)
                        Section {
                            ForEach(SettingsSection.allCases) { s in
                                Label(s.title, systemImage: s.icon)
                                    .badge(s == .ai ? model.unseenNotes.count : 0)
                                    .tag(SidebarItem.settings(s))
                            }
                        } header: {
                            HStack(spacing: 4) {
                                Text("Settings")
                                if model.hasFailures {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                        .help("Something needs fixing: it's at the top of every part of Settings")
                                }
                            }
                        }
                    }
                    .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 220)
                    .toolbar(removing: .sidebarToggle)
                } detail: {
                    Group {
                        switch model.page {
                        case .meetings: MeetingsPage(main: model, workspace: workspace)
                        case .people: PeoplePage(main: model, workspace: workspace)
                        case .home, .settings:
                            ScrollView {
                                Group {
                                    if model.page == .home { HomeView(model: model) }
                                    else { SettingsPage(model: model) }
                                }
                                .frame(maxWidth: 640, alignment: .leading)
                                .padding(24)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .background(StudioPalette.canvas(colorScheme))
                }
                .onChange(of: model.page) { _, page in
                    if page == .settings && model.checkIsStale && !model.checking { model.runCheck() }
                }
                .sheet(isPresented: $model.whatsNewOpen) { WhatsNewSheet(model: model) }
                .sheet(isPresented: $model.suggestOpen) { SuggestSheet(model: model) }
            }
        }
        // On the window, so Change type… from a card works on any page (also during the first run).
        .sheet(item: $model.refileAsk) { _ in RefileSheet(model: model) }
        .tint(StudioPalette.coral(colorScheme))
    }
}

/// "What's new", over the window: once after an update, and from Settings → AI and updates.
struct WhatsNewSheet: View {
    @ObservedObject var model: MainModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView { WhatsNewView(model: model).frame(maxWidth: .infinity, alignment: .leading).padding(24) }
            Divider()
            HStack {
                Spacer()
                Button("Done") { model.whatsNewOpen = false }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 520)
        .onAppear { model.openedWhatsNew() }
        .onDisappear { model.highlightedNotes = [] }
    }
}

/// A rounded box, like the system's grouped settings.
struct Card<Content: View>: View {
    var tint: Color? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(tint?.opacity(0.12) ?? Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
    }
}

/// One line of grey text that can wrap: the explanation under a title.
struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
