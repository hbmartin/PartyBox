import PartyBoxCore
import PartyNet
import SwiftUI

struct PlayKnob: View {
    let accent: Color
    let symbol: String?

    var body: some View {
        ZStack {
            Circle().fill(accent)
                .frame(width: AxisSurfaceGeometry.knobDiameter, height: AxisSurfaceGeometry.knobDiameter)
                .shadow(color: accent, radius: 20)
            if let symbol {
                Image(systemName: symbol)
                    .font(.title2.weight(.black))
                    .foregroundStyle(.black.opacity(0.8))
            }
        }
    }
}

struct PlayControllerView: View {
    @Bindable var coordinator: ControllerCoordinator
    let screen: ControllerScreen
    let gameID: String
    let playerLabel: String
    let mode: PlayMode
    @Binding var showingSettings: Bool
    @State private var interpreter: PlaySurfaceInterpreter?
    @State private var pressCount = 0
    @State private var direction: String?
#if DEBUG
    @State private var observedSteering = false
#endif

    private var accent: Color { .controllerHex(screen.accentColorHex) }
    private var symbol: String? { coordinator.currentPlayer?.mark.systemImageName }
    private var x: Float { coordinator.client.inputAxisX }
    private var y: Float { coordinator.client.inputAxisY }

    var body: some View {
        ZStack {
            if case .arrows(let pad) = mode {
                DirectionPad(component: pad, accent: accent, gameID: gameID, coordinator: coordinator)
                    .padding(.horizontal, 26)
            } else {
                GeometryReader { proxy in
                    let pad = padFrame(in: proxy.size)
                    visual(size: proxy.size, pad: pad)
                }
                .ignoresSafeArea()
            }
            VStack(spacing: 12) {
                HStack {
                    Text(playerLabel)
                        .font(.headline.weight(.black))
                        .foregroundStyle(accent)
                        .accessibilityIdentifier("controller.player.label")
                    Spacer()
                    if let rtt = coordinator.client.rttMilliseconds {
                        Text("\(Int(rtt.rounded())) MS")
                            .foregroundStyle(rtt < 50 ? Color.green : .orange)
                            .font(.caption2.monospaced().bold())
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.trailing, 56)
                .frame(height: 44)

                ForEach(Array(screen.components.enumerated()), id: \.offset) { _, component in
                    switch component {
                    case .text(let text) where text.style != .headline:
                        Text(text.text).accessibilityIdentifier(text.id)
                    case .status(let status):
                        Text("\(status.label)  \(status.value)").accessibilityIdentifier(status.id)
                    default: EmptyView()
                    }
                }
                Spacer()
                if case .stick(_, let button?) = mode { actionLabel(button, large: false) }
                Text(hint)
                    .foregroundStyle(.white)
#if DEBUG
                    .accessibilityIdentifier(observedSteering ? "controller.steering.observed" : "")
#endif
            }
            .font(.subheadline.monospaced().weight(.bold))
            .foregroundStyle(.white.opacity(0.68))
            .multilineTextAlignment(.center)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .allowsHitTesting(modeUsesSurface)
            // Direct touches go to the interpreter. The buttons underneath remain
            // reachable through accessibility activation and keyboard shortcuts.
            if modeUsesSurface {
                GeometryReader { proxy in
                    PlayTouchSurface(mode: mode) { finger, phase, point, bounds, safeArea, timestamp in
                        handle(finger, phase, point: point, bounds: bounds, safeArea: safeArea,
                               pad: padFrame(in: proxy.size), timestamp: timestamp)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                cancelTouches()
                showingSettings = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline.bold())
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.09), in: Circle())
                    .foregroundStyle(.white.opacity(0.65))
                    .contentShape(Rectangle())
            }
            .padding(12)
            .accessibilityLabel("Controller menu")
            .accessibilityIdentifier("controller.play.menu")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(screen.accessibilityID)
        .defersSystemGestures(on: .all)
        .persistentSystemOverlays(.hidden)
        .onDisappear { cancelTouches() }
    }

    private var modeUsesSurface: Bool {
        if case .arrows = mode { return false }
        return true
    }

    private var hint: String {
        switch mode {
        case .tap: return "TAP ANYWHERE TO FLAP"
        case .arrows: return ""
        case .swipe: return "SWIPE ANYWHERE TO TURN"
        case .place:
            if coordinator.usesMotionSteering { return "TILT TO MOVE" }
            return coordinator.swipeControlsEnabled ? "SWIPE ANYWHERE TO NUDGE" : "DRAG ANYWHERE TO MOVE"
        case .stick(_, let button):
            if coordinator.usesMotionSteering {
                return button == nil ? "TILT TO STEER" : "TILT TO STEER  •  TAP TO DASH"
            }
            let steer = coordinator.swipeControlsEnabled ? "SWIPE TO STEER  •  TAP TO STOP" : "DRAG ANYWHERE TO STEER"
            if button != nil { return steer }
            return coordinator.swipeControlsEnabled ? steer : steer + "  •  LET GO TO STOP"
        }
    }

    private func padFrame(in size: CGSize) -> CGRect {
        let horizontal = if case .place(let axis) = mode { axis.binding == .horizontal } else { false }
        let height = min(size.height * 0.43, horizontal ? 170 : 300)
        return CGRect(x: 24, y: (size.height - height) / 2, width: max(0, size.width - 48), height: height)
    }

    @ViewBuilder
    private func visual(size: CGSize, pad: CGRect) -> some View {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        switch mode {
        case .arrows: EmptyView()
        case .tap(let button):
            actionLabel(button, large: true).position(center)
        case .swipe(let component):
            ZStack {
                Image(systemName: direction.map { "arrow." + $0 } ?? "hand.draw")
                    .font(.system(size: 80, weight: .black))
                    .shadow(color: accent.opacity(0.4), radius: 24)
                    .accessibilityHidden(true)
                ForEach(TurnTarget.allCases, id: \.self) { target in
                    turnButton(component, target)
                        .position(target.center(in: CGRect(origin: .zero, size: size)))
                }
            }
            .foregroundStyle(accent)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(component.id + ".swipe")
            .accessibilityValue(direction ?? "")
        case .stick(let axis, _):
            let radius = ThumbStickTracker.radius
            let stick = interpreter?.stick
            let marker = CGPoint(x: center.x + CGFloat(x) * radius, y: center.y - CGFloat(y) * radius)
            ZStack {
                Circle().strokeBorder(accent.opacity(0.4), lineWidth: 3)
                    .frame(width: 2 * radius, height: 2 * radius)
                    .position(stick?.center ?? center)
                PlayKnob(accent: accent, symbol: symbol).position(stick?.thumb ?? marker)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier(axis.id)
            .accessibilityValue(String(format: "%.3f, %.3f", x, y))
        case .place(let axis):
            let marker = CGPoint(
                x: pad.width / 2 + CGFloat(x) * max(0, pad.width - AxisSurfaceGeometry.knobDiameter) / 2,
                y: pad.height / 2 - CGFloat(y) * max(0, pad.height - AxisSurfaceGeometry.knobDiameter) / 2
            )
            ZStack {
                if axis.binding == .horizontal {
                    PaddleTrack(marker: marker, accent: accent, symbol: symbol)
                } else {
                    ArenaMap(marker: marker, size: pad.size, accent: accent)
                    PlayKnob(accent: accent, symbol: symbol).position(marker)
                }
            }
            .frame(width: pad.width, height: pad.height)
            .position(center)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier(axis.id)
            .accessibilityValue(axis.binding == .horizontal
                ? String(format: "%.3f", x)
                : String(format: "%.3f, %.3f", x, y))
        }
    }

    private func turnButton(_ pad: DirectionPadComponent, _ target: TurnTarget) -> some View {
        let turn = target.rawValue
        let key: KeyEquivalent = switch target {
        case .up: .upArrow
        case .down: .downArrow
        case .left: .leftArrow
        case .right: .rightArrow
        }
        return Button {
            guard !showingSettings else { return }
            coordinator.controlEdges([.direction])
            deliver(.turn(pad.id, turn))
        } label: {
            Image(systemName: "chevron." + turn)
                .font(.title2.bold())
                .frame(width: TurnTarget.size, height: TurnTarget.size)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: [])
        .accessibilityLabel("Turn " + turn)
        .accessibilityIdentifier(pad.id + ".swipe." + turn)
    }

    private func actionLabel(_ button: ActionButtonComponent, large: Bool) -> some View {
        Button {
            guard !showingSettings, case .game(let id) = button.route else { return }
            coordinator.controlEdges([large ? .press : .firmPress])
            deliver(.press(id))
        } label: {
            VStack(spacing: 4) {
                if !large && !coordinator.usesMotionSteering {
                    Text("SECOND FINGER").font(.caption.monospaced().bold())
                }
                Text(button.label)
                    .font(.system(size: large ? 74 : 26, weight: .black, design: .rounded))
            }
            .foregroundStyle(accent)
            .phaseAnimator([false, true], trigger: pressCount) { view, active in
                view.scaleEffect(active ? 1.12 : 1).brightness(active ? 0.35 : 0)
            } animation: { _ in .easeOut(duration: 0.1) }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: [])
        .accessibilityLabel(button.label)
        .accessibilityIdentifier(button.id)
        .accessibilityValue(String(pressCount))
    }

    private func cancelTouches() {
        if interpreter != nil, case .stick = mode { coordinator.setTouchAxes(axisX: 0, axisY: 0) }
        interpreter = nil
    }

    private func handle(
        _ finger: Int, _ phase: GameplayTouchSurface.Phase, point: CGPoint, bounds: CGRect, safeArea: CGRect,
        pad: CGRect, timestamp: TimeInterval
    ) {
        guard !showingSettings else { return }
        if interpreter == nil {
            interpreter = PlaySurfaceInterpreter(
                mode: mode, trackpad: coordinator.swipeControlsEnabled, motion: coordinator.usesMotionSteering
            )
        }
        let output = interpreter?.handle(finger, phase, at: point, bounds: bounds, safeArea: safeArea,
                                         pad: pad, current: (x, y), timestamp: timestamp)
        coordinator.controlEdges(interpreter?.edges ?? [])
        deliver(output)
    }

    private func deliver(_ output: PlaySurfaceInterpreter.Output?) {
        switch output {
        case .axes(let horizontal, let vertical):
            coordinator.setTouchAxes(axisX: horizontal, axisY: vertical)
#if DEBUG
            if coordinator.configuration.isUITesting, x != 0 || y != 0 { observedSteering = true }
#endif
        case .steerAndPress(let horizontal, let vertical, let id):
            // gamePress snapshots the current axes for DASH.
            deliver(.axes(horizontal, vertical))
            deliver(.press(id))
        case .press(let id):
            let action = coordinator.gamePress(id: id, gameID: gameID)
            pressCount += 1
            Task { await coordinator.sendGameAction(action, gameID: gameID) }
        case .turn(let id, let turn):
            direction = turn
            Task { await coordinator.sendGameAction(id: id, value: .choice(turn), gameID: gameID) }
        case nil: break
        }
    }
}
