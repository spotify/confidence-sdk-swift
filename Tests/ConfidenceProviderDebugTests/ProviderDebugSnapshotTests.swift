import ConfidenceProviderDebug
import Foundation
import OpenFeature
import XCTest

@testable import Confidence

final class ProviderDebugSnapshotTests: XCTestCase {
    func testFetchBeforeActivationIsStoredOnly() async throws {
        let fixture = DebugTestFixture()
        fixture.resolver.flags = [ResolvedValue(value: .init(boolean: true), flag: "example", resolveReason: .match)]
        let debug = fixture.provider.debug()
        let beforeFetch = Date()

        await fixture.confidence.asyncFetch()

        let snapshot = try debug.listFlags()
        let entry = try XCTUnwrap(snapshot.flags["example"])
        XCTAssertEqual(entry.stored?.value, .boolean(true))
        XCTAssertNil(entry.active)
        XCTAssertFalse(entry.isActive)
        let fetchedAt = try XCTUnwrap(snapshot.storedMetadata.lastFetchedAt)
        XCTAssertGreaterThanOrEqual(fetchedAt, beforeFetch)
        XCTAssertLessThanOrEqual(fetchedAt, Date())
        XCTAssertNil(snapshot.activeMetadata.lastFetchedAt)
    }

    func testActivationCopiesStoredObservationAndFetchTime() throws {
        let fixture = DebugTestFixture()
        let fetchedAt = Date(timeIntervalSince1970: 100)
        try fixture.store(
            [
                ResolvedValue(variant: "first", value: .init(integer: 1), flag: "example", resolveReason: .match)
            ], fetchedAt: fetchedAt)

        try fixture.confidence.activate()

        let snapshot = try fixture.provider.debug().listFlags()
        let entry = try XCTUnwrap(snapshot.flags["example"])
        XCTAssertTrue(entry.isActive)
        XCTAssertEqual(entry.stored?.value, .integer(1))
        XCTAssertEqual(entry.active?.value, .integer(1))
        XCTAssertEqual(entry.active?.variant, "first")
        XCTAssertEqual(entry.active?.resolveReason, ResolveReason.match.rawValue)
        XCTAssertEqual(snapshot.activeMetadata.lastFetchedAt, fetchedAt)
        XCTAssertEqual(snapshot.storedMetadata.lastFetchedAt, fetchedAt)
    }

    func testLaterFetchKeepsStoredAndActiveObservationsSeparate() async throws {
        let fixture = DebugTestFixture()
        let activeFetchedAt = Date(timeIntervalSince1970: 100)
        try fixture.store(
            [
                ResolvedValue(variant: "first", value: .init(string: "old"), flag: "example", resolveReason: .match)
            ], fetchedAt: activeFetchedAt)
        try fixture.confidence.activate()
        fixture.resolver.flags = [
            ResolvedValue(variant: "second", value: .init(string: "new"), flag: "example", resolveReason: .stale)
        ]

        await fixture.confidence.asyncFetch()

        let snapshot = try fixture.provider.debug().listFlags()
        let entry = try XCTUnwrap(snapshot.flags["example"])
        XCTAssertEqual(entry.stored?.value, .string("new"))
        XCTAssertEqual(entry.stored?.variant, "second")
        XCTAssertEqual(entry.stored?.resolveReason, ResolveReason.stale.rawValue)
        XCTAssertEqual(entry.active?.value, .string("old"))
        XCTAssertEqual(entry.active?.variant, "first")
        XCTAssertEqual(entry.active?.resolveReason, ResolveReason.match.rawValue)
        XCTAssertEqual(snapshot.activeMetadata.lastFetchedAt, activeFetchedAt)
        XCTAssertGreaterThan(try XCTUnwrap(snapshot.storedMetadata.lastFetchedAt), activeFetchedAt)
    }

