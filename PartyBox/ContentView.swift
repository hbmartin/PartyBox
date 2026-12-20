import PartyNet
import PartyBoxCore
import PartyGameRuntime
import SpriteKit
import PartySession
import SwiftUI

struct ContentView: View {
    @Bindable var coordinator: HostCoordinator
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            PartyBackdrop()
            switch coordinator.phase {
            case .lobby:
                ZStack {
                    LobbyView(coordinator: coordinator)
                    phaseMarker("host.phase.lobby", label: "Lobby")
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            case .gameMenu:
                ZStack {
                    GameMenuView(coordinator: coordinator)
                    phaseMarker("host.phase.menu", label: "Game menu")
                }
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            case .cupSetup:
                ZStack {
                    CupSetupView(coordinator: coordinator)
                    phaseMarker("host.phase.cupSetup", label: "Party Cup setup")
                }
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            case .playing:
                if let scene = coordinator.currentScene {
                    ZStack {
                        SpriteView(scene: scene, options: [.ignoresSiblingOrder])
                            .accessibilityLabel("PartyBox game arena")
                            .accessibilityIdentifier("host.arena")
                        ReactionOverlay(bursts: coordinator.reactionBursts)
                        VoteOverlay(tallies: coordinator.displayedVoteTallies)
                        VStack {
                            Text("\(coordinator.currentGameTitle) in progress")
                                .accessibilityIdentifier("host.phase.playing")
                        }
                        .font(.system(size: 1))
                        .foregroundStyle(.white.opacity(0.01))
                        .frame(width: 1, height: 1)
                    }
                    .transition(.opacity)
                }
            case let .finishing(result):
                VStack(spacing: 20) {
                    Text(result.title).font(.largeTitle.bold())
                    Text(result.subtitle).font(.title2)
                    ProgressView("Saving results…")
                }
                .foregroundStyle(.white)
                .accessibilityIdentifier("host.phase.finishing")
            case let .gameOver(result):
                ZStack {
                    GameOverView(result: result, coordinator: coordinator)
                    phaseMarker("host.phase.gameOver", label: "Game over")
                }
                .transition(.opacity.combined(with: .scale(scale: 1.04)))
            case let .cupStandings(result):
                ZStack {
                    CupStandingsView(result: result, coordinator: coordinator)
                    phaseMarker("host.phase.cupStandings", label: "Party Cup standings")
                }
                .transition(.opacity.combined(with: .scale(scale: 1.02)))
            case let .cupComplete(record):
                ZStack {
                    CupCompleteView(record: record, coordinator: coordinator)
                    phaseMarker("host.phase.cupComplete", label: "Party Cup complete")
                }
                .transition(.opacity.combined(with: .scale(scale: 1.04)))
            case .history:
                ZStack {
                    HistoryView(coordinator: coordinator)
                    phaseMarker("host.phase.history", label: "History")
                }
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            keyboardButtons
        }
        .animation(
            coordinator.configuration.disableAnimations ? nil : .spring(response: 0.42, dampingFraction: 0.86),
            value: coordinator.phase
        )
        .focusable()
#if os(macOS)
        .focusEffectDisabled()
#endif
        .focused($focused)
        .onAppear { focused = true }
        .onMoveCommand { direction in
            switch direction {
            case .up: coordinator.perform(.up)
            case .down: coordinator.perform(.down)
            case .left: coordinator.perform(.left)
            case .right: coordinator.perform(.right)
            @unknown default: break
            }
        }
        .onExitCommand { coordinator.perform(.back) }
        .onTapGesture { coordinator.perform(.select) }
    }

    private func phaseMarker(_ identifier: String, label: String) -> some View {
        Text(label)
            .accessibilityIdentifier(identifier)
            .font(.system(size: 1))
            .foregroundStyle(.white.opacity(0.01))
            .frame(width: 1, height: 1)
    }

