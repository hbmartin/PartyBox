import Foundation
import PartyBoxCore
import PartyNet
import PartySession
import Testing

private struct MissingFinalEvent: Error {}

private extension Pilot {
    func recipient(_ connection: Int, controller: Int = 0, admission: Int = 21) -> ResultRecipient {
        .init(controller: people[controller].controllerID, admission: fixtureID(admission),
              connection: fixtureID(connection))
    }

    func playToLastSave(_ session: inout ResultSession, iteration: Int = 0) throws -> FinishBatch {
        var ledger = CupLedger(id: fixtureID(300 + iteration), games: games, participants: players)
        for index in games.indices {
            let info = start(index, ledger: ledger, offset: 10 * iteration)
            let started = session.start(info)
            try #require(started)
            let end = info.startedAt.addingTimeInterval(12)
            let accepted = session.finish(info.id, outcome: outcome, endedAt: end, livePlayers: [:])
            let pending = try #require(accepted)
            #expect(session.finish(info.id, outcome: outcome, endedAt: end, livePlayers: [:]) == nil)
            ledger = try #require(pending.ledger)
            if index == 2 { return pending.batch }
            let saved = FinishReceipt.match(info.id, pending.batch.match, .inserted)
            #expect(session.receive(saved, admissions: admissions) == [
                .deliver(.match(info.id.match)), .publishMatch(pending)
            ])
        }
        throw MissingFinalEvent()
    }
}

private enum Interruption: CaseIterable {
    case recovery, restart, quit
}

@Test(arguments: Interruption.allCases, [true, false])
private func interruptedBatch(interruption: Interruption, beforeMatchReceipt: Bool) throws {
    let p = Pilot()
    var session = ResultSession(scope: p.scope)
    let batch = try p.playToLastSave(&session)
    let cup = try #require(batch.cup)
    let matchSaved = FinishReceipt.match(batch.id, batch.match, .inserted)
    let cupSaved = FinishReceipt.cup(batch.id, cup, .inserted)
    #expect(session.receive(cupSaved, admissions: p.admissions).isEmpty)
    if !beforeMatchReceipt {
        #expect(session.receive(matchSaved, admissions: p.admissions).count == 2)
    }
    switch interruption {
    case .recovery: session.changeScope(to: .init(party: p.scope.party, run: fixtureID(505)))
    case .restart: session.changeScope(to: .init(party: fixtureID(504), run: fixtureID(505)))
    case .quit: session.changeScope(to: nil)
    }
    #expect(session.receive(matchSaved, admissions: [:]).isEmpty)
    #expect(session.receive(cupSaved, admissions: [:]).isEmpty)
    #expect(session.progress == .idle)
    #expect(session.claim(for: p.recipient(501, admission: 502)) == (interruption == .recovery ? [.cup(cup.id)] : []))
    #expect(session.claim(for: p.recipient(503, controller: 2)).isEmpty)
}

@Test(arguments: [true, false], [true, false])
func retainedResultsAreScopedToTheAdmissionAndParty(clearMatches: Bool, clearCups: Bool) throws {
    let p = Pilot()
    var session = ResultSession(scope: p.scope)
    let batch = try p.playToLastSave(&session)
    let cup = try #require(batch.cup)
    let failed = JSONRecordAppendResult.insertedWithPersistenceFailure(errorDescription: "disk full")
    let matchSaved = FinishReceipt.match(batch.id, batch.match, failed)
    let cupSaved = FinishReceipt.cup(batch.id, cup, failed)
    #expect(session.receive(matchSaved, admissions: p.admissions).first == .deliver(.match(batch.match.id)))
    #expect(session.receive(matchSaved, admissions: p.admissions).isEmpty)
    #expect(session.receive(cupSaved, admissions: p.admissions) == [.deliver(.cup(cup.id)), .publishCup(cup)])
    let matches = cup.matchRecordIDs.map(ResultReference.match)
    #expect(session.claim(for: p.recipient(70)) == matches + [.cup(cup.id)])
    #expect(session.claim(for: p.recipient(70)).isEmpty)
    #expect(session.claim(for: p.recipient(71)) == matches + [.cup(cup.id)])
    #expect(session.claim(for: p.recipient(72, admission: 99)) == [.cup(cup.id)])
    #expect(session.claim(for: p.recipient(73, controller: 2)).isEmpty)
    session.cleared(matches: clearMatches, cups: clearCups)
    #expect(session.receive(cupSaved, admissions: p.admissions).isEmpty)
    #expect(session.receive(matchSaved, admissions: p.admissions).isEmpty)
    let expected: [ResultReference] = (clearMatches ? [] : matches) + (clearCups ? [] : [.cup(cup.id)])
    #expect(session.claim(for: p.recipient(74)) == expected)
    session.expire(p.players[0].controllerID, keeping: nil)
    #expect(session.claim(for: p.recipient(75)) == (clearCups ? [] : [.cup(cup.id)]))
}

@Test func replayLimitsAndCanonicalDuplicate() throws {
    let p = Pilot()
    var session = ResultSession(scope: p.scope)
    var matchIDs: [UUID] = []
    var cups: [CupRecord] = []
    for iteration in 0...9 {
        let batch = try p.playToLastSave(&session, iteration: iteration)
        let cup = try #require(batch.cup)
        matchIDs += cup.matchRecordIDs
        _ = session.receive(.match(batch.id, batch.match, .inserted), admissions: p.admissions)
        if iteration == 9 {
            let canonical = CupRecord(
                id: cup.id, endedAt: cup.endedAt, gameIDs: [], matchRecordIDs: [], standings: []
            )
            let effects = session.receive(.cup(batch.id, canonical, .duplicate), admissions: p.admissions)
            #expect(effects == [.publishCup(canonical)])
        } else {
            cups.append(cup)
            _ = session.receive(.cup(batch.id, cup, .inserted), admissions: p.admissions)
        }
    }
    let expected = matchIDs.suffix(8).map(ResultReference.match) + cups.suffix(8).map { .cup($0.id) }
    #expect(session.claim(for: p.recipient(404)) == expected)
}
