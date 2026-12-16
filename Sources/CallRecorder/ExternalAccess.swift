import Foundation
import CoreFoundation

enum ExternalAccess {
    private static func settings(in file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func isTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func approved(in file: URL = Config.fileURL) -> Bool {
        guard let settings = settings(in: file), settings["llmBackend"] == nil || settings["llmBackend"] as? String == "" else { return false }
        return settings["externalAccessApproved"].map(isTrue) ?? true
    }

    static func localModelConfigured(in file: URL = Config.fileURL) -> Bool {
        guard let settings = settings(in: file),
              settings["llmBackend"] as? String == "openai",
              isTrue(settings["directApiLocalOnly"]),
              let owner = settings["ownerName"] as? String, !owner.trimmingCharacters(in: .whitespaces).isEmpty,
              let model = settings["localModelID"] as? String, !model.trimmingCharacters(in: .whitespaces).isEmpty,
              let endpoint = settings["openaiBaseUrl"] as? String else { return false }
        return validLoopbackEndpoint(endpoint)
    }

    static func validLoopbackEndpoint(_ endpoint: String) -> Bool {
        guard endpoint.range(of: #"^http://(?:127\.0\.0\.1|\[::1\]):[0-9]{1,5}/v1$"#,
                             options: .regularExpression) != nil,
              let port = URLComponents(string: endpoint)?.port else { return false }
        return (1...65535).contains(port)
    }

    static func processingAllowed(in file: URL = Config.fileURL, deliveryOnly: Bool = false) -> Bool {
        if deliveryOnly {
            return approved(in: file) && settings(in: file)?["llmBackend"] as? String != "openai"
        }
        return approved(in: file) || localModelConfigured(in: file)
    }
}
