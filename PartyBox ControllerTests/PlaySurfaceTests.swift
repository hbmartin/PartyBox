import CoreGraphics
import Dependencies
import Foundation
import PartyBoxCore
import Testing
@testable import PartyBox_Controller

@MainActor
struct PlaySurfaceTests {
    let stick = AxisSurfaceComponent(id: "stick", binding: .twoDimensional, instruction: "", swipe: .heading)
    let dash = ActionButtonComponent(id: "button", label: "DASH", route: .game("dash"))
    let pad = DirectionPadComponent(id: "pad", instruction: "")

    @Test func fixturesChooseOnlySupportedLayouts() throws {
        let suite = "PlaySurfaceTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func mode(_ scenario: String) throws -> PlayMode? {
            let controller = withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                ControllerCoordinator(
                    defaults: defaults, configuration: .init(arguments: ["PartyPad", "--ui-testing", "--scenario", scenario])
                )
            }
            let screen = try #require(controller.controllerScreen)
            return PlayMode(screen, arrows: controller.arrowPadEnabled)
        }
        for name in ["paint-rush", "hot-fuse", "cash-chase"] {
            guard case .stick(_, nil) = try mode(name) else { Issue.record("Expected a stick for \(name)"); continue }
        }
        for name in ["last-light", "paddle-bottom"] {
            guard case .place = try mode(name) else { Issue.record("Expected a place pad for \(name)"); continue }
        }
        guard case .stick(_, .some) = try mode("bumper-brawl"),
              case .swipe = try mode("snake-pit"),
              case .arrows = try mode("snake-pit-arrows"),
              case .tap = try mode("sky-hop") else {
            Issue.record("Wrong press or direction layout")
            return
        }
        #expect(try mode("spectator") == nil)
        #expect(try mode("pong-bench") == nil)
        for extra in [ScreenComponent.directionPad(pad), .axisSurface(stick),
                      .actionButton(.init(id: "reaction", label: "!", route: .spectatorReaction))] {
            let screen = ControllerScreen(accessibilityID: "mixed", accentColorHex: "#000000",
                                          components: [.axisSurface(stick), extra])
            #expect(PlayMode(screen, arrows: false) == nil)
        }
    }

    private func send(
        _ input: inout PlaySurfaceInterpreter, _ id: Int, _ phase: GameplayTouchSurface.Phase,
        _ x: CGFloat = 100, _ y: CGFloat = 120, at timestamp: Double = 0
    ) -> PlaySurfaceInterpreter.Output? {
        input.handle(id, phase, at: CGPoint(x: x, y: y),
                     bounds: CGRect(x: 0, y: 0, width: 400, height: 800),
                     pad: CGRect(x: 30, y: 200, width: 340, height: 400), current: (0, 0), timestamp: timestamp)
    }

    @Test func steeringFingerOwnsTheStickUntilReleaseOrCancellation() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        #expect(send(&input, 1, .began) == .axes(0, 0))
        #expect(input.edges == [.press])
        #expect(send(&input, 1, .moved, 130) == .axes(0.5, 0))
        #expect(send(&input, 2, .began) == .press("dash"))
        #expect(input.edges == [.firmPress])
        #expect(send(&input, 2, .moved) == nil)
        #expect(send(&input, 1, .moved, 160) == .axes(1, 0))
        #expect(input.edges == [.fullTilt])
        #expect(send(&input, 1, .ended) == .axes(0, 0))
        #expect(input.edges.isEmpty)
        #expect(send(&input, 2, .moved) == nil)
        #expect(send(&input, 3, .began) == .axes(0, 0))
        #expect(send(&input, 3, .cancelled) == .axes(0, 0))
        var solo = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&solo, 1, .began)
        #expect(send(&solo, 2, .began) == nil)
    }

    @Test func motionAndTapGamesPressOnEveryTouchDown() {
        for mode in [PlayMode.stick(stick, dash), .tap(dash)] {
            var input = PlaySurfaceInterpreter(mode: mode, trackpad: false, motion: true)
            for id in 1...3 {
                #expect(send(&input, id, .began) == .press("dash"))
                #expect(send(&input, id, .moved) == nil)
                #expect(send(&input, id, .ended) == nil)
            }
        }
    }

    @Test func swipeFingersKeepIndependentAnchors() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began)
        #expect(input.edges == [.press])
        _ = send(&input, 2, .began, 300, 500)
        #expect(send(&input, 1, .moved, 140) == .turn("pad", "right"))
        #expect(input.edges == [.direction])
        _ = send(&input, 1, .cancelled)
        #expect(send(&input, 2, .moved, 300, 450) == .turn("pad", "up"))
        #expect(send(&input, 1, .moved, 100) == nil)
    }

    @Test func placeClampsToTheDrawnAreaAndPersists() {
        let axis = AxisSurfaceComponent(id: "place", binding: .twoDimensional, instruction: "")
        var input = PlaySurfaceInterpreter(mode: .place(axis), trackpad: false, motion: false)
        #expect(send(&input, 1, .began, 3, 30) == .axes(-1, 1))
        #expect(send(&input, 2, .began, 200, 400) == nil)
        #expect(send(&input, 1, .moved, 200, 400) == .axes(0, 0))
        #expect(send(&input, 1, .moved, 390, 750) == .axes(1, -1))
        #expect(send(&input, 1, .ended) == nil)
    }

    @Test func chevronsAcceptTapsWithoutSwallowingSwipes() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        for target in TurnTarget.allCases {
            let p = target.center(in: CGRect(x: 0, y: 0, width: 400, height: 800))
            _ = send(&input, 1, .began, p.x, p.y)
            #expect(send(&input, 1, .ended, p.x, p.y) == .turn("pad", target.rawValue))
            _ = send(&input, 1, .began, p.x, p.y)
            #expect(send(&input, 1, .cancelled, p.x, p.y) == nil)
            _ = send(&input, 1, .began, p.x, p.y)
            #expect(send(&input, 1, .moved, p.x + 30, p.y) == .turn("pad", "right"))
            #expect(send(&input, 1, .ended, p.x, p.y) == nil)
        }
    }

    @Test func chevronTapToleratesRollAgainstTheArrow() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 320)
        #expect(send(&input, 1, .moved, 200, 328) == nil)
        #expect(send(&input, 1, .ended, 200, 330) == .turn("pad", "up"))
    }

    @Test func chevronTapCanRollPastTargetBoundary() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 300)
        #expect(send(&input, 1, .ended, 200, 290) == .turn("pad", "up"))
    }

    @Test func chevronFlickPrefersTravelOverThePrintedArrow() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 320)
        #expect(send(&input, 1, .ended, 215, 320) == .turn("pad", "right"))
        _ = send(&input, 2, .began, 200, 320)
        #expect(send(&input, 2, .moved, 188, 320) == .turn("pad", "left"))
        #expect(send(&input, 2, .ended, 200, 320) == nil)
    }

    @Test func regrippingDuringSwipeStopDoesNotDash() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began)
        _ = send(&input, 1, .moved, 160)
        _ = send(&input, 1, .ended)
        _ = send(&input, 2, .began, 4)
        _ = send(&input, 3, .began)
        #expect(send(&input, 4, .began, 396) == nil)
        #expect(send(&input, 3, .ended) == .axes(0, 0))
        #expect(send(&input, 4, .moved, 384) == nil)
        #expect(send(&input, 4, .ended, 396) == nil)
    }

    @Test func restingGripAllowsSwipeStopAndStandaloneBezelTap() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began)
        _ = send(&input, 1, .moved, 160)
        _ = send(&input, 1, .ended)
        _ = send(&input, 2, .began, 4)
        _ = send(&input, 3, .began)
        #expect(send(&input, 3, .ended) == .axes(0, 0))
        _ = send(&input, 2, .ended, 4)
        _ = send(&input, 4, .began, 4)
        #expect(send(&input, 4, .ended, 4) == .axes(0, 0))
    }

    @Test func restingEdgeThumbKeepsSteeringThroughDash() {
        for trackpad in [false, true] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: trackpad, motion: false)
            _ = send(&input, 1, .began, 5)
            _ = send(&input, 2, .began)
            #expect(send(&input, 2, .ended) == (trackpad ? .axes(0, 0) : .press("dash")))
            #expect(send(&input, 1, .moved, 65) == .axes(1, 0))
            #expect(send(&input, 3, .began) == .press("dash"))
        }
    }

    @Test func twoDriftingGripsYieldToTheSteeringThumb() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        for (finger, x) in [(1, CGFloat(3)), (2, CGFloat(393))] {
            #expect(send(&input, finger, .began, x) == nil)
            #expect(send(&input, finger, .moved, x + 4) == nil)
        }
        #expect(send(&input, 3, .began) == .axes(0, 0))
        #expect(send(&input, 3, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 1, .ended) == nil)
        #expect(send(&input, 2, .cancelled) == nil)
        #expect(send(&input, 4, .began) == .press("dash"))
    }

    @Test(arguments: [CGFloat(200), CGFloat(396)])
    func gripAndStationaryThumbStillAllowDash(tapX: CGFloat) {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began)
        let bezel = tapX == 396
        #expect(send(&input, 3, .began, tapX) == (bezel ? nil : .press("dash")))
        #expect(send(&input, 3, .ended, tapX) == (bezel ? .press("dash") : nil))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func gripDriftToPhysicalEdgeDoesNotLockOutThumb() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 2)
        #expect(send(&input, 1, .moved, 0) == nil)
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 1, .ended, 0) == nil)
    }

    @Test func shortOutwardPushIgnoresExistingGripAndAcceptsNewBezelDash() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began, 397)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .moved, 400) == nil)
        #expect(send(&input, 2, .ended, 400) == nil)
        #expect(send(&input, 3, .began, 397) == .press("dash"))
        #expect(send(&input, 3, .moved, 400) == nil)
        #expect(send(&input, 3, .ended, 400) == nil)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
    }

    @Test func oppositeBezelContactDoesNotPromoteAStationaryThumb() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .began) == .press("dash"))
        #expect(send(&input, 3, .began, 396) == .press("dash"))
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func freshBezelDragCanSteerAfterShortPushEnds() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 1, .moved, 0)
        _ = send(&input, 2, .began)
        _ = send(&input, 1, .ended, 0)
        #expect(send(&input, 3, .began, 396) == nil)
        #expect(send(&input, 3, .moved, 336) == .axes(-1, 0))
        #expect(send(&input, 2, .ended) == nil)
    }

    @Test func buttonlessThumbImmediatelyCentersShortPush() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 1, .ended, 0) == nil)
        #expect(send(&input, 2, .moved, 130) == .axes(0.5, 0))
    }

    @Test func rollingBezelDashPreservesShortPushUntilDeliberateDrag() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 1, .moved, 0)
        #expect(send(&input, 2, .began, 396) == .press("dash"))
        #expect(send(&input, 2, .moved, 386) == nil)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .moved, 336) == .axes(-1, 0))
        #expect(send(&input, 1, .ended, 0) == nil)
    }

    @Test func diagonalPushCanReachGlassBetweenTenAndTwelvePoints() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began)
        _ = send(&input, 3, .began, 394)
        #expect(send(&input, 3, .moved, 400, 112) == .axes(0.6, 0.8))
        #expect(send(&input, 3, .ended, 400, 112) == .axes(0, 0))
    }

    @Test func shortPushWithRestingThumbSurvivesDashDriftAndReplant() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 8)
        _ = send(&input, 2, .began)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .moved, 106) == nil)
        #expect(send(&input, 3, .began, 200) == .press("dash"))
        #expect(send(&input, 3, .ended, 200) == nil)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 1, .ended, 0) == .axes(0, 0))
        #expect(send(&input, 4, .began, 8) == nil)
        #expect(send(&input, 4, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func buttonlessTapLetsHeldPushResume() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 1, .moved, 0)
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 2, .ended) == .axes(-1, 0))
        #expect(send(&input, 1, .moved, 5) == .axes(0, 0))
    }

    @Test(arguments: [0.05, 0.2, 0.25])
    func shortChevronFlickLeavingTargetFollowsTravel(duration: Double) {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 340)
        #expect(send(&input, 1, .ended, 200, 349, at: duration) == .turn("pad", "down"))
    }

    @Test(arguments: [9, 10, 11] as [CGFloat])
    func slowChevronRollKeepsPrintedDirection(travel: CGFloat) {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 340, at: 1)
        #expect(send(&input, 1, .moved, 200, 340 + travel, at: 1.3) == nil)
        #expect(send(&input, 1, .ended, 200, 340 + travel, at: 1.4) == .turn("pad", "up"))
    }

    @Test func slowChevronDragStillTurnsAtTwelvePoints() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 340)
        #expect(send(&input, 1, .moved, 200, 352, at: 0.4) == .turn("pad", "down"))
        #expect(send(&input, 1, .ended, 200, 352, at: 0.5) == nil)
    }

    @Test(arguments: [0.1, 0.5])
    func bezelTapOrGripOutlivingSteering(duration: Double) {
        for swipe in [true, false] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: swipe, motion: false)
            _ = send(&input, 1, .began, 4)
            _ = send(&input, 2, .began)
            _ = send(&input, 3, .began, 396)
            _ = send(&input, 2, .moved, 160)
            _ = send(&input, 2, .ended, 160)
            #expect(send(&input, 3, .ended, 396, at: duration) == (duration < 0.25 ? .press("dash") : nil))
        }
    }

    @Test func pendingBezelTapSurvivesThumbStartingToSteer() {
        for swipe in [true, false] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: swipe, motion: false)
            _ = send(&input, 1, .began, 4)
            _ = send(&input, 2, .began)
            _ = send(&input, 3, .began, 396)
            #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
            #expect(send(&input, 3, .ended, 396) == .press("dash"))
            #expect(send(&input, 2, .moved, 220) == .axes(1, 0))
        }
    }

    @Test func heldRegripCannotDashDuringDrag() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began)
        _ = send(&input, 3, .began, 396)
        _ = send(&input, 2, .moved, 160)
        #expect(send(&input, 3, .ended, 396, at: 0.5) == nil)
        #expect(send(&input, 2, .moved, 130) == .axes(0.5, 0))
    }

    @Test func otherBezelResumesAfterPushAndThumbLift() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 8)
        _ = send(&input, 2, .began)
        _ = send(&input, 3, .began, 396)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 1, .ended, 0) == .axes(0, 0))
        #expect(send(&input, 2, .ended, at: 0.5) == nil)
        #expect(send(&input, 3, .moved, 400, at: 0.6) == .axes(1, 0))
    }

    @Test func shortPushAllowsPendingTapToDashOnce() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 8)
        _ = send(&input, 2, .began)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 2, .ended, at: 0.1) == .press("dash"))
        #expect(send(&input, 1, .ended, 0) == .axes(0, 0))
    }

    @Test func extendingPushNeverDashesForHeldThumb() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 8)
        _ = send(&input, 2, .began)
        _ = send(&input, 1, .moved, 0, at: 0.1)
        #expect(send(&input, 1, .moved, 68, at: 0.5) == .axes(1, 0))
        #expect(send(&input, 2, .ended, at: 0.6) == nil)
    }

    @Test func pendingDashSurvivesShortPushBecomingFullStroke() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 8)
        _ = send(&input, 2, .began)
        _ = send(&input, 1, .moved, 0)
        #expect(send(&input, 1, .moved, 68) == .steerAndPress(1, 0, "dash"))
        #expect(send(&input, 2, .ended) == nil)
    }

    @Test func buttonlessThumbRespondsImmediatelyAndIgnoresSlidingGrip() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 3, .began, 396)
        _ = send(&input, 1, .moved, 0)
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 3, .moved, 380) == nil)
        #expect(send(&input, 2, .moved, 103) == .axes(0.05, 0))
    }

    @Test func olderBezelThumbCanSwipeBesidePendingTap() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 2, .began)
        #expect(send(&input, 1, .moved, 17) == .steerAndPress(1, 0, "dash"))
    }

    @Test func newerBezelDragCommitsPendingDash() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began)
        _ = send(&input, 3, .began, 396)
        #expect(send(&input, 3, .moved, 336) == .steerAndPress(-1, 0, "dash"))
        #expect(send(&input, 2, .ended) == nil)
    }

    @Test func chevronRollAcrossBoundaryKeepsPrintedDirection() {
        var input = PlaySurfaceInterpreter(mode: .swipe(pad), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 340)
        #expect(send(&input, 1, .moved, 200, 348, at: 0.05) == nil)
        #expect(send(&input, 1, .ended, 200, 348, at: 0.2) == .turn("pad", "up"))
    }

    @Test func slidingAlongGlassDoesNotClaimSteering() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 1)
        #expect(send(&input, 1, .moved, 0, 126) == nil)
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func buttonlessTapJitterStillRestoresHeldPush() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 1, .moved, 0)
        _ = send(&input, 2, .began)
        #expect(send(&input, 2, .moved, 100.5) == nil)
        #expect(send(&input, 2, .ended, 100.5) == .axes(-1, 0))
    }

    @Test func releasingLongHeldGripKeepsSwipeHeading() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began)
        _ = send(&input, 1, .moved, 160)
        _ = send(&input, 1, .ended, 160)
        _ = send(&input, 2, .began, 4)
        _ = send(&input, 3, .began, 396, at: 0.5)
        #expect(send(&input, 2, .ended, 4, at: 0.6) == nil)
        #expect(send(&input, 3, .ended, 396, at: 1) == nil)
    }

    @Test func freshBezelTapStopsSwipeWithRegripStillDown() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 2, .began)
        _ = send(&input, 3, .began, 396)
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 2, .ended, 160) == nil)
        _ = send(&input, 4, .began, 4, at: 0.4)
        #expect(send(&input, 4, .ended, 4, at: 0.5) == .axes(0, 0))
        #expect(send(&input, 3, .ended, 396, at: 0.6) == nil)
    }

    @Test func simultaneousChevronReleasesKeepLastTurnAndStickReleasesDashFirst() {
        let mode = PlayMode.swipe(pad)
        var input = PlaySurfaceInterpreter(mode: mode, trackpad: false, motion: false)
        _ = send(&input, 1, .began, 200, 320)
        _ = send(&input, 2, .began, 290, 400)
        let turns = [2, 1].sorted(by: mode.releasesBefore).map { id in
            id == 1 ? send(&input, id, .ended, 200, 320) : send(&input, id, .ended, 290, 400)
        }
        #expect(turns == [.turn("pad", "up"), .turn("pad", "right")])
        #expect([1, 2].sorted(by: PlayMode.stick(stick, dash).releasesBefore) == [2, 1])
    }

    @Test func diagonalPushUsesTotalTravelNearGlass() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 3)
        guard case .axes(let x, let y) = send(&input, 1, .moved, 0, 116) else {
            Issue.record("Expected diagonal steering")
            return
        }
        #expect(x < 0 && y > 0)
    }

    @Test func rollingBezelTapKeepsRestingThumbAvailable() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 4)
        _ = send(&input, 2, .began)
        #expect(send(&input, 3, .began, 396) == nil)
        #expect(send(&input, 3, .moved, 399.5) == nil)
        #expect(send(&input, 3, .moved, 386) == nil)
        #expect(send(&input, 3, .ended, 386) == .press("dash"))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func swipeBezelTapDashesButSettlingGripAllowsStop() {
        for settling in [true, false] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
            _ = send(&input, 1, .began, 4)
            _ = send(&input, 2, .began)
            #expect(send(&input, 3, .began, 396) == nil)
            if settling {
                #expect(send(&input, 3, .moved, 384) == nil)
            }
            #expect(send(&input, 3, .ended, 396) == (settling ? nil : .press("dash")))
            #expect(send(&input, 2, .ended) == (settling ? .axes(0, 0) : nil))
            #expect(send(&input, 1, .ended, 4) == (settling ? .axes(0, 0) : nil))
        }
    }

    @Test func edgeDriftLeavesPendingThumbAtNeutral() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 2, .began)
        #expect(send(&input, 1, .moved, 0) == nil)
        #expect(send(&input, 1, .moved, 0, 112) == nil)
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 1, .ended, 0) == nil)
        #expect(send(&input, 2, .ended, 160) == .axes(0, 0))
    }

    @Test func deliberateBezelDragCanReplaceShortPush() {
        for existing in [true, false] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
            _ = send(&input, 1, .began, 5)
            if existing { _ = send(&input, 2, .began, 395) }
            #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
            if !existing { _ = send(&input, 2, .began, 395) }
            #expect(send(&input, 2, .moved, 400) == nil)
            #expect(send(&input, 2, .moved, 395, 60) == .axes(0, 1))
            #expect(send(&input, 1, .ended, 0) == nil)
        }
    }

    @Test func newStationaryThumbCentersBeforeDashSnapshot() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        _ = send(&input, 1, .moved, 0)
        #expect(send(&input, 2, .began) == .press("dash"))
        #expect(send(&input, 3, .began, 200) == .steerAndPress(0, 0, "dash"))
        #expect(send(&input, 1, .ended, 0) == nil)
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
    }

    @Test func pendingDashCommitsWhenEdgeThumbStartsSteering() {
        for trackpad in [false, true] {
            var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: trackpad, motion: false)
            _ = send(&input, 1, .began, 5)
            _ = send(&input, 2, .began)
            #expect(send(&input, 1, .moved, 65) == .steerAndPress(1, 0, "dash"))
            #expect(send(&input, 2, .moved, 106) == nil)
            #expect(send(&input, 2, .ended, 106) == nil)
        }
    }

    @Test func subPointMotionCannotProduceFullTilt() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        var tracker = ThumbStickTracker()
        _ = tracker.update(to: CGPoint(x: 0.4, y: 200), screen: bounds, physicalBounds: bounds)
        let aim = tracker.update(to: CGPoint(x: 0, y: 200), screen: bounds, physicalBounds: bounds)
        #expect(abs(aim.x) < 0.15)
    }

    @Test func shortOutwardDragCanReachFullStrength() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        _ = send(&input, 1, .began, 5)
        #expect(send(&input, 1, .moved, 0) == .axes(-1, 0))
        #expect(send(&input, 3, .began) == .press("dash"))
        #expect(send(&input, 3, .ended) == nil)
        #expect(send(&input, 1, .ended, 0) == .axes(0, 0))
        _ = send(&input, 2, .began, 396)
        #expect(send(&input, 2, .moved, 399.5) == .axes(1, 0))
    }

    @Test func gripYieldsToThumbAndMovingEdgeFingerCanSteer() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: false, motion: false)
        #expect(send(&input, 1, .began, 3) == nil)
        #expect(send(&input, 1, .moved, 5) == nil)
        #expect(send(&input, 2, .began) == .axes(0, 0))
        #expect(send(&input, 2, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 1, .ended) == nil)
        #expect(send(&input, 2, .ended) == .axes(0, 0))
        #expect(send(&input, 3, .began, 3) == nil)
        #expect(send(&input, 3, .moved, 63) == .axes(1, 0))
    }

    @Test func wholeScreenStickReachesFullSpeedBeforeTheHomeIndicator() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: false, motion: false)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let safe = bounds.insetBy(dx: 0, dy: 30)
        func touch(_ phase: GameplayTouchSurface.Phase, _ y: CGFloat) -> PlaySurfaceInterpreter.Output? {
            input.handle(1, phase, at: CGPoint(x: 200, y: y), bounds: bounds, safeArea: safe,
                         pad: bounds, current: (0, 0))
        }
        #expect(touch(.began, 740) == .axes(0, 0))
        #expect(touch(.moved, 762) == .axes(0, -1))
    }

    @Test func twoFingerDashDoesNotStopAPersistentHeading() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, dash), trackpad: true, motion: false)
        _ = send(&input, 1, .began)
        #expect(send(&input, 1, .moved, 160) == .axes(1, 0))
        _ = send(&input, 1, .ended)
        _ = send(&input, 2, .began)
        #expect(send(&input, 3, .began) == .press("dash"))
        #expect(send(&input, 3, .ended) == nil)
        #expect(send(&input, 2, .ended) == nil)
        _ = send(&input, 4, .began)
        #expect(send(&input, 4, .ended) == .axes(0, 0))
    }

    @Test func trackpadHeadingPersistsUntilTap() {
        var input = PlaySurfaceInterpreter(mode: .stick(stick, nil), trackpad: true, motion: false)
        #expect(send(&input, 1, .began) == nil)
        #expect(send(&input, 1, .moved, 160) == .axes(1, 0))
        #expect(send(&input, 1, .ended) == nil)
        _ = send(&input, 2, .began)
        #expect(send(&input, 2, .ended) == .axes(0, 0))
    }
}
