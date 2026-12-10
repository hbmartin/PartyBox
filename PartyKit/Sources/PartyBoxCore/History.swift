import Foundation
import PartyNet

public enum MatchParticipantOutcome: String, Codable, Equatable, Sendable {
    case won, lost, forfeited, practice, draw
}

public struct MatchMetric: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let value: String

    public init(id: String, label: String, value: String) {
        self.id = id
        self.label = label
        self.value = value
    }
}

public struct MatchParticipant: Codable, Equatable, Sendable {
    public let controllerID: ControllerID
    public let displayName: String
    public let colorHex: String
    public let outcome: MatchParticipantOutcome
    public let kind: PlayerKind

    public init(
        controllerID: ControllerID,
        displayName: String,
        colorHex: String,
        outcome: MatchParticipantOutcome,
        kind: PlayerKind = .human
    ) {
        self.controllerID = controllerID
        self.displayName = displayName
        self.colorHex = colorHex
        self.outcome = outcome
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case controllerID, displayName, colorHex, outcome, kind
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        controllerID = try values.decode(ControllerID.self, forKey: .controllerID)
        displayName = try values.decode(String.self, forKey: .displayName)
        colorHex = try values.decode(String.self, forKey: .colorHex)
        outcome = try values.decode(MatchParticipantOutcome.self, forKey: .outcome)
        kind = try values.decodeIfPresent(PlayerKind.self, forKey: .kind) ?? .human
    }
}

public struct MatchRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let gameID: String
    public let gameTitle: String
    public let endedAt: Date
    public let durationSeconds: Double
    public let modifierTitle: String?
    public let participants: [MatchParticipant]
    public let metrics: [MatchMetric]

    public init(id: UUID = UUID(), gameID: String, gameTitle: String, endedAt: Date, durationSeconds: Double, modifierTitle: String?, participants: [MatchParticipant], metrics: [MatchMetric]) {
        self.id = id
        self.gameID = gameID
        self.gameTitle = gameTitle
        self.endedAt = endedAt
        self.durationSeconds = max(0, durationSeconds)
        self.modifierTitle = modifierTitle
        self.participants = participants
        self.metrics = metrics
    }

    public var humanCount: Int { participants.count { $0.kind == .human } }
    public var botCount: Int { participants.count { $0.kind == .bot } }
    public var isPractice: Bool { humanCount == 1 && botCount == 0 }
    public var isSoloBotMatch: Bool { humanCount == 1 && botCount > 0 }
    public var isPartyMatch: Bool { humanCount >= 2 }
    public var isCompetitive: Bool { isPartyMatch }
}

public struct PersonalMatchParticipant: Codable, Equatable, Sendable {
    public let displayName: String
    public let colorHex: String
    public let outcome: MatchParticipantOutcome
    public let kind: PlayerKind

    public init(
        displayName: String,
        colorHex: String,
        outcome: MatchParticipantOutcome,
        kind: PlayerKind = .human
    ) {
        self.displayName = displayName
        self.colorHex = colorHex
        self.outcome = outcome
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case displayName, colorHex, outcome, kind
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try values.decode(String.self, forKey: .displayName)
        colorHex = try values.decode(String.self, forKey: .colorHex)
        outcome = try values.decode(MatchParticipantOutcome.self, forKey: .outcome)
        kind = try values.decodeIfPresent(PlayerKind.self, forKey: .kind) ?? .human
    }
}

public struct PersonalMatchRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let gameID: String
    public let gameTitle: String
    public let endedAt: Date
    public let durationSeconds: Double
    public let modifierTitle: String?
    public let participants: [PersonalMatchParticipant]
    public let ownOutcome: MatchParticipantOutcome
    public let metrics: [MatchMetric]

    public init(record: MatchRecord, controllerID: ControllerID) {
        id = record.id
        gameID = record.gameID
        gameTitle = record.gameTitle
        endedAt = record.endedAt
        durationSeconds = record.durationSeconds
        modifierTitle = record.modifierTitle
        metrics = record.metrics
        participants = record.participants.map {
            .init(
                displayName: $0.displayName,
                colorHex: $0.colorHex,
                outcome: $0.outcome,
                kind: $0.kind
            )
        }
        ownOutcome = record.participants.first { $0.controllerID == controllerID }?.outcome ?? .lost
    }

    public var humanCount: Int { participants.count { $0.kind == .human } }
    public var botCount: Int { participants.count { $0.kind == .bot } }
    public var isPractice: Bool { humanCount == 1 && botCount == 0 }
    public var isSoloBotMatch: Bool { humanCount == 1 && botCount > 0 }
    public var isPartyMatch: Bool { humanCount >= 2 }
    public var isCompetitive: Bool { isPartyMatch }
}

