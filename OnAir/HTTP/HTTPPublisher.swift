import Foundation
import OSLog

private let log = Logger(subsystem: "at.teibler.OnAir", category: "http")

/// Sends camera / mic / app events as JSON via HTTP POST.
///
/// Events are sent one at a time. After a failure the newest unsent event per
/// key is kept and retried, after the other waiting ones, until the server
/// accepts it.
@MainActor
final class HTTPPublisher {
    /// Called when `isReachable` changes.
    var onReachabilityChange: (() -> Void)?
    /// Result of the last request; `true` until a request fails.
    private(set) var isReachable = true

    private struct Event {
        let key: String
        let value: String
        let timestamp = Int(Date().timeIntervalSince1970)
    }

    private static let retryDelay: Duration = .seconds(10)

    private var url: URL?
    private var token = ""
    private var session: URLSession?
    private var queue: [Event] = []
    private var sendTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    /// Applies new settings, dropping any unsent events.
    func configure(_ settings: HTTPSettings) {
        stop()
        guard settings.isActive else { return }
        guard let url = settings.url else {
            log.error("invalid HTTP address: \(settings.address, privacy: .public)")
            setReachable(false)
            return
        }

        self.url = url
        token = settings.token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        session = URLSession(
            configuration: config,
            delegate: SessionDelegate(trustedHost: settings.ignoreCertificate ? url.host : nil),
            delegateQueue: nil
        )
    }

    func publish(camera isOn: Bool) { publish("camera", isOn ? "on" : "off") }
    func publish(mic isOn: Bool) { publish("mic", isOn ? "on" : "off") }
    /// App lifecycle event: "start" (launch / wake), "on" / "off" (master toggle).
    func publish(app event: String) { publish("app", event) }

    /// Sends queued events now instead of waiting for the next retry.
    func flush() {
        retryTask?.cancel()
        retryTask = nil
        guard sendTask == nil, !queue.isEmpty else { return }
        sendTask = Task { await sendQueue() }
    }

    private func stop() {
        sendTask?.cancel()
        sendTask = nil
        retryTask?.cancel()
        retryTask = nil
        session?.invalidateAndCancel()
        session = nil
        queue = []
        setReachable(true)
    }

    private func publish(_ key: String, _ value: String) {
        guard session != nil else { return }
        queue.removeAll { $0.key == key }
        queue.append(Event(key: key, value: value))
        flush()
    }

    private func sendQueue() async {
        while !queue.isEmpty {
            let event = queue.removeFirst()
            let succeeded = await post(event)
            // Cancelled means `stop()` ran and already reset all state.
            guard !Task.isCancelled else { return }
            setReachable(succeeded)
            if !succeeded {
                if !queue.contains(where: { $0.key == event.key }) {
                    // To the back, so one failing event can't hold up the others.
                    queue.append(event)
                }
                scheduleRetry()
                break
            }
        }
        sendTask = nil
    }

    private func scheduleRetry() {
        retryTask = Task {
            try? await Task.sleep(for: Self.retryDelay)
            guard !Task.isCancelled else { return }
            flush()
        }
    }

    private func post(_ event: Event) async -> Bool {
        guard let url, let session else { return false }
        var body: [String: Any] = [event.key: event.value, "timestamp": event.timestamp]
        if !token.isEmpty { body["token"] = token }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            log.notice("posted \(event.key, privacy: .public)=\(event.value, privacy: .public) status=\(status, privacy: .public)")
            return (200..<300).contains(status)
        } catch {
            log.error("post failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func setReachable(_ value: Bool) {
        guard value != isReachable else { return }
        isReachable = value
        onReachabilityChange?()
    }
}

private final class SessionDelegate: NSObject, URLSessionTaskDelegate {
    /// Host whose certificate is accepted without validation; `nil` validates normally.
    private let trustedHost: String?

    init(trustedHost: String?) {
        self.trustedHost = trustedHost
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trustedHost, space.host.lowercased() == trustedHost.lowercased(),
              let trust = space.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    /// Redirects are refused so the token is only ever sent to the configured URL.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
