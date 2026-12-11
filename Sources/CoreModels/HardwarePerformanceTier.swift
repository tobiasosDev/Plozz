import Foundation

/// Performance tier for Apple TV hardware, separate from accessibility / user
/// Reduce Transparency preferences (`plozzReduceTransparency` never reads this).
///
/// Legacy Apple TV models (`AppleTV5,3` / A8 and `AppleTV6,2` / A10X) share the
/// exact model list in ``GlassPerformanceBudget/playerGlassLimitedModels`` as a
/// single source of truth so expensive full-screen offscreen compositing passes
/// can be replaced with flat equivalents on older GPUs.
public enum HardwarePerformanceTier: String, Sendable, Equatable, CaseIterable {
    case standard
    case legacy            // AppleTV5,3 (A8), AppleTV6,2 (A10X)

    public static let legacyModels: Set<String> =
        GlassPerformanceBudget.playerGlassLimitedModels   // single source of truth

    /// `-PlozzHardwareTier legacy|standard` launch argument or
    /// `PLOZZ_HARDWARE_TIER` env; nil otherwise. Read once, cached.
    public static let launchOverride: HardwarePerformanceTier? = parseOverride(
        arguments: ProcessInfo.processInfo.arguments,
        environment: ProcessInfo.processInfo.environment
    )

    public static func resolve(
        modelIdentifier: String = DiagnosticsReport.machineIdentifier,
        override: HardwarePerformanceTier? = HardwarePerformanceTier.launchOverride
    ) -> HardwarePerformanceTier {
        if let override { return override }
        return legacyModels.contains(modelIdentifier) ? .legacy : .standard
    }

    public var isLegacy: Bool { self == .legacy }

    static func parseOverride(
        arguments: [String],
        environment: [String: String]
    ) -> HardwarePerformanceTier? {
        for (index, argument) in arguments.enumerated() {
            if argument == "-PlozzHardwareTier", index + 1 < arguments.count {
                if let parsed = parseTier(arguments[index + 1]) { return parsed }
            } else if argument.hasPrefix("-PlozzHardwareTier=") {
                let value = String(argument.dropFirst("-PlozzHardwareTier=".count))
                if let parsed = parseTier(value) { return parsed }
            }
        }
        if let envValue = environment["PLOZZ_HARDWARE_TIER"],
           let parsed = parseTier(envValue) {
            return parsed
        }
        return nil
    }

    private static func parseTier(_ raw: String) -> HardwarePerformanceTier? {
        HardwarePerformanceTier(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}
