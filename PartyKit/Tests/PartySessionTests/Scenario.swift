import Testing

/// Keep the event with the observed output so failures identify the first bad step.
struct ScenarioStep<Event: Equatable, Output: Equatable>: Equatable {
    let event: Event
    let output: Output
}

func runScenario<State, Event: Equatable, Output: Equatable>(
    from initial: State, events: [Event], apply: (inout State, Event) -> Output
) -> [ScenarioStep<Event, Output>] {
    var state = initial
    return events.map { ScenarioStep(event: $0, output: apply(&state, $0)) }
}

func expectSameTrace<Event, Output>(
    _ first: [ScenarioStep<Event, Output>], _ second: [ScenarioStep<Event, Output>],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    for (index, pair) in zip(first, second).enumerated() where pair.0 != pair.1 {
        Issue.record("Step \(index + 1) expected \(pair.0), got \(pair.1)", sourceLocation: sourceLocation)
        return
    }
    #expect(first.count == second.count, sourceLocation: sourceLocation)
}
