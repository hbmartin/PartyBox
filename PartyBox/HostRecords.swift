import Foundation
import Observation
import OSLog
import PartyBoxCore

@MainActor
@Observable
final class HostRecords {
    nonisolated struct DiagnosticsActivity: Codable, Sendable {
        let acceptedFrames: UInt64
        let minimumAxis: Float
        let maximumAxis: Float
    }

    nonisolated struct DiagnosticsReport: Codable, Sendable {
        let generatedAt: Date
        let role: String
        let protocolVersion: UInt16
        let phase: String
        let connectedPlayers: Int
        let connectedHumans: Int
        let activeBots: Int
        let currentGame: String?
        let inputActivity: [DiagnosticsActivity]
        let historyPersistenceHealthy: Bool
    }

    typealias DiagnosticsExporter = @Sendable (DiagnosticsReport) async throws -> DiagnosticsExport

    private(set) var historyRecords: [MatchRecord] = []
    private(set) var cupRecords: [CupRecord] = []
    private(set) var matchHistoryPersistenceError: String?
    private(set) var cupHistoryPersistenceError: String?
    var historySelection = 0
    var confirmsHistoryClear = false

    var historyPersistenceError: String? {
        let failures = [matchHistoryPersistenceError, cupHistoryPersistenceError].compactMap { $0 }
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    var leaderboard: [LeaderboardEntry] { HistoryAggregation.leaderboard(historyRecords) }

    @ObservationIgnored private let historyStore: JSONRecordStore<MatchRecord>
    @ObservationIgnored private let cupHistoryStore: JSONRecordStore<CupRecord>
    @ObservationIgnored private var matchRecordIDs: Set<UUID> = []
    @ObservationIgnored private var cupRecordIDs: Set<UUID> = []
    @ObservationIgnored private var historyOperation: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private let diagnosticsExporter: DiagnosticsExporter
    @ObservationIgnored private let logger = Logger(subsystem: "PartyBox", category: "HostRecords")
#if DEBUG
    @ObservationIgnored var beforeInstallingHistoryForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var afterSavingMatchForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var afterSavingCupForTesting: (@MainActor () async -> Void)?
    var historyOperationIDForTesting: UUID? { historyOperation?.id }

    func installCupFixture(_ record: CupRecord) {
        applyCupAppend(record, result: .inserted)
    }
#endif

    init(configuration: HostLaunchConfiguration, historyFileURL: URL?, diagnosticsExporter: DiagnosticsExporter?) {
        if let diagnosticsExporter {
            self.diagnosticsExporter = diagnosticsExporter
        } else if configuration.failDiagnosticsExport {
            self.diagnosticsExporter = { _ in throw CocoaError(.fileWriteNoPermission) }
        } else {
            self.diagnosticsExporter = { report in
                try await RedactedDiagnosticsExporter.write(report, role: .host)
            }
        }
        let defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PartyBox", isDirectory: true)
            .appendingPathComponent("history-v1.json")
        let resolvedHistoryURL = historyFileURL ?? defaultURL
        historyStore = JSONRecordStore(fileURL: configuration.isUITesting ? nil : resolvedHistoryURL)
        let cupURL = resolvedHistoryURL?.deletingLastPathComponent().appendingPathComponent("cups-v1.json")
        cupHistoryStore = JSONRecordStore(fileURL: configuration.isUITesting ? nil : cupURL)
    }

    func load(shouldInstall: @escaping @MainActor () -> Bool = { true }) async {
        await updateHistory { [self] in
            guard shouldInstall() else { return }
            async let matchLoad = historyStore.all()
            async let cupLoad = cupHistoryStore.all()
            let (matches, cups) = await (matchLoad, cupLoad)
#if DEBUG
            if let checkpoint = beforeInstallingHistoryForTesting { await checkpoint() }
#endif
            guard shouldInstall() else { return }
            matchRecordIDs = Set(matches.map(\.id))
            cupRecordIDs = Set(cups.map(\.id))
            historyRecords = matches.sorted { $0.endedAt > $1.endedAt }
            cupRecords = cups.sorted { $0.endedAt > $1.endedAt }
        }
    }

    func containsMatch(id: UUID) -> Bool {
        matchRecordIDs.contains(id)
    }

    func containsCup(id: UUID) -> Bool {
        cupRecordIDs.contains(id)
    }

    func appendMatch(
        _ record: MatchRecord,
        shouldPublish: @escaping @MainActor () -> Bool = { true }
    ) async {
        await updateHistory { [self] in
            let result = await historyStore.append(record)
#if DEBUG
            if let checkpoint = afterSavingMatchForTesting { await checkpoint() }
#endif
            guard shouldPublish() else { return }
            applyMatchAppend(record, result: result)
        }
    }

    func appendCup(
        _ record: CupRecord,
        shouldPublish: @escaping @MainActor () -> Bool = { true },
        didPublish: @escaping @MainActor () -> Void = {}
    ) async {
        await updateHistory { [self] in
            let result = await cupHistoryStore.append(record)
#if DEBUG
            if let checkpoint = afterSavingCupForTesting { await checkpoint() }
#endif
            guard result.wasInserted, shouldPublish() else { return }
            applyCupAppend(record, result: result)
            didPublish()
        }
    }

    private func applyMatchAppend(_ record: MatchRecord, result: JSONRecordAppendResult) {
        guard result.wasInserted else { return }
        if matchRecordIDs.insert(record.id).inserted {
            historyRecords.insert(record, at: 0)
        }
        if let error = result.persistenceErrorDescription {
            matchHistoryPersistenceError = "This match is available for this session but could not be saved: \(error)"
        } else {
            matchHistoryPersistenceError = nil
        }
    }

    private func applyCupAppend(_ record: CupRecord, result: JSONRecordAppendResult) {
        guard result.wasInserted else { return }
        if cupRecordIDs.insert(record.id).inserted {
            cupRecords.insert(record, at: 0)
        }
        if let error = result.persistenceErrorDescription {
            cupHistoryPersistenceError = "This Party Cup is available now but could not be saved: \(error)"
        } else {
            cupHistoryPersistenceError = nil
        }
    }

    func clear() async {
        await updateHistory { [self] in await clearSavedHistory() }
    }

    private func clearSavedHistory() async {
        do {
            try await historyStore.clear()
            matchRecordIDs.removeAll()
            historyRecords = []
            historySelection = 0
            matchHistoryPersistenceError = nil
        } catch {
            matchHistoryPersistenceError = "Match history could not be cleared: \(error.localizedDescription)"
        }
        do {
            try await cupHistoryStore.clear()
            cupRecordIDs.removeAll()
            cupRecords = []
            cupHistoryPersistenceError = nil
        } catch {
            cupHistoryPersistenceError = "Party Cup history could not be cleared: \(error.localizedDescription)"
        }
        confirmsHistoryClear = false
    }

    private func updateHistory(_ update: @escaping @MainActor () async -> Void) async {
        // Order each store operation together with its visible update.
        let previous = historyOperation?.task
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            await update()
        }
        historyOperation = (id, task)
        await task.value
        if historyOperation?.id == id { historyOperation = nil }
    }

    func export(_ report: DiagnosticsReport) async throws -> DiagnosticsExport {
        do {
            return try await diagnosticsExporter(report)
        } catch {
            logger.error("Could not export diagnostics: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }
}
