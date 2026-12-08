import ConfidenceProvider
import Foundation
import XCTest

@testable import Confidence

struct DebugTestFixture {
    let storage = DebugTestStorage()
    let resolver = DebugTestResolver()
    let telemetry = Telemetry(sdkId: "test", library: .confidence, libraryVersion: "1.0.0")
    let confidence: Confidence
    let provider: ConfidenceFeatureProvider

    init(onApply: @escaping () -> Void = { XCTFail("Unexpected flag apply") }) {
        confidence = Confidence(
            clientSecret: "test",
            region: .global,
            eventSenderEngine: DebugTestEventSender(),
            flagApplier: DebugTestApplier(onApply: onApply),
            remoteFlagResolver: resolver,
            storage: storage,
            telemetry: telemetry,
            debugLogger: nil
        )
        provider = ConfidenceFeatureProvider(confidence: confidence)
    }

    func store(_ flags: [ResolvedValue], fetchedAt: Date? = nil) throws {
        let resolution = FlagResolution(context: [:], flags: flags, resolveToken: "test", lastFetchedAt: fetchedAt)
        try storage.save(data: resolution)
    }
}

final class DebugTestStorage: Storage {
    private let lock = NSLock()
    private var data: Data?
    private var onNextLoad: (() throws -> Void)?
    private var loads = 0
    private var saves = 0

    var loadCount: Int { locked { loads } }
    var saveCount: Int { locked { saves } }

    func interceptNextLoad(_ callback: @escaping () throws -> Void) {
        locked { onNextLoad = callback }
    }

    func replaceData(_ data: Data) {
        locked { self.data = data }
    }

    func save(data: Encodable) throws {
        let bytes = try JSONEncoder().encode(data)
        locked {
            saves += 1
            self.data = bytes
        }
    }

    func load<T: Decodable>(defaultValue: T) throws -> T {
        let (bytes, callback) = locked {
            loads += 1
            let callback = onNextLoad
            onNextLoad = nil
            return (data, callback)
        }
        try callback?()
        guard let bytes = bytes else { return defaultValue }
        return try JSONDecoder().decode(T.self, from: bytes)
    }

    func clear() throws {
        locked { data = nil }
    }

    func isEmpty() -> Bool {
        locked { data == nil }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class DebugTestResolver: ConfidenceResolveClient {
    var flags: [ResolvedValue] = []
    private(set) var resolveCount = 0

    func resolve(ctx: ConfidenceStruct) async throws -> ResolvesResult {
        resolveCount += 1
        return ResolvesResult(resolvedValues: flags, resolveToken: "test")
    }
}

private struct DebugTestApplier: FlagApplier {
    let onApply: () -> Void

    func apply(flagName: String, resolveToken: String) async {
        onApply()
    }
}

private struct DebugTestEventSender: EventSenderEngine {
    func emit(eventName: String, data: ConfidenceStruct, context: ConfidenceStruct) throws {
        XCTFail("Unexpected tracked event")
    }

    func shutdown() {}

    func flush() {}
}