    @ViewBuilder
    private var keyboardButtons: some View {
#if os(macOS)
        VStack {
            Button("") { coordinator.perform(.select) }
                .keyboardShortcut(.return, modifiers: [])
            Button("") { coordinator.perform(.select) }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { coordinator.perform(.up) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("") { coordinator.perform(.down) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("") { coordinator.perform(.left) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { coordinator.perform(.right) }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { coordinator.perform(.back) }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
#endif
    }
}

private struct LobbyView: View {
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 26) {
            PartyWordmark(kicker: "LOCAL ARCADE", title: "PARTYBOX")
            Text("Open PartyPad on iPhone and choose this host")
                .font(.title3.weight(.medium))
                .foregroundStyle(.white.opacity(0.72))
            Text(coordinator.host.hostName)
                .accessibilityIdentifier("host.name")
                .font(.title2.monospaced().weight(.bold))
                .foregroundStyle(PartyTheme.cyan)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(.black.opacity(0.34), in: Capsule())

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 4), spacing: 18) {
                ForEach(0..<PartyNetConstants.maximumControllers, id: \.self) { index in
                    let player = coordinator.players.first { $0.id.rawValue == UInt8(index) }
                    PlayerCard(
                        number: index + 1,
                        player: player,
                        isCaptain: player?.id == coordinator.captainID,
                        isReady: player.map { coordinator.readyPlayerIDs.contains($0.id) } == true
                    )
                    .accessibilityIdentifier("host.playerSlot.\(index + 1)")
                }
            }
            .frame(maxWidth: 1_220)

            HStack(spacing: 28) {
                Label("BOTS \(coordinator.activeBotCount)/\(coordinator.botFillTarget)", systemImage: "cpu")
                    .accessibilityIdentifier("host.lobby.botStatus")
                Label("\(coordinator.currentBotDifficulty.title)", systemImage: "gauge.with.dots.needle.50percent")
                    .accessibilityIdentifier("host.lobby.botDifficulty")
                if let captain = coordinator.players.first(where: { $0.id == coordinator.captainID }) {
                    Label("\(captain.mark.glyph) \(captain.displayName) CAPTAIN", systemImage: "crown.fill")
                        .accessibilityIdentifier("host.lobby.captain")
                }
            }
            .font(.headline.monospaced().weight(.bold))
            .foregroundStyle(.white.opacity(0.75))

            HStack(spacing: 18) {
                Circle().fill(coordinator.canStart ? PartyTheme.lime : .gray).frame(width: 12, height: 12)
                Text(coordinator.canStart ? "PRESS SELECT TO CHOOSE A GAME" : "WAITING FOR A CONTROLLER")
                    .accessibilityIdentifier("host.lobby.start")
                    .font(.headline.monospaced().weight(.bold))
            }
            .foregroundStyle(.white)
            Text(coordinator.statusMessage)
                .accessibilityIdentifier("host.status")
                .font(.subheadline.monospaced())
                .foregroundStyle(.white.opacity(0.5))
        }
        .padding(48)
    }
}

private struct GameMenuView: View {
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 20) {
            PartyWordmark(kicker: "CHOOSE YOUR CHAOS", title: "GAME SELECT")
            HostSelectionGrid(count: coordinator.menuItems.count, selection: coordinator.menuSelection, maxWidth: 1_350) { index in
                HStack(spacing: 16) {
                    Text(index == coordinator.menuSelection ? "▶" : "")
                    VStack(alignment: .leading, spacing: 5) {
                        Text(coordinator.menuItems[index]).font(.system(size: 31, weight: .black, design: .rounded))
                        Text(coordinator.menuDetails[index])
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Spacer()
                }
                .foregroundStyle(index == coordinator.menuSelection ? PartyTheme.magenta : .white)
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
                .background(.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(index == coordinator.menuSelection ? PartyTheme.magenta.opacity(0.8) : .white.opacity(0.1), lineWidth: 2))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("host.menu.action.\(index)")
            }
            Text("SELECT TO PLAY  •  MENU/ESC TO RETURN")
                .font(.headline.monospaced().weight(.bold))
                .foregroundStyle(.white.opacity(0.72))
            PartyReadyStatus(coordinator: coordinator)
        }
        .padding(.horizontal, 44)
        .padding(.vertical, 24)
    }
}

