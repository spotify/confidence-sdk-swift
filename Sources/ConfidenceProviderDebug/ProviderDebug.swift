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
    /// Throws if storage cannot be read. Values that cannot be represented are marked in their observations.
    public func listFlags() throws -> FlagSnapshot {
        let resolutions = try provider.readFlagResolutionsForDebug()
        let stored = observations(in: resolutions.stored)
        let active = observations(in: resolutions.active)
        let names = Set(stored.keys).union(active.keys)
        let flags = Dictionary(uniqueKeysWithValues: names.map { name in
            (name, FlagSnapshotEntry(stored: stored[name], active: active[name]))
        })
        return FlagSnapshot(
            flags: flags,
            storedFetchedAt: resolutions.stored.lastFetchedAt,
            activeFetchedAt: resolutions.active.lastFetchedAt
        )
    }

    private func observations(in resolution: DebugFlagResolution) -> [String: FlagObservation] {
        var observations: [String: FlagObservation] = [:]
        // Evaluation also uses the first entry when a resolution contains duplicate names.
        for flag in resolution.flags where observations[flag.name] == nil {
            let value = try? flag.value.map(openFeatureValue)
            observations[flag.name] = FlagObservation(
                value: value,
                isValueUnrepresentable: flag.value != nil && value == nil,
                variant: flag.variant,
                resolveReason: flag.resolveReason
            )
        }
        return observations
    }
}

/// A read-only view of flags in the SDK's stored and activated resolutions.
/// This is not an inventory of flags in the Confidence control plane.
public struct FlagSnapshot: Hashable, Sendable {
    /// Flags present in either resolution, keyed by flag name rather than property path.
    public let flags: [String: FlagSnapshotEntry]
    /// When the stored resolution was fetched, or `nil` if unavailable.
    public let storedFetchedAt: Date?
    /// When the activated resolution was fetched, not when it was activated. `nil` if unavailable.
    public let activeFetchedAt: Date?
}

/// One flag's stored and activated observations, which can differ after a fetch.
public struct FlagSnapshotEntry: Hashable, Sendable {
    /// The stored observation, or `nil` if the stored resolution does not contain the flag.
    public let stored: FlagObservation?
    /// The active observation, or `nil` if the activated resolution does not contain the flag.
    public let active: FlagObservation?

    /// Whether the flag is present in the activated configuration, even without a resolved value.
    public var isActivated: Bool { active != nil }
}

/// A flag as returned by the resolver, before evaluation or caller defaults are applied.
// OpenFeature 0.6.0's Value contains only sendable scalars and recursive value collections.
public struct FlagObservation: Hashable, @unchecked Sendable {
    /// The resolved value, or `nil` if absent or unrepresentable. `.null` is an explicit value.
    public let value: OpenFeature.Value?
    /// Whether the resolver value could not be represented as an OpenFeature value.
    public let isValueUnrepresentable: Bool
    /// The variant reported by the resolver, if available.
    public let variant: String?
    /// The original resolve reason, not a reason computed at evaluation time.
    public let resolveReason: ResolveReason

    public func hash(into hasher: inout Hasher) {
        hasher.combine(value.map(HashableFlagValue.init))
        hasher.combine(isValueUnrepresentable)
        hasher.combine(variant)
        hasher.combine(resolveReason)
    }
}

private struct HashableFlagValue: Hashable {
    let value: OpenFeature.Value

    func hash(into hasher: inout Hasher) {
        switch value {
        case .boolean(let value):
            hasher.combine(0)
            hasher.combine(value)
        case .string(let value):
            hasher.combine(1)
            hasher.combine(value)
        case .integer(let value):
            hasher.combine(2)
            hasher.combine(value)
        case .double(let value):
            hasher.combine(3)
            hasher.combine(value)
        case .date(let value):
            hasher.combine(4)
            hasher.combine(value)
        case .list(let values):
            hasher.combine(5)
            hasher.combine(values.map(HashableFlagValue.init))
        case .structure(let values):
            hasher.combine(6)
            hasher.combine(values.mapValues(HashableFlagValue.init))
        case .null:
            hasher.combine(7)
        }
    }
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
