import PDFKit
import SwiftUI

import UniformTypeIdentifiers

struct LocalBriefsButton: View {
    @State private var selection: URL?

    var body: some View {
        Button("Open briefs…", systemImage: "book") {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.allowedContentTypes = [.json, .folder]
            panel.resolvesAliases = false
            panel.message = "Choose a local PDF folder or a trusted Meeting Prep JSON snapshot. Snapshot PDFs must be in its folder or a subfolder."
            if panel.runModal() == .OK { selection = panel.url }
        }
        .sheet(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let selection { BriefList(source: selection) }
        }
    }
}

private struct BriefList: View {
    let source: URL
    @Environment(\.dismiss) private var dismiss
    @State private var briefs: LocalBriefs?
    @State private var reading: LocalBriefs.Entry?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: source.lastPathComponent).font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if loading {
                ProgressView("Reading briefs…")
            } else if let briefs {
                if let date = briefs.snapshotAt {
                    Text("Meeting Prep snapshot from \(date.formatted())").foregroundStyle(.secondary)
                }
                if briefs.entries.isEmpty {
                    ContentUnavailableView("No available briefs", systemImage: "book.closed",
                        description: Text("Choose a local PDF folder or a snapshot with verified PDFs under its folder."))
                } else {
                    List(briefs.entries) { entry in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: entry.title).font(.headline)
                                if let start = entry.start {
                                    Text(verbatim: start.formatted() + " · " + entry.file.lastPathComponent)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Read") { reading = entry }
                        }
                    }
                    .sheet(item: $reading) { entry in
                        BriefReader(title: entry.title) { briefs.document(for: entry) }
                    }
                }
            } else {
                ContentUnavailableView("Cannot read briefs", systemImage: "doc.questionmark",
                    description: Text("Check the local folder or the Meeting Prep snapshot format."))
            }
        }
        .padding(20).frame(minWidth: 520, idealWidth: 650, minHeight: 320, idealHeight: 480)
        .task {
            let file = source
            briefs = await Task.detached { LocalBriefs(file) }.value
            loading = false
        }
    }
}

private struct BriefReader: View {
    let title: String
    let load: () -> PDFDocument?
    @Environment(\.dismiss) private var dismiss
    @State private var viewer: SnapshotPDFView?
    @State private var page = 1

    private let green = Color(red: 20/255, green: 105/255, blue: 94/255)
    private let ivory = Color(red: 250/255, green: 249/255, blue: 244/255)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Meeting brief").font(.headline).foregroundStyle(green)
                    Text(verbatim: title).font(.system(size: 24, weight: .semibold, design: .serif)).lineLimit(2)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            if let viewer, let document = viewer.document {
                DocumentView(viewer: viewer)
                    .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: viewer)) { _ in
                        if let current = viewer.currentPage { page = document.index(for: current) + 1 }
                    }
            } else {
                ContentUnavailableView("Cannot display this brief", systemImage: "doc.questionmark",
                                       description: Text("Check the file is a readable, unlocked PDF and still available."))
            }
            Divider()
            HStack {
                if let viewer, let document = viewer.document {
                    Button("Previous page", systemImage: "chevron.left") { viewer.goToPreviousPage(nil) }
                        .labelStyle(.iconOnly).disabled(page <= 1)
                    Text("Page \(page) of \(document.pageCount)").monospacedDigit()
                    Button("Next page", systemImage: "chevron.right") { viewer.goToNextPage(nil) }
                        .labelStyle(.iconOnly).disabled(page >= document.pageCount)
                }
                Spacer()
            }
            .padding(16)
        }
        .frame(minWidth: 540, idealWidth: 780, minHeight: 400, idealHeight: 760)
        .background(ivory)
        .preferredColorScheme(.light)
        .onAppear {
            guard let document = load() else { return }
            let viewer = SnapshotPDFView()
            viewer.backgroundColor = NSColor(ivory)
            viewer.autoScales = true
            viewer.displayMode = .singlePageContinuous
            viewer.document = document
            self.viewer = viewer
        }
    }
}

private struct DocumentView: NSViewRepresentable {
    let viewer: PDFView
    func makeNSView(context: Context) -> PDFView { viewer }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

private final class SnapshotPDFView: PDFView {
    override func perform(_ action: PDFAction) {
        // Only follow destinations inside this document.
        if action is PDFActionGoTo { super.perform(action) }
    }
}
