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
        let telemetryBefore = fixture.telemetry.encodedHeaderValue()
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
        XCTAssertEqual(fixture.telemetry.encodedHeaderValue(), telemetryBefore)
        XCTAssertEqual(try fixture.provider.debug().listFlags().flags["example"]?.active?.value, .integer(1))
    }

    func testMissingStoragePreservesActiveResolution() throws {
        let fixture = DebugTestFixture()
        let debug = fixture.provider.debug()
        let initial = try debug.listFlags()
        XCTAssertTrue(initial.flags.isEmpty)
        XCTAssertNil(initial.storedMetadata.lastFetchedAt)
        XCTAssertNil(initial.activeMetadata.lastFetchedAt)
        let fetchedAt = Date(timeIntervalSince1970: 100)
        try fixture.store(
            [
                ResolvedValue(value: .init(boolean: true), flag: "example", resolveReason: .match)
            ], fetchedAt: fetchedAt)
        try fixture.confidence.activate()
        try fixture.storage.clear()

        let snapshot = try debug.listFlags()
        XCTAssertNil(snapshot.flags["example"]?.stored)
        XCTAssertEqual(snapshot.flags["example"]?.active?.value, .boolean(true))
        XCTAssertNil(snapshot.storedMetadata.lastFetchedAt)
        XCTAssertEqual(snapshot.activeMetadata.lastFetchedAt, fetchedAt)
    }

    func testLegacyResolutionHasFlagsWithoutFetchTimestamp() throws {
        let fixture = DebugTestFixture()
        try fixture.store([ResolvedValue(value: .init(boolean: true), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()

        let snapshot = try fixture.provider.debug().listFlags()
        XCTAssertEqual(snapshot.flags["example"]?.stored?.value, .boolean(true))
        XCTAssertEqual(snapshot.flags["example"]?.active?.value, .boolean(true))
        XCTAssertNil(snapshot.storedMetadata.lastFetchedAt)
        XCTAssertNil(snapshot.activeMetadata.lastFetchedAt)
    }

    func testSuccessfulEmptyFetchRetainsMetadataBeforeAndAfterActivation() async throws {
        let fixture = DebugTestFixture()
        let debug = fixture.provider.debug()
        await fixture.confidence.asyncFetch()

        let storedOnly = try debug.listFlags()
        XCTAssertTrue(storedOnly.flags.isEmpty)
        let fetchedAt = try XCTUnwrap(storedOnly.storedMetadata.lastFetchedAt)
        XCTAssertNil(storedOnly.activeMetadata.lastFetchedAt)

        try fixture.confidence.activate()

        let activated = try debug.listFlags()
        XCTAssertTrue(activated.flags.isEmpty)
        XCTAssertEqual(activated.storedMetadata.lastFetchedAt, fetchedAt)
        XCTAssertEqual(activated.activeMetadata.lastFetchedAt, fetchedAt)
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
        try fixture.store(flags(value: 1), fetchedAt: Date(timeIntervalSince1970: 100))
        try fixture.confidence.activate()
        let newFetchedAt = Date(timeIntervalSince1970: 200)
        try fixture.store(flags(value: 2), fetchedAt: newFetchedAt)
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
                XCTAssertEqual(snapshot.activeMetadata.lastFetchedAt, newFetchedAt)
            } catch {
                XCTFail("Inspection failed: \(error)")
            }
        }
        wait(for: [inspecting], timeout: 5)
        resumeActivation.signal()
        wait(for: [activated, inspected], timeout: 5)
    }
}

private enum StorageReadError: Error {
    case unavailable
}
