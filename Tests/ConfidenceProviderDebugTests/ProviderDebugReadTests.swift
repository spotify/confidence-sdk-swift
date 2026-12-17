import ConfidenceProviderDebug
import Foundation
import XCTest

@testable import Confidence

final class ProviderDebugReadTests: XCTestCase {
    func testInspectionDoesNotResolveSaveActivateApplyTrackOrEmitProviderEvents() throws {
        let unexpectedSideEffect = expectation(description: "flag apply or provider event")
        unexpectedSideEffect.isInverted = true
        let fixture = DebugTestFixture { unexpectedSideEffect.fulfill() }
        try fixture.store([ResolvedValue(value: .init(integer: 1), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()
        try fixture.store([ResolvedValue(value: .init(integer: 2), flag: "example", resolveReason: .match)])
        let subscription = fixture.provider.observe().sink { _ in unexpectedSideEffect.fulfill() }
        defer { subscription.cancel() }
        let statusBefore = fixture.provider.status
        _ = fixture.telemetry.encodedMonitoringJSON() // drain traces recorded during setup
        let loadsBefore = fixture.storage.loadCount
        let savesBefore = fixture.storage.saveCount

        let snapshot = try fixture.provider.debug().listFlags()

        XCTAssertEqual(snapshot.flags["example"]?.stored?.value, .integer(2))
        XCTAssertEqual(snapshot.flags["example"]?.active?.value, .integer(1))
        XCTAssertEqual(fixture.storage.loadCount, loadsBefore + 1)
        XCTAssertEqual(fixture.storage.saveCount, savesBefore)
        XCTAssertEqual(fixture.resolver.resolveCount, 0)
        XCTAssertEqual(fixture.provider.status, statusBefore)
        wait(for: [unexpectedSideEffect], timeout: 0.1)
        XCTAssertEqual(try traceCount(fixture.telemetry.encodedMonitoringJSON()), 0)
        XCTAssertEqual(try fixture.provider.debug().listFlags().flags["example"]?.active?.value, .integer(1))
    }

    func testMissingStoragePreservesActiveResolution() throws {
        let fixture = DebugTestFixture()
        let debug = fixture.provider.debug()
        let initial = try debug.listFlags()
        XCTAssertTrue(initial.flags.isEmpty)
        try fixture.store([ResolvedValue(value: .init(boolean: true), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()
        try fixture.storage.clear()

        let snapshot = try debug.listFlags()
        XCTAssertNil(snapshot.flags["example"]?.stored)
        XCTAssertEqual(snapshot.flags["example"]?.active?.value, .boolean(true))
    }

    func testStorageReadErrorPropagates() {
        let fixture = DebugTestFixture()
        fixture.storage.interceptNextLoad { throw StorageReadError.unavailable }

        XCTAssertThrowsError(try fixture.provider.debug().listFlags()) { error in
            XCTAssertEqual(error as? StorageReadError, .unavailable)
        }
    }

    func testStorageDecodeErrorPropagatesEvenWithActiveFlags() throws {
        let fixture = DebugTestFixture()
        try fixture.store([ResolvedValue(value: .init(boolean: true), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()
        fixture.storage.replaceData(Data("not JSON".utf8))

        XCTAssertThrowsError(try fixture.provider.debug().listFlags()) { error in
            XCTAssertTrue(error is DecodingError, "Expected a decode error, got \(error)")
        }
    }

    func testInspectionOverlappingActivationReadsOneActiveResolution() throws {
        let fixture = DebugTestFixture()
        let flagNames = ["first", "second"]
        func flags(value: Int) -> [ResolvedValue] {
            flagNames.map { ResolvedValue(value: .init(integer: value), flag: $0, resolveReason: .match) }
        }
        try fixture.store(flags(value: 1))
        try fixture.confidence.activate()
        try fixture.store(flags(value: 2))
        let loading = expectation(description: "activation is loading storage")
        let resumeActivation = DispatchSemaphore(value: 0)
        fixture.storage.interceptNextLoad {
            loading.fulfill()
            XCTAssertEqual(resumeActivation.wait(timeout: .now() + 5), .success)
        }
        let activated = expectation(description: "activation completed")
        DispatchQueue.global().async {
            defer { activated.fulfill() }
            do {
                try fixture.confidence.activate()
            } catch {
                XCTFail("Activation failed: \(error)")
            }
        }
        wait(for: [loading], timeout: 5)

        let inspecting = expectation(description: "inspection started")
        let inspected = expectation(description: "inspection completed")
        DispatchQueue.global().async {
            defer { inspected.fulfill() }
            inspecting.fulfill()
            do {
                let snapshot = try fixture.provider.debug().listFlags()
                for name in flagNames {
                    XCTAssertEqual(snapshot.flags[name]?.active?.value, .integer(2))
                }
            } catch {
                XCTFail("Inspection failed: \(error)")
            }
        }
        wait(for: [inspecting], timeout: 5)
        resumeActivation.signal()
        wait(for: [activated, inspected], timeout: 5)
    }
}

private func traceCount(_ monitoringJSON: Data) throws -> Int {
    let monitoring = try XCTUnwrap(JSONSerialization.jsonObject(with: monitoringJSON) as? [String: Any])
    let libraryTraces = try XCTUnwrap(monitoring["libraryTraces"] as? [[String: Any]])
    return libraryTraces.reduce(0) { $0 + (($1["traces"] as? [Any])?.count ?? 0) }
}

private enum StorageReadError: Error {
    case unavailable
}
