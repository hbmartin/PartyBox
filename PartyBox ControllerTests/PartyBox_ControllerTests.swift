import CoreGraphics
import Dependencies
import Foundation
import PartyBoxCore
import PartyNet
import Testing
@testable import PartyBox_Controller

@Suite("Controller identity")
@MainActor
struct PartyBox_ControllerTests {
    private enum InjectedDiagnosticsError: Error {
        case failed
    }

    @MainActor
    private final class CleanupGate {
        private(set) var isWaiting = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private final class TestMotionSampler: MotionSampling {
        var isAvailable = true
        private(set) var isActive = false
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private var handler: (@MainActor (MotionSample) -> Void)?

        func start(_ handler: @escaping @MainActor (MotionSample) -> Void) {
            startCount += 1
            isActive = true
            self.handler = handler
        }

        func stop() {
            stopCount += 1
            isActive = false
            handler = nil
        }

        func emit(_ sample: MotionSample) {
            handler?(sample)
        }
    }

    @Test func infoPlistDeclaresTheBrowsedBonjourService() throws {
        let services = try #require(
            Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        )
        #expect(services.contains(PartyBoxNetwork.serviceType))
    }

    @Test func controllerLaunchArgumentsParseStableIdentityAndHost() throws {
        let configuration = ControllerLaunchConfiguration(arguments: [
            "PartyBox Controller", "--ui-testing", "--scenario", "spectator",
            "--disable-animations", "--disable-effects", "--seed", "42",
            "--controller-id", "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            "--display-name", "Ada", "--host", "127.0.0.1:49999",
            "--defaults-suite", "PartyBoxControllerTests.Launch", "--fail-diagnostics-export",
        ])

        #expect(configuration.isUITesting)
        #expect(configuration.scenario == "spectator")
        #expect(configuration.disableAnimations)
        #expect(configuration.disableEffects)
        #expect(configuration.seed == 42)
        #expect(configuration.controllerID == UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        #expect(configuration.displayName == "Ada")
        #expect(configuration.hostAddress?.host == "127.0.0.1")
        #expect(configuration.hostAddress?.port == 49_999)
        #expect(configuration.hostAddressError == nil)
        #expect(configuration.defaultsSuite == "PartyBoxControllerTests.Launch")
        #expect(configuration.failDiagnosticsExport)
    }

    @Test func controllerLaunchArgumentsRequireBracketsForIPv6Hosts() {
        let bracketed = ControllerLaunchConfiguration(arguments: [
            "PartyBox Controller", "--host", "[::1]:49999",
        ])
        #expect(bracketed.hostAddress?.host == "::1")
        #expect(bracketed.hostAddress?.port == 49_999)

        let unbracketed = ControllerLaunchConfiguration(arguments: [
            "PartyBox Controller", "--host", "fe80::1:49999",
        ])
        #expect(unbracketed.hostAddress == nil)
        #expect(unbracketed.hostAddressError?.localizedDescription == PartyClientError.invalidAddress.localizedDescription)

        let malformed = ControllerLaunchConfiguration(arguments: [
            "PartyBox Controller", "--host", "[not-an-ipv6]:49999",
        ])
        #expect(malformed.hostAddress == nil)
        #expect(malformed.hostAddressError?.localizedDescription == PartyClientError.invalidAddress.localizedDescription)

        let production = ControllerLaunchConfiguration(arguments: [
            "PartyBox Controller", "--fail-diagnostics-export",
        ])
        #expect(!production.failDiagnosticsExport)
    }