public struct CupStandingRecord: Codable, Equatable, Sendable {
    public let controllerID: ControllerID
    public let displayName: String
    public let colorHex: String
    public let kind: PlayerKind
    public let rank: Int
    public let points: Int
    public let eventWins: Int

    public init(
        controllerID: ControllerID,
        displayName: String,
        colorHex: String,
        kind: PlayerKind,
        rank: Int,
        points: Int,
        eventWins: Int
    ) {
        self.controllerID = controllerID
        self.displayName = displayName
        self.colorHex = colorHex
        self.kind = kind
        self.rank = max(1, rank)
        self.points = max(0, points)
        self.eventWins = max(0, eventWins)
    }
}

public struct CupRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let endedAt: Date
    public let gameIDs: [String]
    public let matchRecordIDs: [UUID]
    public let standings: [CupStandingRecord]

    public init(
        id: UUID = UUID(),
        endedAt: Date,
        gameIDs: [String],
        matchRecordIDs: [UUID],
        standings: [CupStandingRecord]
    ) {
        self.id = id
        self.endedAt = endedAt
        self.gameIDs = gameIDs
        self.matchRecordIDs = matchRecordIDs
        self.standings = standings.sorted { $0.rank < $1.rank }
    }

    public var champions: [CupStandingRecord] { standings.filter { $0.rank == 1 } }
}

public struct PersonalCupRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let endedAt: Date
    public let gameIDs: [String]
    public let rank: Int
    public let points: Int
    public let eventWins: Int
    public let participantCount: Int
    public let isChampion: Bool
    public let isCoChampion: Bool?
    /// One plus the number of players who finished ahead. Older records omit this value.
    public let finishPosition: Int?

    public init?(record: CupRecord, controllerID: ControllerID) {
        guard let own = record.standings.first(where: { $0.controllerID == controllerID }) else {
            return nil
        }
        id = record.id
        endedAt = record.endedAt
        gameIDs = record.gameIDs
        participantCount = record.standings.count
        rank = own.rank
        finishPosition = 1 + record.standings.count { $0.rank < own.rank }
        points = own.points
        eventWins = own.eventWins
        isChampion = own.rank == 1
        isCoChampion = isChampion && record.champions.count > 1 ? true : nil
    }

    /// The recorded competition position, or the displayed rank for older records.
    /// A contradictory or out-of-range placement has no validated position.
    public var validatedFinishPosition: Int? {
        let position = finishPosition ?? rank
        guard rank >= 1, position >= rank, position <= participantCount,
              rank != 1 || position == 1 else { return nil }
        return position
    }

    public var isRankOneChampion: Bool {
        isChampion && validatedFinishPosition == 1
    }

    public var isPodiumFinish: Bool {
        guard let position = validatedFinishPosition else { return false }
        return position <= 3
    }
}

public struct CupStatistics: Equatable, Sendable {
    public let played: Int
    public let won: Int
    public let podiums: Int
}

public struct HistoryStatistics: Equatable, Sendable {
    public let played: Int
    public let won: Int
    public var winRate: Double { played == 0 ? 0 : Double(won) / Double(played) }
}

public struct LeaderboardEntry: Identifiable, Equatable, Sendable {
    public let id: ControllerID
    public let displayName: String
    public let colorHex: String
    public let statistics: HistoryStatistics
}

