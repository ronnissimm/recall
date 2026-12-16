import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let mediaPolicyChanged = Notification.Name("CallRecorder.mediaPolicyChanged")
}

enum MediaLockState {
    case disabled, pending, exempt, sealed

    init(_ dir: URL) {
        if MediaPolicy.sealed(dir) { self = .sealed }
        else if !MediaPolicy.enabled { self = .disabled }
        else { self = MediaPolicy.exempt(dir) ? .exempt : .pending }
    }

    var symbol: String {
        switch self {
        case .disabled: return ""
        case .pending: return "lock"
        case .exempt: return "lock.open"
        case .sealed: return "lock.fill"
        }
    }

    var action: String {
        switch self {
        case .disabled: return ""
        case .pending: return "Keep this call’s media unencrypted"
        case .exempt: return "Enable automatic encryption for this call"
        case .sealed: return "This call’s media is encrypted"
        }
    }

    var help: String {
        switch self {
        case .pending: return "Automatic encryption is on. Click to keep this call’s media unencrypted."
        case .exempt: return "This call’s media will stay unencrypted. Click to enable automatic encryption."
        default: return action
        }
    }

    @MainActor func toggle(_ dir: URL) {
        defer { NotificationCenter.default.post(name: .mediaPolicyChanged, object: nil) }
        guard self == .pending || self == .exempt, self == MediaLockState(dir) else { return }
        do {
            try MediaPolicy.toggle(dir)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t change automatic encryption for this call"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

final class MediaLockUpdates: ObservableObject {
    static let shared = MediaLockUpdates()
    let objectWillChange = NotificationCenter.default.publisher(for: .mediaPolicyChanged).map { _ in () }
}

struct MediaLockButton: View {
    let dir: URL
    @ObservedObject private var updates = MediaLockUpdates.shared

    init(dir: URL) { self.dir = dir }

    var body: some View {
        let state = MediaLockState(dir)
        Group {
            switch state {
            case .disabled: EmptyView()
            case .sealed:
                Image(systemName: state.symbol).accessibilityLabel(state.action)
            case .pending, .exempt:
                Button { state.toggle(dir) } label: {
                    Image(systemName: state.symbol).frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(state.action)
            }
        }
        .help(state.help)
    }
}
