import AppKit
import OSLog
import ServiceManagement
import SwiftUI

private let log = Logger(subsystem: "at.teibler.OnAir", category: "monitor")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var enabledItem: NSMenuItem!
    private var configWindow: NSWindow?

    private let monitor = DeviceStateMonitor()
    private let publisher = MQTTPublisher()
    private let httpPublisher = HTTPPublisher()
    private let settingsModel = SettingsModel(AppSettings())
    private var lastConnectedMQTT: MQTTSettings?
    private var lastConfiguredHTTP: HTTPSettings?
    /// App event ("start") to publish once the MQTT connection opens.
    private var pendingAppEvent: String?

    private var settings: AppSettings { settingsModel.settings }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Loaded here (not in a stored-property initializer) so Keychain /
        // SMAppService calls never run before the app is up.
        settingsModel.settings = SettingsStore.load()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.delegate = self
        enabledItem = menu.addItem(withTitle: "", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        menu.addItem(.separator())
        let configItem = menu.addItem(withTitle: "Configure…", action: #selector(openConfig), keyEquivalent: ",")
        configItem.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OnAir", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        monitor.onChange = { [weak self] old, new in
            guard let self else { return }
            if old.camera != new.camera, self.settings.cameraTrigger {
                self.publisher.publish(camera: new.camera)
                self.httpPublisher.publish(camera: new.camera)
            }
            if old.microphone != new.microphone, self.settings.micTrigger {
                self.publisher.publish(mic: new.microphone)
                self.httpPublisher.publish(mic: new.microphone)
            }
            self.updateStatusIcon()
            log.notice("camera=\(new.camera, privacy: .public) mic=\(new.microphone, privacy: .public)")
        }

        publisher.onConnectionChange = { [weak self] connected in
            guard let self else { return }
            if connected {
                if let event = self.pendingAppEvent {
                    self.publisher.publish(app: event)
                    self.pendingAppEvent = nil
                }
                // Refresh the retained topic so it reflects reality after a restart.
                if self.settings.cameraTrigger { self.publisher.publish(camera: self.monitor.state.camera) }
                if self.settings.micTrigger { self.publisher.publish(mic: self.monitor.state.microphone) }
            }
            self.updateStatusIcon()
        }

        httpPublisher.onReachabilityChange = { [weak self] in self?.updateStatusIcon() }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil
        )

        monitor.setPollInterval(settings.pollInterval)
        monitor.start()
        pendingAppEvent = "start"
        connectMQTT()
        configureHTTP(appEvent: "start")
        updateStatusIcon()
    }

    @objc private func systemDidWake() {
        httpPublisher.publish(app: "start")
        guard settings.mqtt.isActive else { return }
        if publisher.isConnected {
            publisher.publish(app: "start")
        } else {
            pendingAppEvent = "start"
        }
    }

    // MARK: - Status item

    @objc private func toggleEnabled() {
        if monitor.isEnabled {
            publisher.publish(app: "off")
            httpPublisher.publish(app: "off")
            monitor.stop()
        } else {
            publisher.publish(app: "on")
            httpPublisher.publish(app: "on")
            monitor.start()
        }
        updateStatusIcon()
    }

    // MARK: - MQTT

    private func connectMQTT() {
        lastConnectedMQTT = settings.mqtt
        guard settings.mqtt.isActive else {
            log.notice("MQTT disabled or not configured — skipping connect")
            return
        }
        publisher.connect(settings.mqtt)
    }

    private func reconnectMQTT() {
        guard settings.mqtt != lastConnectedMQTT else { return }
        publisher.disconnect()
        connectMQTT()
        updateStatusIcon()
    }

    // MARK: - HTTP

    /// Applies the HTTP settings if they changed, then sends the current state.
    private func configureHTTP(appEvent: String? = nil) {
        guard settings.http != lastConfiguredHTTP else { return }
        lastConfiguredHTTP = settings.http
        httpPublisher.configure(settings.http)
        if let appEvent { httpPublisher.publish(app: appEvent) }
        if settings.cameraTrigger { httpPublisher.publish(camera: monitor.state.camera) }
        if settings.micTrigger { httpPublisher.publish(mic: monitor.state.microphone) }
    }

    // MARK: - Reachability

    private var mqttUnreachable: Bool { settings.mqtt.isActive && !publisher.isConnected }
    private var httpUnreachable: Bool { settings.http.isActive && !httpPublisher.isReachable }

    /// True when at least one channel is active and none of the active ones works.
    private var allChannelsUnreachable: Bool {
        (mqttUnreachable || httpUnreachable)
            && (mqttUnreachable || !settings.mqtt.isActive)
            && (httpUnreachable || !settings.http.isActive)
    }

    // MARK: - Settings

    /// Applies the current settings model. Called when the config window closes.
    private func applySettings() {
        SettingsStore.save(settings)
        monitor.setPollInterval(settings.pollInterval)
        applyLaunchAtLogin(settings.launchAtLogin)
        reconnectMQTT()
        configureHTTP()
        updateStatusIcon()
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled, service.status != .enabled {
                try service.register()
            } else if !enabled, service.status == .enabled {
                try service.unregister()
            }
        } catch {
            log.error("launch-at-login \(enabled, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            settingsModel.settings.launchAtLogin = service.status == .enabled
        }
    }

    // MARK: - Status icon

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let cameraActive = settings.cameraTrigger && monitor.state.camera
        let micActive = settings.micTrigger && monitor.state.microphone

        let symbol: String
        var tooltip: String
        var tint: NSColor?

        if !monitor.isEnabled {
            symbol = "dot.radiowaves.left.and.right"
            tooltip = "OnAir — paused"
        } else if allChannelsUnreachable {
            symbol = "antenna.radiowaves.left.and.right.slash"
            tooltip = "OnAir"
        } else if cameraActive {
            symbol = "video.fill"
            tooltip = micActive ? "OnAir — camera + mic active" : "OnAir — camera active"
            tint = .systemRed
        } else if micActive {
            symbol = "mic.fill"
            tooltip = "OnAir — mic active"
            tint = .systemRed
        } else {
            symbol = "dot.radiowaves.left.and.right"
            tooltip = "OnAir — idle"
        }
        if monitor.isEnabled {
            if mqttUnreachable { tooltip += " — MQTT unreachable" }
            if httpUnreachable { tooltip += " — HTTP unreachable" }
        }

        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.appearsDisabled = !monitor.isEnabled
        button.contentTintColor = tint
        button.toolTip = tooltip

        enabledItem.title = monitor.isEnabled ? "Enabled" : "Disabled"
        enabledItem.state = monitor.isEnabled ? .on : .off
    }

    // MARK: - Config window

    @objc private func openConfig() {
        let window: NSWindow
        if let existing = configWindow {
            window = existing
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 780),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "OnAir"
            window.isReleasedWhenClosed = false
            window.center()
            configWindow = window
        }

        let view = ConfigView(
            model: settingsModel,
            onClose: { [weak self] in self?.configWindow?.close() }
        )
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: view)

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    /// Opening the menu retries right away when nothing is reachable.
    func menuWillOpen(_ menu: NSMenu) {
        guard allChannelsUnreachable else { return }
        if mqttUnreachable { connectMQTT() }
        httpPublisher.flush()
        updateStatusIcon()
    }
}

extension AppDelegate: NSWindowDelegate {
    @objc func windowWillClose(_ notification: Notification) {
        applySettings()
    }
}
