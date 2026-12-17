import Foundation

@testable import Confidence

final class TelemetryUploaderMock: TelemetryUploader, @unchecked Sendable {
    private let lock = NSLock()
    private var _uploads: [MonitoringJSON] = []
    var uploads: [MonitoringJSON] { lock.withLock { _uploads } }
    func upload(monitoring: MonitoringJSON) { lock.withLock { _uploads.append(monitoring) } }
}
