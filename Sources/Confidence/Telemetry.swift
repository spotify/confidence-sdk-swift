import Foundation

class Telemetry: @unchecked Sendable {
    let sdkId: String
    private var _library: Library
    let libraryVersion: String
    let platform: Platform = .swift
    private let debugLogger: DebugLogger?

    private let lock = NSLock()
    private var pendingTraces: [(trace: TraceJSON, size: Int)] = []
    private var bufferedBytes = 0
    // nil means telemetry is disabled: nothing is collected
    private let uploader: TelemetryUploader?

    init(
        sdkId: String,
        library: Library,
        libraryVersion: String,
        debugLogger: DebugLogger? = nil,
        uploader: TelemetryUploader? = nil
    ) {
        self.sdkId = sdkId
        self._library = library
        self.libraryVersion = libraryVersion
        self.debugLogger = debugLogger
        self.uploader = uploader
    }

    enum Platform: Int {
        case swift = 3
    }

    enum Library: Int {
        case confidence = 1
        case openFeature = 2
    }

    enum TraceId: Int {
        case resolveLatency = 1
        case flagEvaluation = 3
    }

    enum RequestStatus: Int, CustomStringConvertible {
        case unspecified = 0
        case success = 1
        case error = 2
        case timeout = 3

        var description: String {
            switch self {
            case .unspecified: return "UNSPECIFIED"
            case .success: return "SUCCESS"
            case .error: return "ERROR"
            case .timeout: return "TIMEOUT"
            }
        }
    }

    enum EvaluationReason: Int, CustomStringConvertible {
        case unspecified = 0
        case targetingMatch = 1
        case `default` = 2
        case stale = 3
        case disabled = 4
        case cached = 5
        case `static` = 6
        case split = 7
        case error = 8

        var description: String {
            switch self {
            case .unspecified: return "UNSPECIFIED"
            case .targetingMatch: return "TARGETING_MATCH"
            case .default: return "DEFAULT"
            case .stale: return "STALE"
            case .disabled: return "DISABLED"
            case .cached: return "CACHED"
            case .static: return "STATIC"
            case .split: return "SPLIT"
            case .error: return "ERROR"
            }
        }
    }

    enum EvaluationErrorCode: Int, CustomStringConvertible {
        case unspecified = 0
        case providerNotReady = 1
        case flagNotFound = 2
        case parseError = 3
        case typeMismatch = 4
        case targetingKeyMissing = 5
        case invalidContext = 6
        case providerFatal = 7
        case general = 8

        var description: String {
            switch self {
            case .unspecified: return "UNSPECIFIED"
            case .providerNotReady: return "PROVIDER_NOT_READY"
            case .flagNotFound: return "FLAG_NOT_FOUND"
            case .parseError: return "PARSE_ERROR"
            case .typeMismatch: return "TYPE_MISMATCH"
            case .targetingKeyMissing: return "TARGETING_KEY_MISSING"
            case .invalidContext: return "INVALID_CONTEXT"
            case .providerFatal: return "PROVIDER_FATAL"
            case .general: return "GENERAL"
            }
        }
    }

    static let maxBufferBytes = 256 * 1024

    var library: Library {
        get { lock.withLock { _library } }
        set { lock.withLock { _library = newValue } }
    }

    var sdk: Sdk {
        Sdk(id: sdkId, version: libraryVersion)
    }

    func trackEvaluation(reason: ResolveReason, errorCode: ErrorCode?) {
        let mapped = Self.mapEvaluationReason(reason: reason, errorCode: errorCode)
        append(TraceJSON(
            id: TraceId.flagEvaluation.rawValue,
            requestTrace: nil,
            evaluationTrace: .init(reason: mapped.reason.rawValue, errorCode: mapped.errorCode.rawValue)
        ))
    }

    func trackResolveLatency(durationMs: UInt64, status: RequestStatus) {
        append(TraceJSON(
            id: TraceId.resolveLatency.rawValue,
            requestTrace: .init(millisecondDuration: String(durationMs), status: status.rawValue),
            evaluationTrace: nil
        ))
    }

