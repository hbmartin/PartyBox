import Foundation
import PartyNet

struct HostLaunchConfiguration {
    let isUITesting: Bool
    let scenario: String?
    let freezeScenario: Bool
    let disableAnimations: Bool
    let disableEffects: Bool
    let seed: UInt64?
    let hostName: String?
    let botCount: Int
    let botProvider: HostBotDirector.Provider
    let failDiagnosticsExport: Bool

    static var current: Self { Self(arguments: ProcessInfo.processInfo.arguments) }

    init(arguments: [String]) {
#if DEBUG
        isUITesting = arguments.contains("--ui-testing")
        scenario = Self.option("--scenario", in: arguments)
        freezeScenario = isUITesting && scenario != nil && arguments.contains("--freeze-scenario")
        disableAnimations = arguments.contains("--disable-animations")
        disableEffects = arguments.contains("--disable-effects")
        seed = Self.option("--seed", in: arguments).flatMap(UInt64.init)
        hostName = Self.option("--host-name", in: arguments)
        botCount = min(
            max(Int(Self.option("--bot-count", in: arguments) ?? "0") ?? 0, 0),
            PartyNetConstants.maximumControllers
        )
        // Explicit loopback diagnostics win even if both arguments were supplied.
        botProvider = arguments.contains("--local-bots") && !arguments.contains("--bot-count")
            ? .local : .loopback
        failDiagnosticsExport = isUITesting && arguments.contains("--fail-diagnostics-export")
#else
        isUITesting = false
        scenario = nil
        freezeScenario = false
        disableAnimations = false
        disableEffects = false
        seed = nil
        hostName = nil
        botCount = 0
        botProvider = .loopback
        failDiagnosticsExport = false
#endif
    }

    nonisolated private static func option(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
