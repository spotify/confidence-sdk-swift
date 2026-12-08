import Foundation

@_spi(ProviderDebug)
public struct DebugFlagResolution {
    public let flags: [DebugResolvedFlag]
    public let lastFetchedAt: Date?

    init(_ resolution: FlagResolution) {
        flags = resolution.flags.map(DebugResolvedFlag.init)
        lastFetchedAt = resolution.lastFetchedAt
    }
}

@_spi(ProviderDebug)
public struct DebugResolvedFlag {
    public let name: String
    public let value: ConfidenceValue?
    public let variant: String?
    public let resolveReason: String

    init(_ flag: ResolvedValue) {
        name = flag.flag
        value = flag.value
        variant = flag.variant
        resolveReason = flag.resolveReason.rawValue
    }
}
