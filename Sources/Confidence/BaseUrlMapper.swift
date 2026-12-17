import Foundation

public enum BaseUrlMapper {
    /// Returns the base URL used for flag resolve and apply requests.
    /// A configured `resolveBaseUrl` takes precedence over the regional Confidence endpoint for flag resolves.
    static func from(options: ConfidenceClientOptions) -> String {
        "\(root(options: options))/v1/flags"
    }

    static func telemetryUploadUrl(options: ConfidenceClientOptions) -> String {
        "\(root(options: options))/v1/telemetry:upload"
    }

    private static func root(options: ConfidenceClientOptions) -> String {
        if let resolveBaseUrl = options.resolveBaseUrl {
            return resolveBaseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        switch options.region {
        case .global:
            return "https://resolver.confidence.dev"
        case .europe:
            return "https://resolver.eu.confidence.dev"
        case .usa:
            return "https://resolver.us.confidence.dev"
        }
    }
}
