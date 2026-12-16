import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct CallTranscript {
    struct Slide {
        let time: Int
        let caption: String
        let jpeg: Data
    }

    let text: String
    let slides: [Slide]

    static var screenshotsEnabled: Bool {
        guard let keys = Config.peekKeys(), keys["keyFrames"] as? Bool != false else { return false }
        let local = keys["llmBackend"] as? String == "openai" && !(keys["localModel"] as? String ?? "").isEmpty
        return !local || keys["localVision"] as? Bool == true
    }

    private static func regular(_ url: URL) -> Bool {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .linkCountKey])
        else { return false }
        return values.isRegularFile == true && values.linkCount == 1
    }

    static func available(in folder: URL) -> Bool {
        regular(folder.appendingPathComponent("transcript.md"))
    }

    init?(_ folder: URL, screenshots: Bool = screenshotsEnabled) {
        guard Self.available(in: folder),
              let body = try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        text = body
        slides = screenshots ? Self.selected(in: folder) : []
    }

    // Match keyframes.py's selection. Never enumerate raw video frames or display unselected stills.
    private static func selected(in folder: URL) -> [Slide] {
        for manifest in ["keyframes.json", "analysis/keyframes.json"] {
            let url = folder.appendingPathComponent(manifest)
            guard regular(url), let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            let rows = json as? [Any] ?? (json as? [String: Any])?["frames"] as? [Any] ?? []
            var selected: [Int: (String, String)] = [:]
            for case let row as [String: Any] in rows.prefix(50) {
                guard let name = row["frame"] as? String,
                      name.wholeMatch(of: #/(?:[0-9]{1,2}-)?[0-5][0-9]-[0-5][0-9]\.jpg/#) != nil else { continue }
                let stamp = name.dropLast(4)
                let time = stamp.split(separator: "-").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
                let caption = row["caption"] as? String ?? ""
                let label = stamp.replacingOccurrences(of: "-", with: ":") + "  " + caption
                if selected[time] == nil { selected[time] = (name, label) }
            }
            return selected.keys.sorted().prefix(20).compactMap { time in
                guard let (name, caption) = selected[time] else { return nil }
                for directory in ["keyframes", "frames"] {
                    let file = folder.appendingPathComponent(directory).appendingPathComponent(name)
                    if regular(file), let jpeg = picture(file) {
                        return Slide(time: time, caption: caption, jpeg: jpeg)
                    }
                }
                return nil
            }
        }
        return []
    }

    // Only embed decoded pixels. A renamed file or metadata appended to a JPEG must stay private.
    private static func picture(_ url: URL) -> Data? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1920,
                                       kCGImageSourceCreateThumbnailWithTransform: true]
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

private struct TranscriptContents: View {
    let transcript: CallTranscript

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !transcript.slides.isEmpty {
                Text("On screen").font(.headline)
                ForEach(transcript.slides, id: \.time) { slide in
                    if let image = NSImage(data: slide.jpeg) {
                        Image(nsImage: image).resizable().scaledToFit().accessibilityLabel(slide.caption)
                        Text(verbatim: slide.caption).textSelection(.enabled)
                    }
                }
            }
            Text("Full transcript").font(.headline)
            Text(verbatim: transcript.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TranscriptButton: View {
    let call: CallItem
    @State private var showing = false
    @State private var transcript: CallTranscript?
    @State private var failed = false

    var body: some View {
        Button("Transcript") { showing = true }.controlSize(.small)
            .sheet(isPresented: $showing, onDismiss: { transcript = nil; failed = false }) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(verbatim: call.title).font(.title2.bold()).lineLimit(2)
                        Spacer()
                        if let note = call.note {
                            Button("Open note") { NSWorkspace.shared.open(note) }
                        }
                        Button("Done") { showing = false }.keyboardShortcut(.cancelAction)
                    }
                    Divider()
                    if let transcript {
                        ScrollView { TranscriptContents(transcript: transcript) }
                    } else if failed {
                        Text("The transcript is empty or unavailable in this call’s folder.")
                    } else {
                        ProgressView("Opening transcript…")
                    }
                    Spacer(minLength: 0)
                }
                .padding(24).frame(minWidth: 560, idealWidth: 820, minHeight: 420, idealHeight: 650)
                .task {
                    let folder = call.id
                    let result = await Task.detached { CallTranscript(folder) }.value
                    guard !Task.isCancelled else { return }
                    transcript = result
                    failed = result == nil
                }
            }
    }
}