    /// Uploads buffered traces, if any. Fire-and-forget and at-most-once: failures are dropped, and callers
    /// (including `Confidence.stop()`) never wait for the upload. Called after each resolve and on every event
    /// flush, so evaluation traces recorded after the last resolve wait for the next trigger and are lost if
    /// the process is killed first.
    func flush() {
        guard let uploader else { return }
        let monitoring: MonitoringJSON? = lock.withLock {
            pendingTraces.isEmpty ? nil : snapshotAndClearLocked()
        }
        if let monitoring {
            uploader.upload(monitoring: monitoring)
        }
    }

    /// Returns the JSON-encoded Monitoring, including any accumulated traces (which are then cleared).
    func encodedMonitoringJSON() -> Data {
        let monitoring = lock.withLock { snapshotAndClearLocked() }
        return (try? JSONEncoder().encode(monitoring)) ?? Data()
    }

    private func append(_ trace: TraceJSON) {
        guard uploader != nil else { return }
        let size = trace.jsonSize + 1 // +1 for the array separator
        var toUpload: MonitoringJSON?
        lock.withLock {
            // Flush before the trace that would cross the cap
            if bufferedBytes + size > Self.maxBufferBytes, !pendingTraces.isEmpty {
                toUpload = snapshotAndClearLocked()
            }
            pendingTraces.append((trace, size))
            bufferedBytes += size
        }
        if let toUpload {
            uploader?.upload(monitoring: toUpload)
        }
    }

    private func snapshotAndClearLocked() -> MonitoringJSON {
        let traces = pendingTraces.map { $0.trace }
        pendingTraces.removeAll()
        bufferedBytes = 0
        return MonitoringJSON(
            libraryTraces: [.init(library: _library.rawValue, libraryVersion: libraryVersion, traces: traces)],
            platform: platform.rawValue
        )
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func mapEvaluationReason(
        reason: ResolveReason, errorCode: ErrorCode?
    ) -> (reason: EvaluationReason, errorCode: EvaluationErrorCode) {
        if let errorCode = errorCode {
            let mappedError: EvaluationErrorCode
            switch errorCode {
            case .flagNotFound:
                mappedError = .flagNotFound
            case .typeMismatch:
                mappedError = .typeMismatch
            case .parseError:
                mappedError = .parseError
            case .invalidContext:
                mappedError = .invalidContext
            case .providerNotReady:
                mappedError = .providerNotReady
            default:
                mappedError = .general
            }
            return (.error, mappedError)
        }
        switch reason {
        case .match:
            return (.targetingMatch, .unspecified)
        case .noSegmentMatch, .noTreatmentMatch:
            return (.default, .unspecified)
        case .stale:
            return (.stale, .unspecified)
        case .archived:
            return (.disabled, .unspecified)
        case .targetingKeyError:
            return (.error, .targetingKeyMissing)
        case .error:
            return (.error, .general)
        default:
            return (.unspecified, .unspecified)
        }
    }
}

// MARK: JSON form of the confidence.telemetry.v1 Monitoring message (proto3 JSON mapping).
struct MonitoringJSON: Encodable {
    let libraryTraces: [LibraryTracesJSON]
    let platform: Int
}

struct LibraryTracesJSON: Encodable {
    let library: Int
    let libraryVersion: String
    let traces: [TraceJSON]
}

struct TraceJSON: Encodable {
    struct RequestTrace: Encodable {
        // uint64 is encoded as a string in proto3 JSON
        let millisecondDuration: String
        let status: Int
    }

    struct EvaluationTrace: Encodable {
        let reason: Int
        let errorCode: Int
    }

    let id: Int
    let requestTrace: RequestTrace?
    let evaluationTrace: EvaluationTrace?

    /// Exact byte size of this trace's JSON encoding, without running an encoder on the caller's thread.
    /// Key order varies between encodings but the length does not.
    var jsonSize: Int {
        var json = "{\"id\":\(id)"
        if let requestTrace {
            json += ",\"requestTrace\":{\"millisecondDuration\":\"\(requestTrace.millisecondDuration)\""
            json += ",\"status\":\(requestTrace.status)}"
        }
        if let evaluationTrace {
            json += ",\"evaluationTrace\":{\"reason\":\(evaluationTrace.reason)"
            json += ",\"errorCode\":\(evaluationTrace.errorCode)}"
        }
        return json.utf8.count + 1
    }
}