private struct CupSetupView: View {
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 20) {
            PartyWordmark(kicker: "THREE EVENTS • ONE CHAMPION", title: "PARTY CUP")
            Text("Captain: choose three different games. Everyone else: ready up on your phone.")
                .font(.title3.monospaced()).foregroundStyle(.white.opacity(0.72))
            HostSelectionGrid(count: coordinator.cupSetupItems.count, selection: coordinator.cupSetupSelection, maxWidth: 1_300) { index in
                VStack(alignment: .leading, spacing: 6) {
                    Text(coordinator.cupSetupItems[index]).font(.system(size: 30, weight: .black, design: .rounded))
                    Text(coordinator.cupSetupDetails[index])
                        .font(.subheadline.monospaced()).foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(index == coordinator.cupSetupSelection ? PartyTheme.lime : .white)
                .padding(22)
                .frame(maxWidth: .infinity, minHeight: 108, alignment: .leading)
                .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(index == coordinator.cupSetupSelection ? PartyTheme.lime : .white.opacity(0.1), lineWidth: 2))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("host.cupSetup.action.\(index)")
            }
            PartyReadyStatus(coordinator: coordinator)
            Text("SELECT TO ADD/REMOVE  •  PICK START PARTY CUP WHEN 3/3 ARE READY")
                .font(.headline.monospaced().weight(.bold)).foregroundStyle(.white.opacity(0.68))
        }
        .padding(.horizontal, 44)
        .padding(.vertical, 24)
    }
}

private struct HostSelectionGrid<Card: View>: View {
    let count: Int
    let selection: Int
    let maxWidth: CGFloat
    @ViewBuilder let card: (Int) -> Card

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                    ForEach(0..<count, id: \.self) { index in
                        card(index).id(index)
                    }
                }
                .frame(maxWidth: maxWidth)
            }
            .onChange(of: selection, initial: true) { _, index in
                scroll.scrollTo(index, anchor: .center)
            }
        }
    }
}

private struct CupStandingsView: View {
    let result: GameOutcome
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 22) {
            PartyWordmark(kicker: result.title, title: "CUP STANDINGS")
            CupStandingsList(standings: coordinator.cupLeaderboard)
            PartyReadyStatus(coordinator: coordinator)
            Text("SELECT WHEN READY FOR EVENT \(coordinator.cupEventIndex + 2) OF 3")
                .font(.headline.monospaced().weight(.bold)).foregroundStyle(PartyTheme.lime)
        }
        .padding(50)
    }
}

private struct CupCompleteView: View {
    let record: CupRecord
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 24) {
            let champions = record.champions
            if champions.isEmpty {
                Text("PARTY CUP COMPLETE")
                    .font(.headline.monospaced().weight(.black)).foregroundStyle(.yellow)
            } else {
                Text(champions.count == 1 ? "PARTY CUP CHAMPION" : "PARTY CUP CO-CHAMPIONS")
                    .font(.headline.monospaced().weight(.black)).foregroundStyle(.yellow)
                Text(champions.map(\.displayName).joined(separator: ", ").uppercased())
                    .font(.system(size: 76, weight: .black, design: .rounded))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.35)
                    .shadow(color: .yellow, radius: 24)
            }
            CupStandingsList(standings: record.standings)
            Text("SELECT TO RETURN TO THE GAME LIBRARY")
                .font(.headline.monospaced().weight(.bold)).foregroundStyle(PartyTheme.lime)
        }
        .padding(50)
    }
}

private struct CupStandingsList: View {
    let standings: [CupStandingRecord]

