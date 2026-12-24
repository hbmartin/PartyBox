import Dependencies
import Foundation
import Testing
@testable import PartyBox_Controller

@MainActor
private final class RecordingTicker: ControlTicking {
    var ticks: [ControlEdge] = []
    func tick(_ edge: ControlEdge) { ticks.append(edge) }
}

@MainActor
struct ControlEdgesTests {
    @Test func centerReversalAndRimRearm() {
        var edges = ControlEdges()
        func move(_ x: Float) -> [ControlEdge] { edges.steer(x: x, y: 0, trackpad: false) }
        #expect(move(0.29).isEmpty)
        #expect(move(0).isEmpty)
        #expect(move(1) == [.fullTilt])
        #expect(move(0.85).isEmpty)
        #expect(move(1).isEmpty)
        #expect(move(0.84).isEmpty)
        #expect(move(1) == [.fullTilt])
        #expect(move(0.15).isEmpty)
        #expect(move(0.14) == [.center])
        #expect(move(0).isEmpty)
        #expect(move(-0.5).isEmpty)
        #expect(move(0) == [.center])
    }

    @Test func sectorHysteresisAndWraparound() {
        for trackpad in [false, true] {
            var edges = ControlEdges()
            func aim(_ degrees: Float) -> [ControlEdge] {
                let angle = degrees * .pi / 180
                return edges.steer(x: cos(angle), y: sin(angle), trackpad: trackpad)
            }
            #expect(aim(0) == (trackpad ? [] : [.fullTilt]))
            #expect(aim(24).isEmpty)
            #expect(aim(29) == [.direction])
            #expect(aim(20).isEmpty)
            #expect(aim(16) == [.direction])
            #expect(aim(179) == [.direction])
            #expect(aim(-179).isEmpty)
        }
    }

    @Test func placeMidpointsReversalsAndEndStops() {
        var edges = ControlEdges()
        #expect(edges.place(x: -0.5, y: 0.1).isEmpty)
        #expect(edges.place(x: 0, y: 0.1).isEmpty)
        #expect(edges.place(x: 0.2, y: 0.1) == [.center])
        #expect(edges.place(x: 1, y: 0.1) == [.fullTilt])
        #expect(edges.place(x: 0.9, y: 0.1).isEmpty)
        #expect(edges.place(x: 1, y: 0.1).isEmpty)
        #expect(edges.place(x: 0.86, y: 0.1) == [.direction])
        #expect(edges.place(x: 1, y: 0.1) == [.fullTilt, .direction])
        #expect(edges.place(x: 1, y: -0.1) == [.center])
        #expect(edges.place(x: 1, y: -1) == [.fullTilt])
    }

    @Test func limiterPrioritizesEveryPress() {
        var limiter = ControlTickLimiter()
        let start = ContinuousClock.now
        #expect(limiter.accepts(.press, at: start) == true)
        #expect(limiter.accepts(.direction, at: start + .milliseconds(29)) == false)
        #expect(limiter.accepts(.fullTilt, at: start + .milliseconds(30)) == true)
        #expect(limiter.accepts(.press, at: start + .milliseconds(31)) == true)
        #expect(limiter.accepts(.firmPress, at: start + .milliseconds(32)) == true)
        #expect(limiter.accepts(.center, at: start + .milliseconds(61)) == false)
        #expect(limiter.accepts(.center, at: start + .milliseconds(62)) == true)
    }

    @Test func tickPolicyAndStoredPreferences() throws {
        let suite = "ControlEdgesTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ticker = RecordingTicker()
        func controller(_ arguments: [String] = []) -> ControllerCoordinator {
            withDependencies {
                $0.continuousClock = ContinuousClock()
            } operation: {
                ControllerCoordinator(defaults: defaults, configuration: .init(arguments: ["PartyPad"] + arguments),
                                      controlTicker: ticker)
            }
        }
        let phone = controller()
        #expect(phone.controlTicksEnabled)
        #expect(!phone.arrowPadEnabled)
        #expect(phone.usesArrows(assistive: true))
        phone.arrowPadEnabled = false
        #expect(!controller().usesArrows(assistive: true))
        phone.controlEdges([.press, .firmPress])
        phone.scenePhaseChanged(isActive: false)
        phone.controlEdges([.press])
        phone.scenePhaseChanged(isActive: true)
        controller(["--disable-effects"]).controlEdges([.press])
        phone.hapticsEnabled = false
        phone.controlEdges([.press])
        phone.hapticsEnabled = true
        phone.controlTicksEnabled = false
        phone.controlEdges([.press])
        #expect(ticker.ticks == [.press, .firmPress])
        phone.arrowPadEnabled = true
        let restored = controller()
        #expect(!restored.controlTicksEnabled)
        #expect(restored.arrowPadEnabled)
    }
}