public enum HistoryAggregation {
    public static func leaderboard(_ records: [MatchRecord]) -> [LeaderboardEntry] {
        var values: [ControllerID: (name: String, color: String, played: Int, won: Int, date: Date)] = [:]
        for record in records.sorted(by: { $0.endedAt < $1.endedAt }) where record.isPartyMatch {
            for participant in record.participants where participant.kind == .human {
                var current = values[participant.controllerID] ?? (participant.displayName, participant.colorHex, 0, 0, .distantPast)
                current.played += 1
                if participant.outcome == .won { current.won += 1 }
                if record.endedAt >= current.date {
                    current.name = participant.displayName
                    current.color = participant.colorHex
                    current.date = record.endedAt
                }
                values[participant.controllerID] = current
            }
        }
        return values.map { id, value in
            LeaderboardEntry(id: id, displayName: value.name, colorHex: value.color, statistics: .init(played: value.played, won: value.won))
        }.sorted {
            if $0.statistics.won != $1.statistics.won { return $0.statistics.won > $1.statistics.won }
            if $0.statistics.winRate != $1.statistics.winRate { return $0.statistics.winRate > $1.statistics.winRate }
            if $0.statistics.played != $1.statistics.played { return $0.statistics.played > $1.statistics.played }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    public static func personal(_ records: [PersonalMatchRecord]) -> HistoryStatistics {
        let competitive = records.filter(\.isPartyMatch)
        return HistoryStatistics(played: competitive.count, won: competitive.count { $0.ownOutcome == .won })
    }

    public static func solo(_ records: [PersonalMatchRecord]) -> HistoryStatistics {
        let solo = records.filter(\.isSoloBotMatch)
        return HistoryStatistics(played: solo.count, won: solo.count { $0.ownOutcome == .won })
    }

    public static func cups(_ records: [PersonalCupRecord]) -> CupStatistics {
        CupStatistics(
            played: records.count,
            won: records.count(where: \.isRankOneChampion),
            podiums: records.count(where: \.isPodiumFinish)
        )
    }
}

public enum JSONRecordAppendResult: Equatable, Sendable {
    case duplicate
    case inserted
    case insertedWithPersistenceFailure(errorDescription: String)

    public var wasInserted: Bool {
        switch self {
        case .duplicate: false
        case .inserted, .insertedWithPersistenceFailure: true
        }
    }

    public var persistenceErrorDescription: String? {
        guard case .insertedWithPersistenceFailure(let errorDescription) = self else { return nil }
        return errorDescription
    }
}

public actor JSONRecordStore<Record: Codable & Identifiable & Sendable> where Record.ID == UUID {
    private struct Archive: Codable {
        let version: Int
        let records: [Record]
        let clearedRecordIDs: Set<UUID>?
    }
    private let fileURL: URL?
    private var records: [Record]
    private var clearedRecordIDs: Set<UUID> = []

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        guard let fileURL else {
            records = []
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            records = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        if let archive = try? decoder.decode(Archive.self, from: data), archive.version == 1 {
            records = archive.records
            clearedRecordIDs = archive.clearedRecordIDs ?? []
        } else {
            records = []
            let suffix = Int(Date().timeIntervalSince1970)
            let backupURL = fileURL.deletingPathExtension()
                .appendingPathExtension("corrupt-\(suffix).json")
            try? FileManager.default.moveItem(at: fileURL, to: backupURL)
        }
    }

    public func all() -> [Record] { records }

    public func append(_ record: Record) -> JSONRecordAppendResult {
        guard !clearedRecordIDs.contains(record.id),
              !records.contains(where: { $0.id == record.id }) else { return .duplicate }
        records.append(record)
        do {
            try persist(records: records, clearedRecordIDs: clearedRecordIDs)
            return .inserted
        } catch {
            return .insertedWithPersistenceFailure(errorDescription: error.localizedDescription)
        }
    }

    /// Remember deleted IDs when the source can replay records after a clear.
    public func clear(rememberingRecordIDs: Bool = false) throws {
        var updatedClearedIDs = clearedRecordIDs
        if rememberingRecordIDs { updatedClearedIDs.formUnion(records.map(\.id)) }
        try persist(records: [], clearedRecordIDs: updatedClearedIDs)
        records.removeAll()
        clearedRecordIDs = updatedClearedIDs
    }

    private func persist(records: [Record], clearedRecordIDs: Set<UUID>) throws {
        guard let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let archive = Archive(version: 1, records: records, clearedRecordIDs: clearedRecordIDs.isEmpty ? nil : clearedRecordIDs)
        try encoder.encode(archive).write(to: fileURL, options: .atomic)
    }
}