    func testRemovedFlagRemainsActiveUntilNextActivation() async throws {
        let fixture = DebugTestFixture()
        fixture.resolver.flags = [ResolvedValue(value: .init(boolean: true), flag: "removed", resolveReason: .match)]
        try await fixture.confidence.fetchAndActivate()
        fixture.resolver.flags = [ResolvedValue(value: .init(boolean: false), flag: "added", resolveReason: .match)]
        await fixture.confidence.asyncFetch()
        let debug = fixture.provider.debug()

        let snapshot = try debug.listFlags()
        XCTAssertEqual(Set(snapshot.flags.keys), ["added", "removed"])
        let removed = try XCTUnwrap(snapshot.flags["removed"])
        XCTAssertNil(removed.stored)
        XCTAssertEqual(removed.active?.value, .boolean(true))
        XCTAssertTrue(removed.isActive)

        try fixture.confidence.activate()

        XCTAssertNil(try debug.listFlags().flags["removed"])
    }

    func testAbsentObservationMissingValueAndExplicitNullAreDistinct() throws {
        let fixture = DebugTestFixture()
        try fixture.store([
            ResolvedValue(flag: "unassigned", resolveReason: .noSegmentMatch)
        ])
        try fixture.confidence.activate()
        try fixture.store([
            ResolvedValue(value: .init(boolean: true), flag: "unassigned", resolveReason: .match),
            ResolvedValue(value: .init(null: ()), flag: "explicit-null", resolveReason: .match),
        ])

        let snapshot = try fixture.provider.debug().listFlags()
        let unassigned = try XCTUnwrap(snapshot.flags["unassigned"])
        XCTAssertTrue(unassigned.isActive)
        let active = try XCTUnwrap(unassigned.active)
        XCTAssertNil(active.value)
        XCTAssertNil(active.variant)
        XCTAssertEqual(active.resolveReason, ResolveReason.noSegmentMatch.rawValue)
        XCTAssertEqual(unassigned.stored?.value, .boolean(true))
        let explicitNull = try XCTUnwrap(snapshot.flags["explicit-null"])
        XCTAssertNil(explicitNull.active)
        XCTAssertEqual(explicitNull.stored?.value, OpenFeature.Value.null)
    }

    func testNestedValuesPreserveTypesAndUnflattenedFlagNames() throws {
        let fixture = DebugTestFixture()
        let timestamp = Date(timeIntervalSince1970: 100)
        try fixture.store([
            ResolvedValue(
                value: .init(structure: [
                    "items": .init(list: [
                        .init(integer: 2),
                        .init(double: 2),
                        .init(structure: ["enabled": .init(boolean: false), "label": .init(string: "sample")]),
                        .init(timestamp: timestamp),
                        .init(null: ()),
                    ])
                ]),
                flag: "nested-example",
                resolveReason: .match
            )
        ])

        let snapshot = try fixture.provider.debug().listFlags()
        XCTAssertEqual(Set(snapshot.flags.keys), ["nested-example"])
        XCTAssertEqual(
            snapshot.flags["nested-example"]?.stored?.value,
            .structure([
                "items": .list([
                    .integer(2), .double(2), .structure(["enabled": .boolean(false), "label": .string("sample")]),
                    .date(timestamp), .null,
                ])
            ]))
    }

    func testSnapshotsStayDetachedWhenLocalStateChanges() throws {
        let fixture = DebugTestFixture()
        try fixture.store([ResolvedValue(value: .init(integer: 1), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()
        let debug = fixture.provider.debug()
        let first = try debug.listFlags()
        var copiedFlags = first.flags
        copiedFlags.removeValue(forKey: "example")

        XCTAssertTrue(copiedFlags.isEmpty)
        XCTAssertEqual(try debug.listFlags().flags["example"]?.active?.value, .integer(1))

        try fixture.store([ResolvedValue(value: .init(integer: 2), flag: "example", resolveReason: .match)])
        try fixture.confidence.activate()

        XCTAssertEqual(try debug.listFlags().flags["example"]?.active?.value, .integer(2))
        XCTAssertEqual(first.flags["example"]?.stored?.value, .integer(1))
        XCTAssertEqual(first.flags["example"]?.active?.value, .integer(1))
    }
}
