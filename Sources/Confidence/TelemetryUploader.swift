import Foundation

protocol TelemetryUploader {
    func upload(monitoring: MonitoringJSON)
}

/// Fire-and-forget, at-most-once upload to `/v1/telemetry:upload`. Failures are logged and dropped.
final class RemoteTelemetryUploader: TelemetryUploader {
    private struct UploadRequest: Encodable {
        let clientSecret: String
        let monitoring: MonitoringJSON
    }

    private let url: URL?
    private let clientSecret: String
    private let session: URLSession
    private let timeout: Double
    private let debugLogger: DebugLogger?
    // Encoding up to 256KB of JSON must not run on the caller's (possibly main) thread
    private let queue = DispatchQueue(label: "com.confidence.telemetry.upload", qos: .utility)

    init(options: ConfidenceClientOptions, session: URLSession = .shared, debugLogger: DebugLogger? = nil) {
        self.url = URL(string: BaseUrlMapper.telemetryUploadUrl(options: options))
        self.clientSecret = options.credentials.getSecret()
        self.session = session
        self.timeout = options.timeoutIntervalForRequest
        self.debugLogger = debugLogger
    }

    func upload(monitoring: MonitoringJSON) {
        queue.async { [self] in send(monitoring: monitoring) }
    }

    private func send(monitoring: MonitoringJSON) {
        guard let url,
            let body = try? JSONEncoder().encode(UploadRequest(clientSecret: clientSecret, monitoring: monitoring))
        else { return }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let task = session.dataTask(with: request) { [debugLogger] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil || !(200..<300).contains(status) {
                debugLogger?.logMessage(
                    message: "Telemetry upload failed: \(error.map { "\($0)" } ?? "status \(status)")",
                    isWarning: false
                )
            }
        }
        task.resume()
    }
}
