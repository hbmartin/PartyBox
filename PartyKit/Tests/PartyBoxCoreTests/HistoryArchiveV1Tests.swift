import Foundation
import Testing
import PartyBoxCore

@Suite("History archive v1 compatibility")
struct HistoryArchiveV1Tests {
    // Keep these independent of the current Codable models. A simultaneous reader and
    // writer change must not silently change the files that an older build can read.
    private let matches = """
    {
      "version": 1,
      "records": [
        {
          "id": "10000000-0000-0000-0000-000000000001",
          "gameID": "pong", "gameTitle": "Pong", "endedAt": 1700000000125, "durationSeconds": 20,
          "participants": [
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000001"},"displayName":"Ada","colorHex":"#32E6FF","kind":"human","outcome":"won"},
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000002"},"displayName":"Bo","colorHex":"#FFAA00","kind":"human","outcome":"lost"}
          ],
          "metrics": [{"id":"score","label":"Score","value":"3"}]
        },
        {
          "id": "10000000-0000-0000-0000-000000000002",
          "gameID": "sky-hop", "gameTitle": "Sky Hop", "endedAt": 1700000030000, "durationSeconds": 15,
          "participants": [
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000001"},"displayName":"Ada","colorHex":"#32E6FF","kind":"human","outcome":"won"},
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000002"},"displayName":"Bo","colorHex":"#FFAA00","kind":"human","outcome":"lost"}
          ],
          "metrics": []
        },
        {
          "id": "10000000-0000-0000-0000-000000000003",
          "gameID": "turbo-loop", "gameTitle": "Turbo Loop", "endedAt": 1700000060000, "durationSeconds": 25,
          "participants": [
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000001"},"displayName":"Ada","colorHex":"#32E6FF","kind":"human","outcome":"won"},
            {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000002"},"displayName":"Bo","colorHex":"#FFAA00","kind":"human","outcome":"lost"}
          ],
          "metrics": []
        }
      ]
    }
    """

    private let cups = """
    {
      "version": 1,
      "records": [{
        "id": "30000000-0000-0000-0000-000000000001",
        "endedAt": 1700000060125,
        "gameIDs": ["pong", "sky-hop", "turbo-loop"],
        "matchRecordIDs": [
          "10000000-0000-0000-0000-000000000001",
          "10000000-0000-0000-0000-000000000002",
          "10000000-0000-0000-0000-000000000003"
        ],
        "standings": [
          {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000001"},"displayName":"Ada","colorHex":"#32E6FF","kind":"human","rank":1,"points":24,"eventWins":3},
          {"controllerID":{"rawValue":"20000000-0000-0000-0000-000000000002"},"displayName":"Bo","colorHex":"#FFAA00","kind":"human","rank":2,"points":18,"eventWins":0}
        ]
      }]
    }
    """

    @Test func hostArchivesRetainOrderedMatchesAndCupStandings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let events: [MatchRecord] = try await roundTrip(matches, at: directory.appendingPathComponent("history-v1.json"))
        let results: [CupRecord] = try await roundTrip(cups, at: directory.appendingPathComponent("cups-v1.json"))
        try #require(events.count == 3)
        try #require(results.count == 1)
        let cup = results[0]
        #expect(events[0].endedAt == Date(timeIntervalSince1970: 1_700_000_000.125))
        #expect(cup.gameIDs == events.map(\.gameID))
        #expect(cup.matchRecordIDs == events.map(\.id))
        #expect(cup.standings.map(\.points) == [24, 18])
        #expect(cup.standings.map(\.eventWins) == [3, 0])
        for event in events {
            #expect(event.participants.map(\.controllerID) == cup.standings.map(\.controllerID))
            #expect(event.participants.map(\.outcome) == [.won, .lost])
        }
    }

    private func roundTrip<Record: Codable & Identifiable & Sendable>(
        _ fixture: String, at url: URL
    ) async throws -> [Record] where Record.ID == UUID {
        let input = Data(fixture.utf8)
        try input.write(to: url)
        let records = await JSONRecordStore<Record>(fileURL: url).all()
        try #require(!records.isEmpty)

        // Write to an empty archive so the duplicate check cannot hide an encoding change.
        let output = url.appendingPathExtension("new")
        let writer = JSONRecordStore<Record>(fileURL: output)
        for record in records {
            let result = await writer.append(record)
            try #require(result == .inserted)
        }
        let expected = try #require(JSONSerialization.jsonObject(with: input) as? NSDictionary)
        let actual = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? NSDictionary)
        #expect(actual == expected)
        return records
    }
}
