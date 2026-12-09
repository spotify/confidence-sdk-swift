import Foundation

@_spi(ProviderDebug)
public struct DebugFlagResolution {
    public let flags: [DebugResolvedFlag]

    init(_ resolution: FlagResolution) {
        flags = resolution.flags.map(DebugResolvedFlag.init)
    }
}

@_spi(ProviderDebug)
public struct DebugResolvedFlag {
    public let name: String
    public let value: ConfidenceValue?
    public let variant: String?
    public let resolveReason: ResolveReason

    init(_ flag: ResolvedValue) {
        name = flag.flag
        value = flag.value
        variant = flag.variant
        resolveReason = flag.resolveReason
    }
}
