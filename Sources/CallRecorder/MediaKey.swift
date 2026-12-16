import Security
import SwiftUI

enum MediaKey {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Call Recorder local media encryption v1",
         kSecAttrAccount as String: "Local recordings",
         kSecAttrSynchronizable as String: false]
    }

    static func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let bytes = item as? Data, let password = String(data: bytes, encoding: .utf8),
              CallArchive.validPassphrase(password) else { throw CallArchive.Failure.passphrase }
        return password
    }

    static func save(_ password: String) throws {
        guard CallArchive.validPassphrase(password) else { throw CallArchive.Failure.passphrase }
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem,
              try CallArchive.passphrasesMatch(password, read()) else { throw CallArchive.Failure.passphrase }
    }
}

struct MediaEncryptionSettings: View {
    @State private var enabled = MediaPolicy.enabled
    @State private var configuring = false
    @State private var password = ""
    @State private var confirmation = ""
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Encrypt recordings after 24 hours", isOn: Binding(get: { enabled }, set: { on in
                if on { configuring = true }
                else { change(false) }
            }))
            Text("Includes existing calls. The app replaces verified audio and video with an encrypted disk image. Notes and transcripts stay searchable. Use the REC lock or Home to keep a meeting unencrypted. Automatic video deletion pauses while this is on.")
                .font(.callout).foregroundStyle(.secondary)
            if configuring {
                Text("Save a recovery copy separately. Your login Keychain will remember this passphrase on this Mac. If you enabled this before, enter the original passphrase.")
                SecureField("At least 16 non-space characters, 8 different", text: $password)
                SecureField("Repeat passphrase", text: $confirmation)
                HStack {
                    Button("Cancel") { clear() }
                    Button("Save in Keychain and enable") { change(true) }
                        .disabled(!CallArchive.validPassphrase(password) || !CallArchive.passphrasesMatch(password, confirmation))
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
        }
    }

    private func clear() {
        configuring = false
        password = ""
        confirmation = ""
        error = ""
    }

    private func change(_ on: Bool) {
        do {
            if on { try MediaKey.save(password) }
            try MediaPolicy.setEnabled(on)
            enabled = on
            clear()
        } catch {
            self.error = "Could not change encryption. Check the original passphrase and Keychain access."
        }
    }
}
