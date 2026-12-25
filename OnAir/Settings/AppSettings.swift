import Foundation
import Observation
import ServiceManagement

/// All user-configurable settings.
struct AppSettings: Equatable {
    var mqtt = MQTTSettings()
    var http = HTTPSettings()
    var cameraTrigger = true
    var micTrigger = true
    var pollInterval: Double = 3
    var launchAtLogin = false
}

/// Shared, observable settings state edited by `ConfigView` and read back by
/// `AppDelegate` when the window closes.
@MainActor
@Observable
final class SettingsModel {
    var settings: AppSettings

    init(_ settings: AppSettings) {
        self.settings = settings
    }
}

enum SettingsStore {
    private static let mqttEnabledKey = "mqtt.enabled"
    private static let urlKey = "mqtt.url"
    private static let usernameKey = "mqtt.username"
    private static let topicKey = "mqtt.topic"
    private static let passwordAccount = "mqtt.password"
    /// Plaintext fallback used only when the Keychain write fails (ad-hoc dev builds).
    private static let passwordFallbackKey = "mqtt.password.fallback"
    private static let httpEnabledKey = "http.enabled"
    private static let httpTLSKey = "http.tls"
    private static let httpAddressKey = "http.address"
    private static let httpIgnoreCertificateKey = "http.ignoreCertificate"
    private static let tokenAccount = "http.token"
    private static let tokenFallbackKey = "http.token.fallback"
    private static let cameraKey = "trigger.camera"
    private static let micKey = "trigger.mic"
    private static let pollKey = "poll.interval"
    private static let launchKey = "launchAtLogin"

    static func load() -> AppSettings {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            mqttEnabledKey: true,
            httpTLSKey: true,
            cameraKey: true,
            micKey: true,
            pollKey: 3.0,
        ])
        return AppSettings(
            mqtt: MQTTSettings(
                isEnabled: defaults.bool(forKey: mqttEnabledKey),
                url: defaults.string(forKey: urlKey) ?? "",
                username: defaults.string(forKey: usernameKey) ?? "",
                topic: defaults.string(forKey: topicKey) ?? "",
                password: KeychainStore.get(passwordAccount)
                    ?? defaults.string(forKey: passwordFallbackKey) ?? ""
            ),
            http: HTTPSettings(
                isEnabled: defaults.bool(forKey: httpEnabledKey),
                useTLS: defaults.bool(forKey: httpTLSKey),
                address: defaults.string(forKey: httpAddressKey) ?? "",
                token: KeychainStore.get(tokenAccount)
                    ?? defaults.string(forKey: tokenFallbackKey) ?? "",
                ignoreCertificate: defaults.bool(forKey: httpIgnoreCertificateKey)
            ),
            cameraTrigger: defaults.bool(forKey: cameraKey),
            micTrigger: defaults.bool(forKey: micKey),
            pollInterval: max(1, defaults.double(forKey: pollKey)),
            launchAtLogin: SMAppService.mainApp.status == .enabled
        )
    }

    static func save(_ settings: AppSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.mqtt.isEnabled, forKey: mqttEnabledKey)
        defaults.set(settings.mqtt.url, forKey: urlKey)
        defaults.set(settings.mqtt.username, forKey: usernameKey)
        defaults.set(settings.mqtt.topic, forKey: topicKey)
        defaults.set(settings.http.isEnabled, forKey: httpEnabledKey)
        defaults.set(settings.http.useTLS, forKey: httpTLSKey)
        defaults.set(settings.http.address, forKey: httpAddressKey)
        defaults.set(settings.http.ignoreCertificate, forKey: httpIgnoreCertificateKey)
        defaults.set(settings.cameraTrigger, forKey: cameraKey)
        defaults.set(settings.micTrigger, forKey: micKey)
        defaults.set(settings.pollInterval, forKey: pollKey)
        defaults.set(settings.launchAtLogin, forKey: launchKey)
        saveSecret(settings.mqtt.password, account: passwordAccount, fallbackKey: passwordFallbackKey)
        saveSecret(settings.http.token, account: tokenAccount, fallbackKey: tokenFallbackKey)
    }

    private static func saveSecret(_ secret: String, account: String, fallbackKey: String) {
        let defaults = UserDefaults.standard
        guard !secret.isEmpty else {
            KeychainStore.delete(account)
            defaults.removeObject(forKey: fallbackKey)
            return
        }
        if KeychainStore.set(secret, for: account) {
            defaults.removeObject(forKey: fallbackKey)
        } else {
            defaults.set(secret, forKey: fallbackKey)
        }
    }
}
