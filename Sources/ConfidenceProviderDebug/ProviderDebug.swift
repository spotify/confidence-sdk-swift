import Foundation
@_spi(ProviderDebug)
import Confidence
@_spi(ProviderDebug)
import ConfidenceProvider
import OpenFeature

extension ConfidenceFeatureProvider {
    /// Returns a handle for inspecting this provider's local flag resolutions.
    public func debug() -> ProviderDebug {
        ProviderDebug(provider: self)
    }
}

/// A handle for inspecting the local flag resolutions of a Confidence provider.
public struct ProviderDebug {
    let provider: ConfidenceFeatureProvider

    /// Lists stored and activated flags without evaluating them or recording exposure.
    /// Throws if storage cannot be read or a value cannot be represented in OpenFeature.
    public func listFlags() throws -> FlagSnapshot {
        let resolutions = try provider.readFlagResolutionsForDebug()
        let stored = try observations(in: resolutions.stored)
        let active = try observations(in: resolutions.active)
        let names = Set(stored.keys).union(active.keys)
        let flags = Dictionary(uniqueKeysWithValues: names.map { name in
            (name, FlagSnapshotEntry(stored: stored[name], active: active[name]))
        })
        return FlagSnapshot(
            flags: flags,
            storedMetadata: FlagSnapshotMetadata(lastFetchedAt: resolutions.stored.lastFetchedAt),
            activeMetadata: FlagSnapshotMetadata(lastFetchedAt: resolutions.active.lastFetchedAt)
        )
    }

    private func observations(in resolution: DebugFlagResolution) throws -> [String: FlagObservation] {
        var observations: [String: FlagObservation] = [:]
        // Evaluation also uses the first entry when a resolution contains duplicate names.
        for flag in resolution.flags where observations[flag.name] == nil {
            observations[flag.name] = FlagObservation(
                value: try flag.value.map(openFeatureValue),
                variant: flag.variant,
                resolveReason: flag.resolveReason
            )
        }
        return observations
    }
}

/// A read-only view of flags in the SDK's stored and activated resolutions.
/// This is not an inventory of flags in the Confidence control plane.
public struct FlagSnapshot {
    /// Flags present in either resolution, keyed by flag name rather than property path.
    public let flags: [String: FlagSnapshotEntry]
    /// Metadata for the fetched resolution currently in storage.
    public let storedMetadata: FlagSnapshotMetadata
    /// Metadata for the resolution currently used for evaluation.
    public let activeMetadata: FlagSnapshotMetadata
}

/// One flag's stored and activated observations, which can differ after a fetch.
public struct FlagSnapshotEntry {
    /// The stored observation, or `nil` if the stored resolution does not contain the flag.
    public let stored: FlagObservation?
    /// The active observation, or `nil` if the activated resolution does not contain the flag.
    public let active: FlagObservation?

    /// Whether the flag is present in the activated configuration, even without a resolved value.
    public var isActive: Bool { active != nil }
}

/// A flag as returned by the resolver, before evaluation or caller defaults are applied.
public struct FlagObservation {
    /// The resolved value. `nil` means no value was returned; `.null` is an explicit value.
    public let value: OpenFeature.Value?
    /// The variant reported by the resolver, if available.
    public let variant: String?
    /// The original resolve reason, not a reason computed at evaluation time.
    public let resolveReason: String
}

/// Metadata describing one of the snapshot's source resolutions.
public struct FlagSnapshotMetadata {
    /// When the resolution was fetched, not when it was activated. `nil` if unavailable.
    public let lastFetchedAt: Date?
}

private enum ValueConversionError: Error {
    case unsupportedValueType(ConfidenceValueType)
}

private func openFeatureValue(_ value: ConfidenceValue) throws -> OpenFeature.Value {
    if let structure = value.asStructure() { return .structure(try structure.mapValues(openFeatureValue)) }
    if let list = value.asList() { return .list(try list.map(openFeatureValue)) }
    if let boolean = value.asBoolean() { return .boolean(boolean) }
    if let string = value.asString() { return .string(string) }
    if let integer = value.asInteger() { return .integer(Int64(integer)) }
    if let double = value.asDouble() { return .double(double) }
    if let date = value.asDate() { return .date(date) }
    if value.isNull() { return .null }
    // Resolve schemas do not produce date-only values. OpenFeature dates represent instants.
    throw ValueConversionError.unsupportedValueType(value.type())
}
