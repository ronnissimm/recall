import AppKit
import Testing
@testable import CallRecorder

@Test func dockPreferenceSelectsActivationPolicy() {
    #expect(DockPresence.policy(true) == .regular)
    #expect(DockPresence.policy(false) == .accessory)
}
