import Foundation

/// HTTP call settings. Non-secret fields persist in `UserDefaults`;
/// the token lives in the Keychain. Persistence is handled by `SettingsStore`.
struct HTTPSettings: Equatable {
    var isEnabled = false
    var useTLS = true
    /// `HOST[:port]/path`, without the scheme.
    var address: String = ""
    var token: String = ""
    var ignoreCertificate = false

    /// Enabled and filled in.
    var isActive: Bool {
        isEnabled && !address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var url: URL? {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: "\(useTLS ? "https" : "http")://\(trimmed)"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Moves a pasted `http://` / `https://` prefix from the address into `useTLS`.
    mutating func extractScheme() {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        for (prefix, tls) in [("https://", true), ("http://", false)]
        where trimmed.lowercased().hasPrefix(prefix) {
            address = String(trimmed.dropFirst(prefix.count))
            useTLS = tls
            return
        }
    }
}