    @Test func identityAndSanitizedNamePersistAcrossLaunches() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--disable-effects",
            ])

            let first = ControllerCoordinator(defaults: defaults, configuration: configuration)
            let controllerID = first.client.controllerID
            #expect(first.displayNameDraft.isEmpty)
            #expect(first.client.displayName == "Player")
            first.displayNameDraft = "  Ada    Lovelace  "
            await first.saveDisplayName()
            #expect(first.displayNameDraft == "Ada Lovelace")

            let relaunched = ControllerCoordinator(defaults: defaults, configuration: configuration)
            #expect(relaunched.client.controllerID == controllerID)
            #expect(relaunched.displayNameDraft == "Ada Lovelace")
            #expect(relaunched.client.displayName == "Ada Lovelace")

            relaunched.displayNameDraft = ""
            await relaunched.saveDisplayName()
            #expect(relaunched.client.displayName == "Player")
            let cleared = ControllerCoordinator(defaults: defaults, configuration: configuration)
            #expect(cleared.displayNameDraft.isEmpty)
            #expect(cleared.savedDisplayName == "Player")
        }
    }

    @Test(arguments: [("  Ada    Lovelace  ", "Ada Lovelace"), ("", "Player")])
    func joiningReceivesEditedNameInFirstWelcome(draft: String, expectedName: String) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set("Original", forKey: "partybox.displayName")
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--disable-effects",
            ])

            let host = PartyHost()
            let hostName = "Name Test Host"
            let coordinator = ControllerCoordinator(defaults: defaults, configuration: configuration)
            do {
                let port = try await host.start(hostName: hostName)
                let destination = try DiscoveredHost(host: "127.0.0.1", port: port, name: hostName)
                coordinator.displayNameDraft = draft
                await coordinator.connect(to: destination)

                #expect(coordinator.client.state == .connected(hostName))
                // The client gets this player from the host's first Welcome.
                let player = try #require(coordinator.client.player)
                #expect(player.displayName == expectedName)
                #expect(defaults.string(forKey: "partybox.displayName") == expectedName)
                try await waitUntil {
                    host.players.contains {
                        $0.id == player.id && $0.isConnected && $0.displayName == expectedName
                    }
                }
            } catch {
                await coordinator.stop()
                await host.stop()
                throw error
            }

            await coordinator.stop()
            await host.stop()
        }
    }

    @Test func preferredMarkPersistsAcrossLaunches() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--disable-effects",
            ])

            let first = ControllerCoordinator(defaults: defaults, configuration: configuration)
            await first.selectMark(.star)
            #expect(first.client.preferredMark == .star)

            let relaunched = ControllerCoordinator(defaults: defaults, configuration: configuration)
            #expect(relaunched.client.preferredMark == .star)
        }
    }

    @Test func legacyMotionCalibrationResetsToZeroAndRemovesOldKeys() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            defaults.set(0.6, forKey: "partybox.motionNeutralAxisX")
            defaults.set(-0.4, forKey: "partybox.motionNeutralAxisY")

            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--disable-effects"])
            )

            #expect(coordinator.motionControlEnabled)
            #expect(coordinator.motionNeutralProjectionX == 0)
            #expect(coordinator.motionNeutralProjectionY == 0)
            #expect(defaults.object(forKey: "partybox.motionNeutralProjectionX") != nil)
            #expect(defaults.object(forKey: "partybox.motionNeutralProjectionY") != nil)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionX") == 0)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionY") == 0)
            #expect(defaults.object(forKey: "partybox.motionNeutralAxisX") == nil)
            #expect(defaults.object(forKey: "partybox.motionNeutralAxisY") == nil)
        }
    }

    @Test func newMotionCalibrationTakesPrecedenceOverStaleLegacyKeys() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(0.25, forKey: "partybox.motionNeutralProjectionX")
            defaults.set(1.0, forKey: "partybox.motionNeutralAxisX")
            defaults.set(-1.0, forKey: "partybox.motionNeutralAxisY")

            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--disable-effects"])
            )

            #expect(coordinator.motionNeutralProjectionX == 0.25)
            #expect(coordinator.motionNeutralProjectionY == 0)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionX") == 0.25)
            #expect(defaults.object(forKey: "partybox.motionNeutralProjectionY") != nil)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionY") == 0)
            #expect(defaults.object(forKey: "partybox.motionNeutralAxisX") == nil)
            #expect(defaults.object(forKey: "partybox.motionNeutralAxisY") == nil)
        }
    }

    @Test func verticalCalibrationProjectionMigratesExactlyOnce() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(0.35, forKey: "partybox.motionNeutralProjectionY")
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--disable-effects",
            ])

            let first = ControllerCoordinator(defaults: defaults, configuration: configuration)
            #expect(abs(first.motionNeutralProjectionY + 0.35) < 0.000_001)
            #expect(defaults.integer(forKey: "partybox.motionNeutralProjectionVersion") == 2)

            let relaunched = ControllerCoordinator(defaults: defaults, configuration: configuration)
            #expect(abs(relaunched.motionNeutralProjectionY + 0.35) < 0.000_001)
        }
    }

    @Test func settingsSamplesMotionBeforeCalibrationWithoutPublishingGameplayInput() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.client.setAxes(axisX: 0.4, axisY: -0.2)

            coordinator.motionSettingsPresentationChanged(isPresented: true)
            #expect(sampler.isActive)
            #expect(!coordinator.canCalibrateMotion)

            let halfAngle = Float.pi / 12
            let orientation = OrientationQuaternion(
                x: -sin(halfAngle),
                y: sin(halfAngle),
                z: 0,
                w: cos(halfAngle)
            )
            sampler.emit(.orientation(orientation))

            #expect(coordinator.canCalibrateMotion)
            #expect(coordinator.motionCalibrationStatus == .ready)
            #expect(coordinator.client.inputAxisX == 0.4)
            #expect(coordinator.client.inputAxisY == -0.2)
            #expect(coordinator.client.inputOrientation == .identity)

            coordinator.calibrateMotion()
            #expect(abs(coordinator.motionNeutralProjectionX - orientation.horizontalTiltProjection()) < 0.000_001)
            #expect(abs(coordinator.motionNeutralProjectionY - orientation.verticalTiltProjection()) < 0.000_001)
            #expect(coordinator.client.inputAxisX == 0)
            #expect(coordinator.client.inputAxisY == 0)

            coordinator.motionSettingsPresentationChanged(isPresented: false)
            #expect(!sampler.isActive)
            #expect(!coordinator.canCalibrateMotion)
            await coordinator.stop()
        }
    }

    @Test func calibrationWithoutAMotionSampleLeavesTheStoredNeutralUnchanged() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(2, forKey: "partybox.motionNeutralProjectionVersion")
            defaults.set(0.2, forKey: "partybox.motionNeutralProjectionX")
            defaults.set(-0.3, forKey: "partybox.motionNeutralProjectionY")
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--ui-testing", "--disable-effects"]),
                motionSampler: TestMotionSampler()
            )

            coordinator.calibrateMotion()

            #expect(abs(coordinator.motionNeutralProjectionX - 0.2) < 0.000_001)
            #expect(abs(coordinator.motionNeutralProjectionY + 0.3) < 0.000_001)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionX") == 0.2)
            #expect(defaults.double(forKey: "partybox.motionNeutralProjectionY") == -0.3)
        }
    }

    @Test func closingSettingsKeepsMotionRunningForAMotionGame() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "last-light", "--disable-effects",
                ]),
                motionSampler: sampler
            )

            await coordinator.start()
            #expect(sampler.isActive)
            coordinator.motionSettingsPresentationChanged(isPresented: true)
            sampler.emit(.orientation(.identity))
            #expect(coordinator.canCalibrateMotion)

            coordinator.motionSettingsPresentationChanged(isPresented: false)

            #expect(sampler.isActive)
            #expect(!coordinator.canCalibrateMotion)
            await coordinator.stop()
        }
    }

    @Test func settingsDistinguishUnavailableInitializingAndRetryingMotion() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let unavailableSuite = "PartyBoxControllerTests.\(UUID().uuidString)"
            let unavailableDefaults = try #require(UserDefaults(suiteName: unavailableSuite))
            defer { unavailableDefaults.removePersistentDomain(forName: unavailableSuite) }
            unavailableDefaults.set(true, forKey: "partybox.motionControlEnabled")
            let unavailableSampler = TestMotionSampler()
            unavailableSampler.isAvailable = false
            let unavailable = ControllerCoordinator(
                defaults: unavailableDefaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: unavailableSampler
            )
            await unavailable.start()
            unavailable.motionSettingsPresentationChanged(isPresented: true)
            #expect(unavailable.motionCalibrationStatus == .unavailable)
            #expect(!unavailable.canCalibrateMotion)
            #expect(!unavailableSampler.isActive)
            await unavailable.stop()

            let retrySuite = "PartyBoxControllerTests.\(UUID().uuidString)"
            let retryDefaults = try #require(UserDefaults(suiteName: retrySuite))
            defer { retryDefaults.removePersistentDomain(forName: retrySuite) }
            retryDefaults.set(true, forKey: "partybox.motionControlEnabled")
            let retrySampler = TestMotionSampler()
            let retrying = ControllerCoordinator(
                defaults: retryDefaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: retrySampler
            )
            await retrying.start()
            retrying.motionSettingsPresentationChanged(isPresented: true)
            #expect(retrying.motionCalibrationStatus == .initializing)

            retrySampler.emit(.failure)

            #expect(retrying.motionCalibrationStatus == .retrying)
            #expect(!retrying.canCalibrateMotion)
            #expect(!retrySampler.isActive)
            await retrying.stop()
        }
    }

    @Test func sessionResetKeepsPresentedMotionSettingsOwnedByTheView() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.motionSettingsPresentationChanged(isPresented: true)
            #expect(sampler.isActive)
            sampler.emit(.orientation(.identity))
            #expect(coordinator.canCalibrateMotion)

            await coordinator.handleForTesting(.sessionReset)

            #expect(sampler.isActive)
            #expect(sampler.startCount == 1)
            #expect(sampler.stopCount == 0)
            #expect(!coordinator.canCalibrateMotion)
            #expect(coordinator.motionCalibrationStatus == .initializing)

            coordinator.motionSettingsPresentationChanged(isPresented: false)
            await coordinator.stop()
        }
    }

    @Test func sessionResetPreservesMotionRetryBackoff() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.motionSettingsPresentationChanged(isPresented: true)
            #expect(sampler.startCount == 1)

            sampler.emit(.failure)

            #expect(!sampler.isActive)
            #expect(sampler.stopCount == 1)
            #expect(coordinator.motionCalibrationStatus == .retrying)

            await coordinator.handleForTesting(.sessionReset)

            #expect(!sampler.isActive)
            #expect(sampler.startCount == 1)
            #expect(sampler.stopCount == 1)
            #expect(coordinator.motionCalibrationStatus == .retrying)
            #expect(!coordinator.canCalibrateMotion)
            await coordinator.stop()
        }
    }

    @Test func stopClearsMotionSettingsPresentationBeforeRestart() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.motionSettingsPresentationChanged(isPresented: true)
            #expect(sampler.isActive)

            await coordinator.stop()
            await coordinator.start()

            #expect(!sampler.isActive)
            #expect(!coordinator.canCalibrateMotion)
            #expect(coordinator.motionCalibrationStatus == .initializing)
            await coordinator.stop()
        }
    }

    @Test func disablingMotionNeutralizesMotionOwnedInputOnce() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "last-light", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.client.setInput(axisX: 0, axisY: 0, buttons: .primary)

            let halfAngle = Float.pi / 12
            sampler.emit(.orientation(.init(
                x: -sin(halfAngle), y: sin(halfAngle), z: 0, w: cos(halfAngle)
            )))
            #expect(coordinator.client.inputAxisX != 0 || coordinator.client.inputAxisY != 0)
            #expect(coordinator.client.inputFlags.contains(.motionAvailable))

            coordinator.motionControlEnabled = false

            #expect(coordinator.client.inputAxisX == 0)
            #expect(coordinator.client.inputAxisY == 0)
            #expect(coordinator.client.inputOrientation == .identity)
            #expect(!coordinator.client.inputFlags.contains(.motionAvailable))
            #expect(coordinator.client.inputButtons == .primary)
            #expect(!sampler.isActive)
            #expect(sampler.stopCount == 1)

            coordinator.motionControlEnabled = false

            #expect(coordinator.client.inputAxisX == 0)
            #expect(coordinator.client.inputAxisY == 0)
            #expect(coordinator.client.inputOrientation == .identity)
            #expect(!coordinator.client.inputFlags.contains(.motionAvailable))
            #expect(coordinator.client.inputButtons == .primary)
            #expect(sampler.stopCount == 1)
            await coordinator.stop()
        }
    }

    @Test func disablingCalibrationOnlyMotionDoesNotClearTouchInput() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(true, forKey: "partybox.motionControlEnabled")
            let sampler = TestMotionSampler()
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--scenario", "last-light", "--disable-effects",
                ]),
                motionSampler: sampler
            )
            await coordinator.start()
            coordinator.motionSettingsPresentationChanged(isPresented: true)
            let halfAngle = Float.pi / 12
            sampler.emit(.orientation(.init(
                x: -sin(halfAngle), y: sin(halfAngle), z: 0, w: cos(halfAngle)
            )))

            let touchScreen = ControllerScreen(
                accessibilityID: "controller.layout.touch-only",
                accentColorHex: "#32E6FF",
                components: [.axisSurface(.init(
                    id: "touch-only.axis",
                    binding: .twoDimensional,
                    instruction: "DRAG TO MOVE"
                ))]
            )
            let layout = PartyBoxCore.ControllerLayout.game(.init(
                gameID: "touch-only",
                payload: try PartyBoxWireCodec.encode(touchScreen)
            ))
            await coordinator.handleForTesting(.application(
                try PartyBoxWireCodec.encode(HostPresentation.layout(layout))
            ))
            #expect(sampler.isActive)
            coordinator.client.setInput(axisX: 0.6, axisY: -0.4, buttons: .primary)

            coordinator.motionControlEnabled = false
            coordinator.motionSettingsPresentationChanged(isPresented: false)

            #expect(!sampler.isActive)
            #expect(coordinator.client.inputAxisX == 0.6)
            #expect(coordinator.client.inputAxisY == -0.4)
            #expect(coordinator.client.inputButtons == .primary)
            await coordinator.stop()
        }
    }

    @Test func invalidDebugHostSurfacesAnAddressError() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--disable-effects",
                "--host", "[not-an-ipv6]:49999",
            ])
            let coordinator = ControllerCoordinator(configuration: configuration)

            await coordinator.start()
            #expect(
                coordinator.client.state
                    == .disconnected(PartyClientError.invalidAddress.localizedDescription)
            )
            await coordinator.stop()
        }
    }

    @Test func controllerKeepsMemoryOnlyHistoryVisibleAndReportsPersistenceFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let blockedParent = directory.appendingPathComponent("not-a-directory")
            let url = blockedParent.appendingPathComponent("history.json")
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("blocked".utf8).write(to: blockedParent)
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--disable-effects"]),
                historyFileURL: url
            )
            let controllerID = coordinator.client.controllerID
            let match = MatchRecord(
                gameID: "pong",
                gameTitle: "Pong",
                endedAt: Date(timeIntervalSince1970: 10),
                durationSeconds: 5,
                modifierTitle: nil,
                participants: [
                    .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", outcome: .won),
                ],
                metrics: []
            )
            let record = PersonalMatchRecord(record: match, controllerID: controllerID)

            await coordinator.appendPersonalHistoryForTesting(record)
            await coordinator.appendPersonalHistoryForTesting(record)

            #expect(coordinator.personalHistory == [record])
            #expect(coordinator.historyPersistenceError?.isEmpty == false)

            await coordinator.clearPersonalHistory()

            #expect(coordinator.personalHistory == [record])
            #expect(coordinator.historyPersistenceError?.contains("could not be cleared") == true)
        }
    }

    @Test func replayedMatchHistoryIsChronologicalAndDeduplicated() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--ui-testing", "--disable-effects"])
            )
            let controllerID = coordinator.client.controllerID
            func match(endedAt seconds: TimeInterval) -> PersonalMatchRecord {
                let record = MatchRecord(
                    gameID: "pong", gameTitle: "Pong", endedAt: Date(timeIntervalSince1970: seconds),
                    durationSeconds: 5, modifierTitle: nil, participants: [
                        .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", outcome: .won),
                    ], metrics: []
                )
                return PersonalMatchRecord(record: record, controllerID: controllerID)
            }
            let newest = match(endedAt: 30)
            let oldest = match(endedAt: 10)
            let middle = match(endedAt: 20)
            for record in [newest, oldest, middle, oldest] {
                await coordinator.appendPersonalHistoryForTesting(record)
            }
            #expect(coordinator.personalHistory == [newest, middle, oldest])
        }
    }

    @Test func replayedCupHistoryIsChronologicalAndDeduplicated() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: ["PartyBox Controller", "--ui-testing", "--disable-effects"])
            )
            let controllerID = coordinator.client.controllerID
            func cup(endedAt seconds: TimeInterval) throws -> PersonalCupRecord {
                let record = CupRecord(
                    endedAt: Date(timeIntervalSince1970: seconds), gameIDs: ["pong"], matchRecordIDs: [],
                    standings: [
                        .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", kind: .human,
                              rank: 1, points: 8, eventWins: 1),
                    ]
                )
                return try #require(PersonalCupRecord(record: record, controllerID: controllerID))
            }
            let newer = try cup(endedAt: 20)
            let older = try cup(endedAt: 10)
            for record in [newer, older, older] {
                await coordinator.appendPersonalCupHistoryForTesting(record)
            }
            #expect(coordinator.personalCupHistory == [newer, older])
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func blockedPersonalWriteAllowsLayoutResetAndDeduplication(cup: Bool) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let phone = ControllerCoordinator(configuration: .init(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
            ]))
            await phone.start()
            let id = phone.client.controllerID
            let match = PersonalMatchRecord(record: MatchRecord(
                gameID: "pong", gameTitle: "Pong", endedAt: .distantPast, durationSeconds: 10,
                modifierTitle: nil, participants: [
                    .init(controllerID: id, displayName: "Ada", colorHex: "#32E6FF", outcome: .won),
                ], metrics: []
            ), controllerID: id)
            let trophy = try #require(PersonalCupRecord(record: CupRecord(
                endedAt: .distantPast, gameIDs: ["pong"], matchRecordIDs: [match.id],
                standings: [.init(controllerID: id, displayName: "Ada", colorHex: "#32E6FF",
                                  kind: .human, rank: 1, points: 8, eventWins: 1)]
            ), controllerID: id))
            let gate = CleanupGate()
            defer { gate.release() }
            phone.writeCheckpointForTesting = { await gate.wait() }
            let result: HostPresentation = cup ? .cupCompleted(trophy) : .matchCompleted(match)
            let payload = try PartyBoxWireCodec.encode(result)
            await phone.handleForTesting(.application(payload))
            try await waitUntil { gate.isWaiting }
            await phone.handleForTesting(.application(payload))
            let layout = try PartyBoxWireCodec.encode(HostPresentation.layout(.historyNavigation))
            await phone.handleForTesting(.application(layout))
            #expect(phone.layout == .historyNavigation)
            await phone.handleForTesting(.sessionReset)
            #expect(phone.layout == .lobby(.waiting))
            #expect(phone.personalHistory.isEmpty && phone.personalCupHistory.isEmpty)
            gate.release()
            await phone.drainPersonalHistoryForTesting()
            #expect(phone.personalHistory == (cup ? [] : [match]))
            #expect(phone.personalCupHistory == (cup ? [trophy] : []))
            await phone.stop()
        }
    }

    @Test(arguments: [false, true])
    func replacingBufferedConsumerRetainsResultsButDropsStaleLayouts(clearImmediately: Bool) async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let phone = ControllerCoordinator(configuration: .init(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
            ]))
            await phone.start()
            let initialLayout = phone.layout
            let id = phone.client.controllerID
            func match(at time: TimeInterval, drawn: Bool) -> PersonalMatchRecord {
                PersonalMatchRecord(record: MatchRecord(
                    gameID: "pong", gameTitle: "Pong", endedAt: Date(timeIntervalSince1970: time),
                    durationSeconds: 10, modifierTitle: nil, participants: [
                        .init(controllerID: id, displayName: "Ada", colorHex: "#32E6FF", outcome: drawn ? .draw : .won),
                    ], metrics: []
                ), controllerID: id)
            }
            let win = match(at: 10, drawn: false)
            let draw = match(at: 20, drawn: true)
            let cup = try #require(PersonalCupRecord(record: CupRecord(
                endedAt: .distantPast, gameIDs: ["pong"], matchRecordIDs: [win.id],
                standings: [.init(controllerID: id, displayName: "Ada", colorHex: "#32E6FF",
                                  kind: .human, rank: 1, points: 8, eventWins: 1)]
            ), controllerID: id))
            let results = try [HostPresentation.matchCompleted(win), .matchDrawn(draw), .cupCompleted(cup)]
                .map { try PartyBoxWireCodec.encode($0) }
            let layout = try PartyBoxWireCodec.encode(HostPresentation.layout(.historyNavigation))

            // No suspension until the real subscriber is replaced. The old stream is still full of pending events.
            phone.client.receiveApplicationForTesting(layout)
            for payload in results { phone.client.receiveApplicationForTesting(payload) }
            let retired = try #require(phone.replaceEventConsumerForTesting())
            if clearImmediately { await phone.clearPersonalHistory() }
            await retired.value
            await phone.drainPersonalHistoryForTesting()
            #expect(phone.layout == initialLayout)
            #expect(phone.personalHistory == (clearImmediately ? [] : [draw, win]))
            #expect(phone.personalCupHistory == (clearImmediately ? [] : [cup]))

            for payload in results { phone.client.receiveApplicationForTesting(payload) }
            phone.client.receiveApplicationForTesting(layout)
            try await waitUntil { phone.layout == .historyNavigation }
            await phone.drainPersonalHistoryForTesting()
            #expect(phone.personalHistory == (clearImmediately ? [] : [draw, win]))
            #expect(phone.personalCupHistory == (clearImmediately ? [] : [cup]))
            await phone.stop()
        }
    }

    @Test func controllerKeepsClearedMatchesAndCupsOutOfHistoryAfterRelaunch() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let historyURL = directory.appendingPathComponent("history.json")
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            let controllerID = ControllerID()
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--disable-effects", "--controller-id", controllerID.rawValue.uuidString,
            ])
            func match(endedAt seconds: TimeInterval) -> PersonalMatchRecord {
                PersonalMatchRecord(record: MatchRecord(
                    gameID: "pong", gameTitle: "Pong", endedAt: Date(timeIntervalSince1970: seconds),
                    durationSeconds: 5, modifierTitle: nil, participants: [
                        .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", outcome: .won),
                    ], metrics: []
                ), controllerID: controllerID)
            }
            func cup(endedAt seconds: TimeInterval) throws -> PersonalCupRecord {
                let record = CupRecord(
                    endedAt: Date(timeIntervalSince1970: seconds), gameIDs: ["pong"], matchRecordIDs: [],
                    standings: [
                        .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", kind: .human,
                              rank: 1, points: 3, eventWins: 1),
                    ]
                )
                return try #require(PersonalCupRecord(record: record, controllerID: controllerID))
            }
            let clearedMatch = match(endedAt: 20)
            let clearedCup = try cup(endedAt: 21)
            let missedMatch = match(endedAt: 10)
            let missedCup = try cup(endedAt: 11)
            let replay = try [HostPresentation.matchCompleted(clearedMatch), .cupCompleted(clearedCup)]
                .map { try PartyBoxWireCodec.encode($0) }
            let missed = try [HostPresentation.matchCompleted(missedMatch), .cupCompleted(missedCup)]
                .map { try PartyBoxWireCodec.encode($0) }
            let writer = ControllerCoordinator(defaults: defaults, configuration: configuration, historyFileURL: historyURL)
            await writer.appendPersonalHistoryForTesting(clearedMatch)
            await writer.appendPersonalCupHistoryForTesting(clearedCup)
            #expect(writer.personalHistory == [clearedMatch])
            #expect(writer.personalCupHistory == [clearedCup])
            await writer.clearPersonalHistory()
            #expect(writer.personalHistory.isEmpty)
            #expect(writer.personalCupHistory.isEmpty)
            #expect(writer.historyPersistenceError == nil)

            let reader = ControllerCoordinator(defaults: defaults, configuration: configuration, historyFileURL: historyURL)
            await reader.start()
            for payload in replay { await reader.handleForTesting(.application(payload)) }
            await reader.drainPersonalHistoryForTesting()
            #expect(reader.personalHistory.isEmpty)
            #expect(reader.personalCupHistory.isEmpty)
            for payload in missed { await reader.handleForTesting(.application(payload)) }
            await reader.drainPersonalHistoryForTesting()
            #expect(reader.personalHistory == [missedMatch])
            #expect(reader.personalCupHistory == [missedCup])
            #expect(reader.historyPersistenceError == nil)
            await reader.stop()
        }
    }

    @Test func controllerDiagnosticsExportPropagatesFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--disable-effects", "--fail-diagnostics-export",
                ]),
                diagnosticsExporter: { _ in throw InjectedDiagnosticsError.failed }
            )

            await #expect(throws: InjectedDiagnosticsError.self) {
                try await coordinator.makeRedactedDiagnosticsFile()
            }
            await coordinator.stop()
        }
    }

    @Test func controllerDiagnosticsExportUsesTheDefaultExporter() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: .init(arguments: [
                    "PartyBox Controller", "--ui-testing", "--disable-effects",
                ])
            )
            let export = try await coordinator.makeRedactedDiagnosticsFile()
            defer { try? FileManager.default.removeItem(at: export.url) }

            #expect(FileManager.default.fileExists(atPath: export.url.path))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let report = try decoder.decode(
                ControllerCoordinator.DiagnosticsReport.self,
                from: Data(contentsOf: export.url)
            )
            #expect(report.role == "controller")

            await export.release()
            await coordinator.stop()
        }
    }

    @Test func successfulMatchPersistenceDoesNotHideACupPersistenceFailure() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let historyURL = directory.appendingPathComponent("history.json")
            let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let controllerID = ControllerID()
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--disable-effects",
                "--controller-id", controllerID.rawValue.uuidString,
            ])
            let cupURL = directory.appendingPathComponent("cups-\(controllerID.rawValue.uuidString)-v1.json")
            try FileManager.default.createDirectory(at: cupURL, withIntermediateDirectories: false)
            let coordinator = ControllerCoordinator(
                defaults: defaults,
                configuration: configuration,
                historyFileURL: historyURL
            )
            let cup = CupRecord(
                endedAt: Date(timeIntervalSince1970: 20),
                gameIDs: ["pong"],
                matchRecordIDs: [],
                standings: [
                    .init(
                        controllerID: controllerID,
                        displayName: "Ada",
                        colorHex: "#32E6FF",
                        kind: .human,
                        rank: 1,
                        points: 3,
                        eventWins: 1
                    ),
                ]
            )
            let personalCup = try #require(PersonalCupRecord(record: cup, controllerID: controllerID))
            await coordinator.appendPersonalCupHistoryForTesting(personalCup)
            #expect(coordinator.cupHistoryPersistenceError != nil)

            let match = MatchRecord(
                gameID: "pong",
                gameTitle: "Pong",
                endedAt: Date(timeIntervalSince1970: 21),
                durationSeconds: 5,
                modifierTitle: nil,
                participants: [
                    .init(controllerID: controllerID, displayName: "Ada", colorHex: "#32E6FF", outcome: .won),
                ],
                metrics: []
            )
            await coordinator.appendPersonalHistoryForTesting(
                PersonalMatchRecord(record: match, controllerID: controllerID)
            )

            #expect(coordinator.matchHistoryPersistenceError == nil)
            #expect(coordinator.cupHistoryPersistenceError != nil)
            #expect(coordinator.historyPersistenceError?.contains("Party Cup") == true)
        }
    }

    @Test func sessionAndGameLayoutChangesClearPresentationAndNeutralizeInput() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "menu", "--disable-effects",
            ])
            let coordinator = ControllerCoordinator(configuration: configuration)
            let gameScreen = ControllerScreen(
                accessibilityID: "controller.layout.test",
                accentColorHex: "#32E6FF",
                components: [.axisSurface(.init(id: "axis", binding: .twoDimensional, instruction: "Move"))]
            )
            let gameLayout = PartyBoxCore.ControllerLayout.game(.init(
                gameID: "test", payload: try PartyBoxWireCodec.encode(gameScreen)
            ))
            let gamePresentation = try PartyBoxWireCodec.encode(HostPresentation.layout(gameLayout))
            let renamed = PlayerInfo(id: PlayerID(0), displayName: "Renamed", colorHex: "#32E6FF")
            let rosterPresentation = try PartyBoxWireCodec.encode(HostPresentation.roster([renamed]))

            await coordinator.start()
            coordinator.client.setInput(axisX: 0.8, axisY: -0.4, buttons: .primary)
            await coordinator.handleForTesting(.application(gamePresentation))

            #expect(coordinator.client.inputAxisX == 0)
            #expect(coordinator.client.inputAxisY == 0)
            #expect(coordinator.client.inputButtons.isEmpty)
            #expect(coordinator.controllerScreen == gameScreen)

            await coordinator.handleForTesting(.application(rosterPresentation))
            #expect(coordinator.currentPlayer?.displayName == "Renamed")

            await coordinator.handleForTesting(.sessionReset)
            #expect(coordinator.layout == .lobby(.waiting))
            #expect(coordinator.controllerScreen == nil)
            #expect(coordinator.roster.isEmpty)
            await coordinator.stop()
        }
    }

    @Test func axisSurfaceUsesTheRenderedKnobTrackForDragMapping() {
        let extent: CGFloat = 300
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 0, extent: extent) == -1)
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 35, extent: extent) == -1)
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 150, extent: extent) == 0)
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 265, extent: extent) == 1)
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 300, extent: extent) == 1)
        #expect(AxisSurfaceGeometry.normalizedCoordinate(location: 20, extent: 40) == 0)
    }

    @Test func swipePadTurnsOnceTheFingerTravelsAndOneStrokeCanTurnTwice() {
        var tracker = SwipeGestureInterpreter.DirectionTracker()
        #expect(tracker.update(to: CGPoint(x: 100, y: 100)) == nil)
        #expect(tracker.update(to: CGPoint(x: 110, y: 104)) == nil)
        #expect(tracker.update(to: CGPoint(x: 130, y: 104)) == "right")
        #expect(tracker.update(to: CGPoint(x: 160, y: 106)) == nil, "Same direction in one stroke is not resent")
        #expect(tracker.update(to: CGPoint(x: 162, y: 70)) == "up", "Screen y grows downward")
        tracker.end()
        #expect(tracker.update(to: CGPoint(x: 0, y: 0)) == nil)
        #expect(tracker.update(to: CGPoint(x: 0, y: 30)) == "down")
        #expect(tracker.update(to: CGPoint(x: -30, y: 30)) == "left")
    }

    @Test func headingSwipesAimAFullStickAndATapReleasesIt() throws {
        var tracker = SwipeGestureInterpreter.HeadingTracker()
        #expect(tracker.update(to: CGPoint(x: 50, y: 50)) == nil)
        let swiped = tracker.update(to: CGPoint(x: 50, y: 20))
        let aim = try #require(swiped)
        #expect(abs(aim.x) < 0.000_1)
        #expect(abs(aim.y - 1) < 0.000_1)
        #expect(tracker.end() == false)

        _ = tracker.update(to: CGPoint(x: 10, y: 10))
        _ = tracker.update(to: CGPoint(x: 13, y: 12))
        #expect(tracker.end() == true)
    }

    @Test func relativeSwipesNudgeTheStickLikeATrackpadCursor() {
        let nudged = SwipeGestureInterpreter.relativeAxis(current: 0, delta: 50, extent: 320)
        #expect(nudged > 0 && nudged < 1)
        #expect(SwipeGestureInterpreter.relativeAxis(current: 0.9, delta: 400, extent: 320) == 1)
        #expect(SwipeGestureInterpreter.relativeAxis(current: -0.9, delta: -400, extent: 320) == -1)
        #expect(SwipeGestureInterpreter.relativeAxis(current: 0.3, delta: 0, extent: 320) == 0.3)
        #expect(SwipeGestureInterpreter.relativeAxis(current: 0.3, delta: 10, extent: 0) == 0.3)
    }

    @Test func directionGamesUseTheThumbStickOnlyInTheDefaultTouchStyle() {
        #expect(AxisTouchBehavior(swipe: .heading, swipeControlsEnabled: false) == .thumbStick)
        #expect(AxisTouchBehavior(swipe: .heading, swipeControlsEnabled: true) == .heading)
        for position in [AxisSwipeStyle.relative, nil] {
            #expect(AxisTouchBehavior(swipe: position, swipeControlsEnabled: false) == .absolute)
            #expect(AxisTouchBehavior(swipe: position, swipeControlsEnabled: true) == .relative)
        }
    }

    @Test func padsThatSetAPlaceLookDifferentFromPadsThatSteer() {
        func style(_ binding: AxisBinding, _ swipe: AxisSwipeStyle?) -> AxisPadStyle {
            .init(.init(id: "pad", binding: binding, instruction: "DRAG", swipe: swipe))
        }
        #expect(style(.horizontal, nil) == .track, "Four-Way Pong")
        #expect(style(.twoDimensional, .relative) == .arena, "Last Light")
        #expect(style(.twoDimensional, .heading) == .direction)
    }

    @Test func thumbStickCentersWhereTheThumbLandsAndKeepsDiagonalsEven() {
        var stick = ThumbStickTracker()
        let landed = stick.update(to: CGPoint(x: 20, y: 200), screen: nil)
        #expect(landed.x == 0 && landed.y == 0, "Touching down never moves the player")

        let right = stick.update(to: CGPoint(x: 20 + ThumbStickTracker.radius / 2, y: 200), screen: nil)
        #expect(right.x == 0.5 && right.y == 0)
        let diagonal = stick.update(to: CGPoint(x: 50, y: 170), screen: nil)
        #expect(diagonal.x == 0.5 && diagonal.y == 0.5, "Screen y grows downward")

        stick.end()
        #expect(stick.center == nil)
        let landedAgain = stick.update(to: CGPoint(x: 300, y: 40), screen: nil)
        #expect(landedAgain.x == 0 && landedAgain.y == 0)
        #expect(stick.center == CGPoint(x: 300, y: 40))
    }

    @Test func thumbStickCenterTrailsALongDragSoReversingIsImmediate() {
        let radius = ThumbStickTracker.radius
        var stick = ThumbStickTracker()
        _ = stick.update(to: .zero, screen: nil)
        let far = stick.update(to: CGPoint(x: radius * 3, y: 0), screen: nil)
        #expect(far.x == 1 && far.y == 0)
        #expect(stick.center == CGPoint(x: radius * 2, y: 0))
        let reversed = stick.update(to: CGPoint(x: radius * 1.5, y: 0), screen: nil)
        #expect(reversed.x == -0.5)

        stick.end()
        _ = stick.update(to: .zero, screen: nil)
        let corner = stick.update(to: CGPoint(x: 300, y: 300), screen: nil)
        #expect(abs(corner.x - 0.707_1) < 0.001 && abs(corner.y + 0.707_1) < 0.001, "Full strength is a circle")
    }

    @Test func thumbStickUsesSafeAreaWithContinuousMinimumTravelAcrossInsets() {
        let safe = CGRect(x: 0, y: 50, width: 320, height: 400)
        for (start, end, expected) in [(80.0, 58.0, 1.0), (420, 442, -1), (52, 51, 0.1),
                                       (50, 49, 0.1), (48, 47, 0.1), (48, 38, 1), (456, 466, -1)] {
            var stick = ThumbStickTracker()
            _ = stick.update(to: CGPoint(x: 100, y: start), screen: safe)
            let value = stick.update(to: CGPoint(x: 100, y: end), screen: safe)
            #expect(value.y == Float(expected))
        }
    }

    @Test func thumbStickReachesFullStrengthBesideTheScreenEdge() {
        // A 345-point pad inset 24 points from the sides of a 393-point screen.
        let screen = CGRect(x: -24, y: -300, width: 393, height: 852)
        var stick = ThumbStickTracker()
        let landed = stick.update(to: CGPoint(x: 6, y: 125), screen: screen)
        #expect(landed.x == 0 && landed.y == 0, "Touching down never moves the player")
        let halfway = stick.update(to: CGPoint(x: -5, y: 125), screen: screen)
        #expect(halfway.x == -0.5)
        for x in [-16.0, -24.0] {
            let full = stick.update(to: CGPoint(x: x, y: 125), screen: screen)
            #expect(full.x == -1 && full.y == 0)
        }
        #expect(stick.center == CGPoint(x: 6, y: 125), "Pressing against the edge does not drag the center")

        let diagonal = stick.update(to: CGPoint(x: -5, y: 114), screen: screen)
        #expect(abs(diagonal.x + diagonal.y) < 0.000_1, "Diagonals stay true beside an edge")
        #expect(abs(diagonal.x + 0.353_6) < 0.001)
        let away = stick.update(to: CGPoint(x: 36, y: 125), screen: screen)
        #expect(away.x == 0.5, "Travel is unchanged where there is room")

        stick.end()
        _ = stick.update(to: CGPoint(x: 345, y: 125), screen: screen)
        let right = stick.update(to: CGPoint(x: 361, y: 125), screen: screen)
        #expect(right.x == 1, "The far side of the pad works too")
    }

    @Test func thumbStickKeepsItsHeadingAllTheWayToTheScreenEdge() {
        let screen = CGRect(x: 0, y: 0, width: 393, height: 852)
        var stick = ThumbStickTracker()
        _ = stick.update(to: CGPoint(x: 24, y: 400), screen: screen)
        for travel in [8.0, 16, 23] {
            let aim = stick.update(to: CGPoint(x: 24 - travel, y: 400 - travel), screen: screen)
            #expect(abs(aim.x + aim.y) < 0.000_1, "A straight diagonal does not bend")
        }
    }

    @Test func thumbStickReachesFullStrengthAfterItsCenterTrailsToTheScreenEdge() throws {
        let screen = CGRect(x: 0, y: 0, width: 393, height: 852)
        var stick = ThumbStickTracker()
        _ = stick.update(to: CGPoint(x: 30, y: 300), screen: screen)
        _ = stick.update(to: CGPoint(x: 8, y: 520), screen: screen)
        let center = try #require(stick.center)
        #expect(center.x < 15, "The long drag carried the center beside the edge")
        let outward = stick.update(to: CGPoint(x: 2, y: center.y), screen: screen)
        #expect(outward.x == -1 && outward.y == 0)
    }

    @Test func touchStyleOnlyAppliesToSteeringSurfaces() {
        let pad = ControllerScreen(accessibilityID: "pad", accentColorHex: "#32E6FF", components: [
            .directionPad(.init(id: "snake.direction", instruction: "TURN")),
        ])
        let flap = ControllerScreen(accessibilityID: "flap", accentColorHex: "#32E6FF", components: [
            .actionButton(.init(id: "sky.flap", label: "FLAP", route: .game("sky.flap"))),
        ])
        let steering = ControllerScreen(accessibilityID: "stick", accentColorHex: "#32E6FF", components: [
            .axisSurface(.init(id: "stick", binding: .twoDimensional, instruction: "DRAG")),
        ])
        #expect(SwipeGestureInterpreter.offersTouchStyle(steering))
        #expect(!SwipeGestureInterpreter.offersTouchStyle(pad))
        #expect(!SwipeGestureInterpreter.offersTouchStyle(flap))
    }

    @Test func gameplayPressFiresOnTouchDownAndResetsAfterCancellation() {
        var press = GameplayPressState()
        let firstPress = press.handle(.began)
        let moved = press.handle(.moved)
        let duplicate = press.handle(.began)
        let cancelled = press.handle(.cancelled)
        #expect(firstPress && !moved && !duplicate && !cancelled)
        #expect(!press.isPressed)
        let nextPress = press.handle(.began)
        let ended = press.handle(.ended)
        #expect(nextPress && !ended)
        #expect(!press.isPressed)
    }

    @Test func selectingSteeringSourceClearsOutgoingAimAndPreservesTheTouchStyle() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            try await verifySteeringSourceOwnership()
        }
    }

    private func verifySteeringSourceOwnership() async throws {
        let suiteName = "PartyBoxControllerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sampler = TestMotionSampler()
        let coordinator = ControllerCoordinator(
            defaults: defaults,
            configuration: .init(arguments: ["PartyBox Controller", "--ui-testing", "--scenario", "bumper-brawl-swipe"]),
            motionSampler: sampler
        )
        await coordinator.start()
        #expect(coordinator.steeringSource == .touch)
        #expect(coordinator.swipeControlsEnabled)
        coordinator.setTouchAxes(axisX: -0.5, axisY: 1)
        let press = coordinator.gamePress(id: "bumper.dash", gameID: "bumper-brawl")
        #expect(press.steering == .init(axisX: -0.5, axisY: 1))

        let gestureGeneration = coordinator.touchGestureGeneration
        coordinator.steeringSource = .motion
        #expect(coordinator.touchGestureGeneration != gestureGeneration)
        #expect(coordinator.client.inputAxisX == 0)
        #expect(coordinator.client.inputAxisY == 0)
        #expect(sampler.isActive)
        coordinator.setTouchAxes(axisX: -1, axisY: 1)
        #expect(coordinator.client.inputAxisX == 0)
        #expect(coordinator.client.inputAxisY == 0)
        sampler.emit(.orientation(.identity))
        #expect(coordinator.client.inputFlags.contains(.motionAvailable))

        coordinator.steeringSource = .touch
        #expect(!sampler.isActive)
        #expect(coordinator.swipeControlsEnabled)
        #expect(!coordinator.client.inputFlags.contains(.motionAvailable))
        coordinator.setTouchAxes(axisX: 0.75, axisY: 0)
        #expect(coordinator.client.inputAxisX == 0.75)
        #expect(press.steering?.axisX == -0.5)
        #expect(coordinator.gamePress(id: "sky.flap", gameID: "sky-hop").steering == nil)
        await coordinator.stop()
    }

    @Test func motionRetryDelayBacksOffAndCaps() {
        #expect(ControllerCoordinator.motionRetryDelay(failureCount: 1) == .seconds(1))
        #expect(ControllerCoordinator.motionRetryDelay(failureCount: 2) == .seconds(2))
        #expect(ControllerCoordinator.motionRetryDelay(failureCount: 3) == .seconds(4))
        #expect(ControllerCoordinator.motionRetryDelay(failureCount: 5) == .seconds(16))
        #expect(ControllerCoordinator.motionRetryDelay(failureCount: 20) == .seconds(16))
    }

    @Test func motionRetryBackoffRequiresSustainedRecovery() {
        var backoff = ControllerCoordinator.MotionRetryBackoff()

        #expect(backoff.recordFailure() == .seconds(1))
        backoff.recordSuccessfulSample()
        #expect(backoff.recordFailure() == .seconds(2))

        for _ in 0..<ControllerCoordinator.MotionRetryBackoff.recoverySampleThreshold {
            backoff.recordSuccessfulSample()
        }

        #expect(backoff.failureCount == 0)
        #expect(backoff.recordFailure() == .seconds(1))
    }

    @Test func repeatedLayoutPreservesTouchAndSessionResetReleasesHeldControls() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let phone = ControllerCoordinator(configuration: .init(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "paddle-bottom", "--disable-effects",
            ]))
            await phone.start()
            let payload = try PartyBoxWireCodec.encode(HostPresentation.layout(phone.layout))
            let generation = phone.touchGestureGeneration
            phone.client.setInput(axisX: 0.5, axisY: 0.2, buttons: .primary)
            await phone.handleForTesting(.application(payload))
            #expect(phone.touchGestureGeneration == generation)
            #expect(phone.client.inputAxisX == 0.5 && phone.client.inputButtons == .primary)
            await phone.handleForTesting(.sessionReset)
            #expect(phone.controllerScreen == nil && phone.roster.isEmpty)
            #expect(phone.touchGestureGeneration != generation)
            #expect(phone.client.inputButtons.isEmpty && phone.client.inputAxisX == 0)
            await phone.stop()
        }
    }

    @Test func passiveLayoutRefreshDoesNotNeutralizeTouchInput() async {
        await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let coordinator = ControllerCoordinator(configuration: .init(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "paddle-bottom",
                "--disable-effects",
            ]))
            await coordinator.start()
            coordinator.client.setAxes(axisX: 0.7, axisY: -0.3)

            coordinator.refreshMotionCaptureForTesting()

            #expect(coordinator.client.inputAxisX == 0.7)
            #expect(coordinator.client.inputAxisY == -0.3)
            await coordinator.stop()
        }
    }

    @Test func transientMissingMotionSamplesRequireAConsecutiveFailureBurst() {
        var tolerance = ControllerCoordinator.MotionSampleTolerance()

        let firstMissingSampleFailed = tolerance.recordMissingSample()
        let secondMissingSampleFailed = tolerance.recordMissingSample()
        #expect(!firstMissingSampleFailed)
        #expect(!secondMissingSampleFailed)
        tolerance.recordSuccessfulSample()
        let firstMissingSampleAfterRecoveryFailed = tolerance.recordMissingSample()
        let secondMissingSampleAfterRecoveryFailed = tolerance.recordMissingSample()
        let thirdMissingSampleAfterRecoveryFailed = tolerance.recordMissingSample()
        #expect(!firstMissingSampleAfterRecoveryFailed)
        #expect(!secondMissingSampleAfterRecoveryFailed)
        #expect(thirdMissingSampleAfterRecoveryFailed)
    }

    @Test func spectatorTallyRefreshKeepsDeviceCueUntilControlsChange() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let phone = ControllerCoordinator(configuration: .init(arguments: [
                "PartyBox Controller", "--ui-testing", "--scenario", "spectator",
            ]))
            await phone.start()
            phone.deviceEffectsEnabled = true
            let game = GameDescriptor(
                id: "pong", title: "Pong", summary: "Winner stays", minimumPlayers: 1, maximumPlayers: 4,
                modifiers: [.init(id: "fast-ball", title: "Fast Ball", detail: "+25% initial speed")]
            )
            let updated = SpectatorScreenFactory.make(game: game, state: .init(
                role: .waiting(position: 2), choices: game.modifiers, tallies: ["fast-ball": 1], selection: nil
            ))
            let layout = HostPresentation.layout(.game(.init(gameID: game.id, payload: try PartyBoxWireCodec.encode(updated))))
            let cue = DeviceCue(colorHex: "#FF375F")
            let generation = phone.touchGestureGeneration
            await phone.handleForTesting(.application(try PartyBoxWireCodec.encode(HostPresentation.deviceCue(cue))))
            await phone.handleForTesting(.application(try PartyBoxWireCodec.encode(layout)))
            #expect(phone.controllerScreen == updated)
            #expect(phone.touchGestureGeneration == generation)
            #expect(phone.currentDeviceCue == cue)

            let paddle = ControllerScreen(accessibilityID: "paddle", accentColorHex: "#32E6FF", components: [
                .axisSurface(.init(id: "track", binding: .horizontal, instruction: "DRAG")),
            ])
            let active = HostPresentation.layout(.game(.init(gameID: game.id, payload: try PartyBoxWireCodec.encode(paddle))))
            await phone.handleForTesting(.application(try PartyBoxWireCodec.encode(active)))
            #expect(phone.touchGestureGeneration != generation)
            #expect(phone.currentDeviceCue == nil)
            await phone.stop()
        }
    }

    @Test func deviceCueHapticsRemainIndependentFromScreenEffects() {
        let policy = ControllerCoordinator.deviceCueDeliveryPolicy(
            effectsGloballyDisabled: false,
            deviceEffectsEnabled: false,
            hapticsEnabled: true,
            containsHaptic: true
        )

        #expect(policy.playsHaptic)
        #expect(!policy.presentsColor)
        #expect(ControllerCoordinator.deviceCueDeliveryPolicy(
            effectsGloballyDisabled: true,
            deviceEffectsEnabled: true,
            hapticsEnabled: true,
            containsHaptic: true
        ) == .init(playsHaptic: false, presentsColor: false))
    }

    @Test func stoppedCoordinatorCannotInstallHistoryLoadedDuringStart() async throws {
        try await withDependencies {
            $0.continuousClock = ContinuousClock()
        } operation: {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let historyURL = directory.appendingPathComponent("history.json")
            defer { try? FileManager.default.removeItem(at: directory) }
            let controllerUUID = UUID()
            let configuration = ControllerLaunchConfiguration(arguments: [
                "PartyBox Controller", "--controller-id", controllerUUID.uuidString,
                "--disable-effects",
            ])
            let writer = ControllerCoordinator(configuration: configuration, historyFileURL: historyURL)
            let record = PersonalMatchRecord(record: MatchRecord(
                gameID: "pong",
                gameTitle: "Pong",
                endedAt: Date(timeIntervalSince1970: 10),
                durationSeconds: 5,
                modifierTitle: nil,
                participants: [
                    .init(
                        controllerID: writer.client.controllerID,
                        displayName: "Ada",
                        colorHex: "#32E6FF",
                        outcome: .won
                    ),
                ],
                metrics: []
            ), controllerID: writer.client.controllerID)
            await writer.appendPersonalHistoryForTesting(record)

            let reader = ControllerCoordinator(configuration: configuration, historyFileURL: historyURL)
            let gate = CleanupGate()
            reader.setStartLoadCheckpointForTesting { await gate.wait() }
            let start = Task { await reader.start() }
            defer {
                gate.release()
                start.cancel()
            }
            try await waitUntil { gate.isWaiting }

            await reader.stop()
            gate.release()
            await start.value

            #expect(reader.personalHistory.isEmpty)
            #expect(reader.personalCupHistory.isEmpty)
            #expect(reader.layout == .lobby(.waiting))
        }
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }
}
