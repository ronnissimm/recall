import SwiftUI
import WebKit

struct ProfileViewerButton: View {
    @State private var reviewing = false

    var body: some View {
        Button("LinkedIn profile…") { reviewing = true }
            .sheet(isPresented: $reviewing) { ProfileReview() }
    }
}

private struct ProfileReview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var notes = ""
    @State private var viewing: LinkedInTarget?
    @State private var review: LinkedInDetails?
    @State private var exporting = false
    @State private var status = ""

    var body: some View {
        let target = LinkedInTarget(address)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(review == nil ? "LinkedIn profile" : "Review your export").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let review {
                Text("Check the profile address and remove any private details before saving.")
                ScrollView {
                    Text(verbatim: review.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("Edit") { self.review = nil; status = "" }
                    Spacer()
                    Button("Save text file…") { exporting = true }.buttonStyle(.borderedProminent)
                }
                if !status.isEmpty { Text(status) }
            } else {
                HStack {
                    TextField("https://www.linkedin.com/in/profile-name", text: $address)
                        .textFieldStyle(.roundedBorder)
                    Button("View profile") { viewing = target }.disabled(target == nil)
                }
                if !address.isEmpty && target == nil {
                    Text("Paste an HTTPS LinkedIn member address containing /in/ and a profile name.")
                        .foregroundStyle(.orange)
                }
                Note("View profile contacts LinkedIn and may register a visit. You can also work offline by pasting your own notes below.")
                Text("Profile notes").font(.headline)
                TextEditor(text: $notes)
                    .accessibilityLabel("Profile notes")
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.4)))
                HStack {
                    Note("Closing this sheet discards your draft.")
                    Spacer()
                    Button("Review export…") { review = LinkedInDetails(target: target, notes: notes) }
                        .disabled(target == nil || notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20).frame(width: 560, height: 440)
        .sheet(item: $viewing) { ProfileBrowser(target: $0) }
        .fileExporter(isPresented: $exporting, document: review, contentType: .plainText,
                      defaultFilename: "Profile notes.txt") { result in
            switch result {
            case .success: status = "Saved the reviewed text."
            case .failure: status = "Could not save the file. Try another location."
            }
        }
    }
}

private struct ProfileBrowser: View {
    let target: LinkedInTarget
    @Environment(\.dismiss) private var dismiss
    @State private var unavailable = false
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: target.id.absoluteString).lineLimit(1).truncationMode(.middle)
                if loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Back to notes") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Note("Only this public profile can open here. If LinkedIn requires sign-in, paste your notes from your own browser.")
            if unavailable {
                Text("The page or link could not open here.").foregroundStyle(.secondary)
            }
            ProfileFrame(target: target, loading: $loading, unavailable: $unavailable)
        }.padding(16).frame(minWidth: 640, idealWidth: 900, minHeight: 420, idealHeight: 620)
    }
}

private struct ProfileFrame: NSViewRepresentable {
    let target: LinkedInTarget
    @Binding var loading: Bool
    @Binding var unavailable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        view.load(URLRequest(url: target.id))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let frame: ProfileFrame
        init(_ frame: ProfileFrame) { self.frame = frame }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame == true, action.request.httpMethod == "GET",
                  !action.shouldPerformDownload, frame.target.allows(action.request.url) else {
                if action.targetFrame?.isMainFrame != false { failed() }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard response.isForMainFrame, response.canShowMIMEType,
                  let http = response.response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode), http.mimeType == "text/html",
                  frame.target.allows(http.url) else {
                if response.isForMainFrame { failed() }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            frame.loading = false
        }

        private func failed() {
            frame.loading = false
            frame.unavailable = true
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed()
        }
    }
}