    var body: some View {
        VStack(spacing: 9) {
            ForEach(standings, id: \.controllerID) { standing in
                HStack(spacing: 18) {
                    Text("#\(standing.rank)").font(.title2.monospaced().weight(.black)).frame(width: 54)
                    Circle().fill(Color.partyHex(standing.colorHex)).frame(width: 18, height: 18)
                    Text(standing.displayName).font(.title2.weight(.black))
                    if standing.kind == .bot { Text("BOT").font(.caption.monospaced().weight(.black)) }
                    Spacer()
                    Text("\(standing.eventWins) WINS").font(.headline.monospaced()).foregroundStyle(.white.opacity(0.55))
                    Text("\(standing.points) PTS").font(.title2.monospaced().weight(.black)).foregroundStyle(standing.rank == 1 ? .yellow : PartyTheme.cyan)
                }
                .padding(.horizontal, 24).padding(.vertical, 12)
                .background(.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .frame(maxWidth: 1_050)
    }
}

private struct GameOverView: View {
    let result: GameOutcome
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        VStack(spacing: 26) {
            Text("ROUND COMPLETE")
                .font(.headline.monospaced().weight(.bold))
                .foregroundStyle(PartyTheme.cyan)
            Text(result.title)
                .accessibilityIdentifier("host.gameOver.title")
                .font(.system(size: 72, weight: .black, design: .rounded))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .shadow(color: PartyTheme.magenta, radius: 22)
            Text(result.subtitle)
                .font(.title2.monospaced())
                .foregroundStyle(.white.opacity(0.74))
            if let change = coordinator.botDifficultyChange {
                Text(change)
                    .font(.title3.monospaced().weight(.black))
                    .foregroundStyle(PartyTheme.cyan)
                    .accessibilityIdentifier("host.gameOver.botDifficulty")
            }
            PartyReadyStatus(coordinator: coordinator)
            Text("SELECT: NEXT MATCH   •   MENU/ESC: GAME SELECT")
                .accessibilityIdentifier("host.gameOver.controls")
                .font(.headline.monospaced().weight(.bold))
                .padding(.top, 36)
                .foregroundStyle(PartyTheme.lime)
        }
        .padding(64)
    }
}

private struct PlayerCard: View {
    let number: Int
    let player: PlayerInfo?
    let isCaptain: Bool
    let isReady: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("P\(number)").font(.title2.monospaced().weight(.black))
                Spacer()
                if let player {
                    Image(systemName: player.mark.systemImageName)
                        .foregroundStyle(Color.partyHex(player.colorHex))
                        .accessibilityLabel(player.mark.title)
                } else {
                    Circle().fill(.white.opacity(0.12)).frame(width: 16, height: 16)
                }
            }
            HStack(spacing: 8) {
                Text(player?.displayName ?? "OPEN")
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                if player?.kind == .bot {
                    Text("BOT").font(.caption2.monospaced().weight(.black))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                if isCaptain { Image(systemName: "crown.fill").foregroundStyle(.yellow) }
            }
            Text(player == nil ? "AVAILABLE" : (isReady ? "READY" : isCaptain ? "CAPTAIN" : "CONNECTED"))
                .font(.caption.monospaced().weight(.bold))
                .foregroundStyle(.white.opacity(0.52))
            if let player, !player.isConnected {
                Text("RECONNECTING…").font(.caption2.monospaced().weight(.bold)).foregroundStyle(.orange)
            }
        }
        .foregroundStyle(player == nil ? .white.opacity(0.34) : .white)
        .padding(20)
        .frame(minHeight: 128, alignment: .topLeading)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(
            player.map { Color.partyHex($0.colorHex).opacity(0.7) } ?? .white.opacity(0.12), lineWidth: 2
        ))
    }
}

private struct PartyReadyStatus: View {
    @Bindable var coordinator: HostCoordinator

    var body: some View {
        if coordinator.connectedHumanCount > 1 {
            Text("READY \(coordinator.readyCount)/\(coordinator.requiredReadyCount)  •  CAPTAIN CAN START NOW")
                .font(.headline.monospaced().weight(.bold))
                .foregroundStyle(PartyTheme.lime)
                .accessibilityIdentifier("host.ready.status")
        }
    }
}

private struct ReactionOverlay: View {
    let bursts: [ReactionBurst]

