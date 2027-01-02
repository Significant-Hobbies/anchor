import AnchorCore
import Foundation

@MainActor
func runDiagnostics(allowsOnDeviceModel: Bool = true) async -> Bool {
    let availability = TaggingService.availability
    print("Apple Intelligence: \(availability)")
    print(allowsOnDeviceModel ? availability.explanation : "Diagnostics use built-in rules (--heuristic-only).")
    print("")

    let cases: [(String, DistractionKind)] = [
        ("Slack from Ravi about the invoice", .message),
        ("Roommate walked in to chat", .person),
        ("Phone buzzed with a delivery alert", .notification),
        ("Opened Hacker News without thinking", .socialFeed),
        ("Ended up reading three Wikipedia pages on typography", .rabbitHole),
        ("Remembered I never replied to the landlord", .wanderingThought),
        ("Jumped over to fix an unrelated bug", .otherWork),
        ("Standup ran over", .meeting),
    ]
    let service = TaggingService(allowsOnDeviceModel: allowsOnDeviceModel)
    var correct = 0
    for (note, expected) in cases {
        let result = await service.classifyDistraction(note: note, duringGoal: "Ship the auth rewrite")
        let ok = result.kind == expected
        if ok { correct += 1 }
        print("\(ok ? "ok  " : "MISS") \(note)")
        print("     got \(result.kind.rawValue) (expected \(expected.rawValue)) via \(result.source.rawValue)")
    }
    print("\nDistractions: \(correct)/\(cases.count)")

    let goals: [(String, GoalTheme)] = [
        ("Finish the token refresh", .building),
        ("Draft the launch post", .writing),
        ("Study for the exam", .learning),
        ("Do my taxes", .admin),
    ]
    var goalsCorrect = 0
    for (title, expected) in goals {
        let result = await service.classifyGoal(title: title, notes: "")
        let ok = result.theme == expected
        if ok { goalsCorrect += 1 }
        print("\(ok ? "ok  " : "MISS") \(title) -> \(result.theme.rawValue) (expected \(expected.rawValue))")
    }
    print("Goals: \(goalsCorrect)/\(goals.count)")
    var activities: [(String, ActivityCategory)] = [
        ("Daily Engineering StandUp", .meeting), ("Product Data Sync", .meeting),
        ("Gym", .fitness), ("Game", .leisure), ("Lunch", .meal)
    ]
    if allowsOnDeviceModel && availability.isAvailable {
        // Deliberately omit all keyword cues to exercise structured model output.
        activities.append(("Strength training at the weight room", .fitness))
    }
    var activitiesCorrect = 0
    for (title, expected) in activities {
        let result = await service.classifyActivity(title)
        if result == expected { activitiesCorrect += 1 }
        print("\(title) -> \(result.rawValue) (expected \(expected.rawValue))")
    }
    print("Activities: \(activitiesCorrect)/\(activities.count)")
    return correct == cases.count && goalsCorrect == goals.count && activitiesCorrect == activities.count
}

let passed = await runDiagnostics(
    allowsOnDeviceModel: !CommandLine.arguments.contains("--heuristic-only")
)
exit(passed ? EXIT_SUCCESS : EXIT_FAILURE)
