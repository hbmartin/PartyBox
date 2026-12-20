import Foundation
import Observation
import OSLog
import PartyBoxCore
import PartySession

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

    struct CupCompletion {
        let record: CupRecord
        let afterSaving: (@MainActor () async -> Void)?
        let isCurrentSession: @MainActor () -> Bool
        let didSave: @MainActor (JSONRecordAppendResult) -> Void
    }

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
    @ObservationIgnored private let queue = HistoryQueue()
    @ObservationIgnored private let diagnosticsExporter: DiagnosticsExporter
    @ObservationIgnored private let logger = Logger(subsystem: "PartyBox", category: "HostRecords")
#if DEBUG
    @ObservationIgnored var beforeInstallingHistoryForTesting: (@MainActor () async -> Void)?
    var historyOperationIDForTesting: UUID? { queue.latestID }

    func installCupFixture(_ record: CupRecord) {
        installCup(record)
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
        await queue.submit { [self] in
            guard shouldInstall() else { return }
            async let matchLoad = historyStore.all()
            async let cupLoad = cupHistoryStore.all()
            let (matches, cups) = await (matchLoad, cupLoad)
            guard shouldInstall() else { return }
#if DEBUG
            if let checkpoint = beforeInstallingHistoryForTesting {
                beforeInstallingHistoryForTesting = nil
                await checkpoint()
                guard shouldInstall() else { return }
            }
#endif
            matchRecordIDs = Set(matches.map(\.id))
            cupRecordIDs = Set(cups.map(\.id))
            historyRecords = matches.sorted { $0.endedAt > $1.endedAt }
            cupRecords = cups.sorted { $0.endedAt > $1.endedAt }
        }.wait()
    }

    func containsMatch(id: UUID) -> Bool {
        matchRecordIDs.contains(id)
    }

    func containsCup(id: UUID) -> Bool {
        cupRecordIDs.contains(id)
    }

    // Compatibility entry point until the host submits a scoped batch directly.
    func appendMatch(
        _ record: MatchRecord,
        completingCup: CupCompletion? = nil,
        afterSaving: (@MainActor () async -> Void)? = nil,
        shouldPublish: @escaping @MainActor () -> Bool = { true },
        didPublish: @escaping @MainActor () -> Void = {}
    ) async {
        let batch = FinishBatch(
            scope: .init(party: UUID(), run: UUID()), match: record, cup: completingCup?.record
        )
        let ticket = submit(
            batch, afterMatch: afterSaving, afterCup: completingCup?.afterSaving,
            installMatch: shouldPublish, installCup: { completingCup?.isCurrentSession() ?? true }
        ) { receipt in
            switch receipt {
            case .match:
                if shouldPublish() { didPublish() }
            case .cup(_, _, let result):
                if let completingCup, completingCup.isCurrentSession() { completingCup.didSave(result) }
            }
        }
        await ticket.wait()
    }

    func submit(
        _ batch: FinishBatch,
        afterMatch: (@MainActor () async -> Void)? = nil,
        afterCup: (@MainActor () async -> Void)? = nil,
        installMatch: @escaping @MainActor () -> Bool = { true },
        installCup: @escaping @MainActor () -> Bool = { true },
        receive: @escaping @MainActor (FinishReceipt) -> Void
    ) -> HistoryQueue.Ticket {
        queue.submit(id: batch.id.match) { [self] in
            let record = batch.match
            let result = await historyStore.append(record)
            if result.wasInserted {
                matchHistoryPersistenceError = result.persistenceErrorDescription.map {
                    "This match is available for this session but could not be saved: \($0)"
                }
            }
            if let description = result.persistenceErrorDescription {
                logger.error("Could not save match \(record.id, privacy: .public): \(description, privacy: .public)")
            }
            if let afterMatch { await afterMatch() }
            let canonical: MatchRecord
            if result.wasInserted {
                canonical = record
            } else {
                canonical = await historyStore.all().first { $0.id == record.id } ?? record
            }
            if installMatch(), matchRecordIDs.insert(canonical.id).inserted {
                historyRecords.insert(canonical, at: 0)
            }
            receive(.match(batch.id, canonical, result))

            guard result.wasInserted || batch.agreesWithResult(of: canonical) else { return }
            if let cup = batch.cup {
                let (saved, outcome) = await saveCup(cup, afterSaving: afterCup, shouldPublish: installCup)
                receive(.cup(batch.id, saved, outcome))
            }
        }
    }

    func appendCup(
        _ record: CupRecord,
        shouldPublish: @escaping @MainActor () -> Bool = { true }
    ) async {
        await queue.submit { [self] in
            _ = await saveCup(record, shouldPublish: shouldPublish)
        }.wait()
    }

    private func saveCup(
        _ record: CupRecord,
        afterSaving: (@MainActor () async -> Void)? = nil,
        shouldPublish: @MainActor () -> Bool
    ) async -> (CupRecord, JSONRecordAppendResult) {
        let result = await cupHistoryStore.append(record)
        if result.wasInserted {
            cupHistoryPersistenceError = result.persistenceErrorDescription.map {
                "This Party Cup is available now but could not be saved: \($0)"
            }
        }
        if let description = result.persistenceErrorDescription {
            logger.error("Could not save Party Cup \(record.id, privacy: .public): \(description, privacy: .public)")
        }
        if let afterSaving { await afterSaving() }
        let canonical: CupRecord
        if result.wasInserted {
            canonical = record
        } else {
            canonical = await cupHistoryStore.all().first { $0.id == record.id } ?? record
        }
        if shouldPublish() { installCup(canonical) }
        return (canonical, result)
    }

    private func installCup(_ record: CupRecord) {
        if cupRecordIDs.insert(record.id).inserted {
            cupRecords.insert(record, at: 0)
        }
    }

    func clear() async {
        await queue.submit { [self] in await clearSavedHistory() }.wait()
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

    func waitForPendingUpdates() async {
        // Joining the queue waits for each operation already accepted by the store.
        await queue.submit {}.wait()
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