    var body: some View {
        GeometryReader { proxy in
            ForEach(bursts) { burst in
                Text(burst.emoji)
                    .font(.system(size: 64))
                    .shadow(color: .black.opacity(0.7), radius: 8)
                    .position(
                        x: proxy.size.width * (0.12 + CGFloat(burst.positionOffsets.horizontal) / 100),
                        y: proxy.size.height * (0.2 + CGFloat(burst.positionOffsets.vertical) / 100)
                    )
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct VoteOverlay: View {
    let tallies: [VoteTallyPresentation]

    var body: some View {
        if !tallies.isEmpty {
            VStack(alignment: .trailing, spacing: 5) {
                Text("NEXT ROUND VOTE")
                    .font(.caption.monospaced().weight(.black))
                    .foregroundStyle(PartyTheme.cyan)
                ForEach(tallies) { tally in
                    Text("\(tally.title): \(tally.count)")
                        .font(.caption.monospaced().weight(.bold))
                }
            }
            .foregroundStyle(.white)
            .padding(14)
            .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(24)
            .allowsHitTesting(false)
        }
    }
}

private struct HistoryView: View {
    @Bindable var coordinator: HostCoordinator
    @State private var diagnosticsExport: DiagnosticsExport?
    @State private var diagnosticsErrorMessage: String?
    @State private var isPreparingDiagnostics = false
    @State private var diagnosticsPreparationTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                PartyWordmark(kicker: "THE NIGHT SO FAR", title: "HISTORY")
                if let error = coordinator.historyPersistenceError {
                    Label(error, systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption.monospaced())
                        .foregroundStyle(.orange)
                        .frame(maxWidth: 900)
                }
                if coordinator.leaderboard.isEmpty {
                    Text("No multiplayer matches yet")
                        .font(.title2.monospaced().weight(.bold))
                        .foregroundStyle(.white.opacity(0.65))
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("LEADERBOARD").font(.headline.monospaced().weight(.black)).foregroundStyle(PartyTheme.cyan)
                        ForEach(Array(coordinator.leaderboard.enumerated()), id: \.element.id) { index, entry in
                            HStack {
                                Text("#\(index + 1)").font(.title3.monospaced().weight(.black)).frame(width: 50)
                                Circle().fill(Color.partyHex(entry.colorHex)).frame(width: 14, height: 14)
                                Text(entry.displayName).font(.headline.weight(.bold))
                                Spacer()
                                Text("\(entry.statistics.won) W  /  \(entry.statistics.played) PLAYED")
                                    .font(.subheadline.monospaced().weight(.bold))
                            }
                            .padding(14)
                            .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .frame(maxWidth: 900)
                }

                if !coordinator.cupRecords.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("PARTY CUP TROPHIES").font(.headline.monospaced().weight(.black)).foregroundStyle(.yellow)
                        ForEach(coordinator.cupRecords) { record in
                            let champions = record.champions
                            HStack {
                                Image(systemName: "trophy.fill").foregroundStyle(.yellow)
                                Text(champions.isEmpty ? "Cup complete" : champions.map(\.displayName).joined(separator: ", "))
                                    .font(.headline.weight(.black))
                                Spacer()
                                Text(champions.first.map { "\($0.points) PTS" } ?? "")
                                    .font(.subheadline.monospaced().weight(.black)).foregroundStyle(PartyTheme.cyan)
                                Text(record.endedAt.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption.monospaced()).foregroundStyle(.white.opacity(0.5))
                            }
                            .padding(14)
                            .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .frame(maxWidth: 900)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("MATCHES").font(.headline.monospaced().weight(.black)).foregroundStyle(PartyTheme.magenta)
                    ForEach(coordinator.historyRecords) { record in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(record.gameTitle).font(.headline.weight(.black))
                                Text(record.isPartyMatch ? "PARTY" : record.isSoloBotMatch ? "SOLO" : "PRACTICE")
                                    .font(.caption2.monospaced().weight(.black))
                                    .foregroundStyle(record.isSoloBotMatch ? PartyTheme.cyan : .white.opacity(0.6))
                                Spacer()
                                Text(record.endedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption.monospaced()).foregroundStyle(.white.opacity(0.55))
                            }
                            Text(record.participants.map {
                                let result = switch $0.outcome {
                                case .won: "won"
                                case .lost: "lost"
                                case .draw: "drew"
                                case .forfeited: "forfeited"
                                case .practice: "practiced"
                                }
                                return "\($0.displayName)\($0.kind == .bot ? " [BOT]" : "") \(result)"
                            }.joined(separator: "  •  "))
                                .font(.subheadline)
                            if let modifier = record.modifierTitle {
                                Text("Modifier: \(modifier)").font(.caption.monospaced()).foregroundStyle(PartyTheme.lime)
                            }
                        }
                        .padding(14)
                        .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .frame(maxWidth: 900)

                if coordinator.confirmsHistoryClear {
                    HStack {
                        Text("Clear this TV's complete match history?")
                        Button("CANCEL") { coordinator.cancelHistoryClear() }
                        Button("CLEAR") { Task { await coordinator.confirmHistoryClear() } }
                            .foregroundStyle(.red)
                    }
                } else {
                    Button("CLEAR TV HISTORY") { coordinator.requestHistoryClear() }
                }
                if let diagnosticsErrorMessage {
                    Label(diagnosticsErrorMessage, systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("host.history.diagnostics.error")
                }
                if let diagnosticsExport {
#if os(macOS)
                    ShareLink("SHARE REDACTED DIAGNOSTICS", item: diagnosticsExport.url)
#else
                    Text("DIAGNOSTICS SAVED: \(diagnosticsExport.url.lastPathComponent)")
                        .font(.caption.monospaced().weight(.black))
                        .foregroundStyle(PartyTheme.cyan)
#endif
                } else {
                    Button(isPreparingDiagnostics ? "PREPARING DIAGNOSTICS…" : "PREPARE REDACTED DIAGNOSTICS") {
                        prepareDiagnostics()
                    }
                    .accessibilityIdentifier("host.history.diagnostics.prepare")
                    .disabled(isPreparingDiagnostics)
                }
                Text("MENU/ESC TO RETURN")
                    .font(.caption.monospaced().weight(.black)).foregroundStyle(.white.opacity(0.55))
            }
            .foregroundStyle(.white)
            .padding(48)
        }
        .onDisappear { releaseDiagnostics() }
    }

    private func prepareDiagnostics() {
        diagnosticsErrorMessage = nil
        isPreparingDiagnostics = true
        diagnosticsPreparationTask = Task {
            defer {
                isPreparingDiagnostics = false
                diagnosticsPreparationTask = nil
            }
            do {
                let export = try await coordinator.makeRedactedDiagnosticsFile()
                guard !Task.isCancelled else {
                    await export.release()
                    return
                }
                diagnosticsExport = export
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                diagnosticsErrorMessage = "Diagnostics couldn’t be prepared: \(error.localizedDescription)"
            }
        }
    }

    private func releaseDiagnostics() {
        diagnosticsPreparationTask?.cancel()
        diagnosticsPreparationTask = nil
        isPreparingDiagnostics = false
        diagnosticsErrorMessage = nil
        guard let export = diagnosticsExport else { return }
        diagnosticsExport = nil
        Task {
            await export.release()
        }
    }
}

private struct PartyWordmark: View {
    let kicker: String
    let title: String

    var body: some View {
        VStack(spacing: 6) {
            Text(kicker).font(.headline.monospaced().weight(.bold)).foregroundStyle(PartyTheme.cyan)
            Text(title)
                .font(.system(size: 70, weight: .black, design: .rounded))
                .tracking(4)
                .foregroundStyle(.white)
                .shadow(color: PartyTheme.magenta.opacity(0.8), radius: 22)
        }
    }
}

private struct PartyBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.015, green: 0.02, blue: 0.08), Color(red: 0.08, green: 0.018, blue: 0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(colors: [PartyTheme.cyan.opacity(0.13), .clear], center: .topTrailing, startRadius: 20, endRadius: 700)
            RadialGradient(colors: [PartyTheme.magenta.opacity(0.12), .clear], center: .bottomLeading, startRadius: 20, endRadius: 650)
        }
        .ignoresSafeArea()
    }
}

enum PartyTheme {
    static let cyan = Color.partyHex(ArcadePalette.cyan)
    static let magenta = Color.partyHex(ArcadePalette.magenta)
    static let lime = Color.partyHex(ArcadePalette.lime)
}

extension Color {
    static func partyHex(_ value: String) -> Color {
        guard let rgb = ArcadePalette.rgb(value) else { return .white }
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}
