import XCTest

@MainActor
final class AnchorIOSUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testHostedReplicaSurfacesRenderUsingSyntheticLocalStore() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_HOSTED_FIXTURE"] = "1"
        app.launchEnvironment["ANCHOR_DEMO_DATA"] = "1"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Hosted journal is synced."].waitForExistence(timeout: 10))
        let tabs = app.segmentedControls["anchor.hosted.tabs"]
        for tab in ["Today", "Schedule", "Analysis", "Goals"] {
            let compact = app.buttons["anchor.hosted.tab." + tab.lowercased()]
            let button = compact.exists ? compact : tabs.buttons[tab]
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            if !button.isHittable {
                app.scrollViews["anchor.hosted.tabs"].swipeLeft()
            }
            button.tap()
            if tab == "Today" { XCTAssertTrue(app.buttons["Start"].waitForExistence(timeout: 4)) }
            if tab == "Schedule" { XCTAssertTrue(app.buttons["Add block"].waitForExistence(timeout: 4)) }
            if tab == "Goals" {
                XCTAssertTrue(app.staticTexts["Synthetic learning outcome"].waitForExistence(timeout: 4))
                XCTAssertTrue(app.buttons["Weekly review"].waitForExistence(timeout: 4))
            }
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Hosted Anchor \(tab)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app.buttons["Weekly review"].tap()
        XCTAssertTrue(app.staticTexts["Weekly review"].waitForExistence(timeout: 4))
        keepScreenshot(app, named: "Hosted Anchor weekly goal review")
        app.buttons["Hosted journal settings"].tap()
        app.buttons["Private note history"].tap()
        XCTAssertTrue(app.staticTexts["Synthetic private note retained after a planner edit."].waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Hosted Anchor private note history")
        app.buttons["Done"].tap()
        app.terminate()
        app.launchEnvironment["ANCHOR_HOSTED_CONFLICT_FIXTURE"] = "1"
        app.launch()
        let reload = app.buttons["Reload hosted journal"]
        XCTAssertTrue(reload.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Keep a copy of unsynced edits"].exists)
        keepScreenshot(app, named: "Hosted Anchor conflict recovery")
        reload.tap()
        XCTAssertTrue(app.buttons["Reload"].waitForExistence(timeout: 4))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(reload.exists)
    }

    func testHostedReadOnlyRemindersSettingsAndTodayOverlay() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_HOSTED_FIXTURE"] = "1"
        app.launchEnvironment["ANCHOR_HOSTED_REMINDERS_FIXTURE"] = "1"
        app.launchEnvironment["ANCHOR_DEMO_DATA"] = "1"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Hosted journal is synced."].waitForExistence(timeout: 10))

        func openSettings() -> XCUIElement {
            app.buttons["Hosted journal settings"].tap()
            app.buttons["Apple Reminders"].tap()
            let toggle = app.switches["Show Apple Reminders in Today"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            return toggle
        }
        func reveal(_ element: XCUIElement) {
            for _ in 0..<8 where !element.isHittable { app.swipeUp() }
            XCTAssertTrue(element.isHittable)
        }

        let toggle = openSettings()
        if toggle.value as? String == "1" { toggle.tap() }
        toggle.tap()
        let selectedList = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Reminders list")).firstMatch
        XCTAssertTrue(selectedList.waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Hosted read-only Reminders settings")
        app.buttons["Done"].tap()

        let reminder = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Synthetic reminder")).firstMatch
        reveal(reminder)
        let status = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Read only · Updated ")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Hosted read-only Reminders Today")
        let disable = openSettings()
        XCTAssertEqual(disable.value as? String, "1")
        disable.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(reminder.waitForNonExistence(timeout: 5))

        let compact = app.buttons["anchor.hosted.tab.schedule"]
        let schedule = compact.exists ? compact : app.segmentedControls["anchor.hosted.tabs"].buttons["Schedule"]
        XCTAssertTrue(schedule.waitForExistence(timeout: 4))
        if !schedule.isHittable { app.scrollViews["anchor.hosted.tabs"].swipeLeft() }
        schedule.tap()
        let linkedTitle = app.staticTexts["Synthetic linked planner entry"]
        reveal(linkedTitle)
        let linkedState = app.staticTexts["anchor.hosted.plan.state.f19df8fe-421e-4e97-8c94-5fc76e861cb1"]
        XCTAssertTrue(linkedState.waitForExistence(timeout: 5))
        XCTAssertEqual(linkedState.label, "planned")
        keepScreenshot(app, named: "Hosted legacy linked planner entry remains planned")
    }

    func testHostedCalendarPreviewAndSettingsStayNativeAndReadOnlyWithoutPublisher() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_HOSTED_FIXTURE"] = "1"
        app.launchEnvironment["ANCHOR_HOSTED_CALENDAR_FIXTURE"] = "1"
        app.launchEnvironment["ANCHOR_DEMO_DATA"] = "1"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Hosted journal is synced."].waitForExistence(timeout: 10))
        let preview = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Local calendar preview (1)")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        preview.tap()
        XCTAssertTrue(app.staticTexts["Synthetic calendar preview"].waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Hosted local calendar preview")
        app.buttons["Hosted journal settings"].tap()
        app.buttons["Calendars"].tap()
        XCTAssertTrue(app.staticTexts["Shared calendar"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Fixture Calendar"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Publish from this device"].isEnabled)
        XCTAssertTrue(app.staticTexts["Use Google via Apple Calendar."].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["anchor.calendar.connect"].exists)
        keepScreenshot(app, named: "Hosted Calendar settings without publisher")
        app.buttons["Done"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
    }

    func testDayBriefKeepsTodayAndTomorrowSeparateAndOpensSchedule() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-day-brief-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        let editToday = app.buttons["anchor.three-things.edit-today"]
        XCTAssertTrue(editToday.waitForExistence(timeout: 5))
        editToday.tap()
        let field = app.textFields["anchor.three-things.field.0"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        let keyboardIntroduction = app.staticTexts[
            "Speed up your typing by sliding your finger across the letters to compose a word."
        ]
        if keyboardIntroduction.waitForExistence(timeout: 2) { app.buttons["Continue"].firstMatch.tap() }
        field.typeText("Write the launch note")
        app.buttons["anchor.three-things.save"].tap()

        let priority = app.buttons["anchor.three-things.toggle.0"]
        XCTAssertTrue(priority.waitForExistence(timeout: 4))
        priority.tap()
        XCTAssertEqual(priority.value as? String, "Done")

        let previous = app.buttons["anchor.three-things.previous"]
        let next = app.buttons["anchor.three-things.next"]
        previous.tap()
        XCTAssertFalse(previous.isEnabled)
        XCTAssertFalse(priority.exists)
        next.tap()
        XCTAssertEqual(priority.value as? String, "Done")
        next.tap()
        XCTAssertFalse(next.isEnabled)
        XCTAssertFalse(priority.exists)
        let editTomorrow = app.buttons["anchor.three-things.edit-tomorrow"]
        if !editTomorrow.isHittable { app.swipeUp() }
        XCTAssertTrue(editTomorrow.isHittable)
        editTomorrow.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Read SwiftData docs")
        app.buttons["anchor.three-things.save"].tap()
        XCTAssertTrue(app.staticTexts["Read SwiftData docs"].waitForExistence(timeout: 4))

        app.terminate()
        app.launch()
        XCTAssertTrue(priority.waitForExistence(timeout: 5))
        XCTAssertEqual(priority.label, "Write the launch note")
        XCTAssertEqual(priority.value as? String, "Done")
        XCTAssertFalse(app.staticTexts["Read SwiftData docs"].exists)
        next.tap()
        XCTAssertTrue(app.staticTexts["Read SwiftData docs"].exists)
        previous.tap()
        keepScreenshot(app, named: "anchor-day-brief")

        app.buttons["anchor.day-brief.open-schedule"].tap()
        XCTAssertTrue(app.buttons.ci("Choose date").waitForExistence(timeout: 5))
    }

    // A timetable card is a button. A similarly named static text can be
    // the Today-only summary, which is absent on the destination day.
    private func scheduledEntry(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Actions for " + title)).firstMatch
    }

    func testDayCanBeCopiedWithoutReplacingTheOriginal() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-copy-day-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()
        app.tabBars.buttons.ci("Schedule").tap()
        app.descendants(matching: .any)["anchor.today.tools"].firstMatch.tap()
        let add = app.buttons["anchor.today.add-scheduled"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let title = app.textFields.ci("What will you do?")
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        // The inline editor can focus automatically. On a fresh simulator
        // QuickPath may cover it before a deliberate tap, or appear afterward.
        let keyboardIntroduction = app.staticTexts[
            "Speed up your typing by sliding your finger across the letters to compose a word."
        ]
        func dismissKeyboardIntroduction() {
            if keyboardIntroduction.exists {
                app.buttons["Continue"].firstMatch.tap()
                XCTAssertTrue(keyboardIntroduction.waitForNonExistence(timeout: 3))
            }
        }
        let editorOrIntroduction = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in title.isHittable || keyboardIntroduction.exists }, object: nil
        )
        guard XCTWaiter.wait(for: [editorOrIntroduction], timeout: 5) == .completed else {
            XCTFail("The editor or first-use keyboard introduction must appear")
            return
        }
        if keyboardIntroduction.waitForExistence(timeout: 2) { dismissKeyboardIntroduction() }
        let titleReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in title.isHittable }, object: nil
        )
        guard XCTWaiter.wait(for: [titleReady], timeout: 5) == .completed else {
            XCTFail("The entry title must become hittable before typing")
            return
        }
        title.tap()
        let keyboardOrIntroduction = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in app.keyboards.firstMatch.exists || keyboardIntroduction.exists }, object: nil
        )
        guard XCTWaiter.wait(for: [keyboardOrIntroduction], timeout: 5) == .completed else {
            XCTFail("Focusing the title must present the keyboard or its first-use introduction")
            return
        }
        // The intro can still arrive just after the keyboard is shown.
        if keyboardIntroduction.waitForExistence(timeout: 2) { dismissKeyboardIntroduction() }
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("Tapping the entry title must open the keyboard before typing")
            return
        }
        title.typeText("Read the next chapter")
        XCTAssertEqual(title.value as? String, "Read the next chapter",
                       "The entry title must contain the intended text before saving")
        app.buttons.ci("Save").tap()
        XCTAssertTrue(scheduledEntry("Read the next chapter", in: app).waitForExistence(timeout: 4))
        app.buttons.ci("anchor.today.tools").tap()
        app.buttons.ci("anchor.today.copy-day").tap()
        XCTAssertTrue(app.buttons.ci("Copy entries").waitForExistence(timeout: 3))
        app.buttons.ci("Copy entries").tap()
        XCTAssertTrue(app.buttons.ci("Copy entries").waitForNonExistence(timeout: 3))
        XCTAssertTrue(scheduledEntry("Read the next chapter", in: app).waitForExistence(timeout: 4))
        app.buttons.ci("Go to today").tap()
        XCTAssertTrue(scheduledEntry("Read the next chapter", in: app).waitForExistence(timeout: 4))
        app.terminate()
        app.launch()
        app.tabBars.buttons.ci("Schedule").tap()
        XCTAssertTrue(scheduledEntry("Read the next chapter", in: app).waitForExistence(timeout: 4))
        keepScreenshot(app, named: "anchor-simple-day-copy")
    }

    func testFocusInterruptionAndReturnJourneyPersists() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "~/tmp/anchor-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        XCTAssertTrue(app.tabBars.buttons.ci("Today").exists)
        app.tabBars.buttons.ci("Today").tap()

        let intention = app.textFields.ci("Add an activity")
        XCTAssertTrue(intention.waitForExistence(timeout: 5))
        intention.tap()
        intention.typeText("Finish the release")
        let start = app.buttons.ci("Start focusing")
        XCTAssertTrue(start.waitForExistence(timeout: 3))
        XCTAssertTrue(start.isHittable)
        start.tap()
        XCTAssertTrue(app.staticTexts.ci("Finish the release").waitForExistence(timeout: 4))

        let capture = app.buttons.ci("Log interruption")
        XCTAssertTrue(capture.waitForExistence(timeout: 3))
        XCTAssertTrue(capture.isHittable)
        capture.tap()

        let note = app.textFields.ci("What interrupted you?")
        XCTAssertTrue(note.waitForExistence(timeout: 3))
        note.tap()
        note.typeText("Check the build status")
        app.buttons.ci("Done").tap()
        app.buttons.ci("anchor.capture.pause").tap()
        app.terminate()
        app.launch()
        app.tabBars.buttons.ci("Today").tap()
        XCTAssertTrue(app.staticTexts.ci("Finish the release").waitForExistence(timeout: 4))
        let resume = app.buttons.ci("Resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 3))
        resume.tap()
        let decline = app.buttons.ci("Nothing — just a break")
        XCTAssertTrue(decline.waitForExistence(timeout: 3))
        decline.tap()

        app.buttons.ci("End session").tap()
        app.tabBars.buttons.ci("Analysis").tap()
        assertVisibleParkedNote("Check the build status", in: app)
        app.terminate()
        app.launch()
        app.tabBars.buttons.ci("Analysis").tap()
        assertVisibleParkedNote("Check the build status", in: app)
        keepScreenshot(app, named: "anchor-focus-history-after-relaunch")
    }

    #if ANCHOR_LOCAL_ONLY
    func testAppleSignInPrecedesPlannerAndOnboarding() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-locked-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_TEST_APPLE_GATE"] = "1"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        XCTAssertTrue(app.staticTexts["anchor.account.required"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["anchor.account.apple-sign-in"].exists)
        XCTAssertFalse(app.tabBars.buttons.ci("Today").exists)
        XCTAssertFalse(app.buttons.ci("Continue locally").exists)
        XCTAssertFalse(app.buttons.ci("Continue with Google").exists)
        keepScreenshot(app, named: "anchor-apple-account-required")
    }
    #endif

    func testInterruptionFirstOnboardingStartsARealSession() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-onboarding-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_DEMO"] = "1"
        app.launch()

        XCTAssertTrue(app.staticTexts.ci("Plan the day. Learn what moved it.").waitForExistence(timeout: 5))
        app.buttons.ci("Choose what to protect").tap()
        XCTAssertTrue(app.staticTexts.ci("What tends to take more time than you want?").waitForExistence(timeout: 4))
        app.buttons.matching(NSPredicate(format: "label ==[c] %@", "Short videos")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Continue with")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts.ci("What do you want that time to make room for?").waitForExistence(timeout: 4))
        app.buttons.matching(NSPredicate(format: "label ==[c] %@", "More creativity")).firstMatch.tap()
        app.buttons.ci("Continue").tap()

        XCTAssertTrue(app.staticTexts.ci("Protect one thing.").waitForExistence(timeout: 5))
        let goal = app.textFields.ci("Your focus goal")
        goal.tap()
        goal.typeText("Draft the launch note")
        app.buttons.ci("Done").tap()
        app.buttons.ci("Try the park-and-return loop").tap()

        XCTAssertTrue(app.staticTexts.ci("Draft the launch note").waitForExistence(timeout: 4))
        app.buttons.ci("Something pulled me").tap()
        let thought = app.textFields.ci("What came to mind?")
        thought.tap()
        thought.typeText("Read the incoming message")
        app.buttons.ci("Done").tap()
        app.buttons.ci("Park it — return to focus").tap()

        XCTAssertTrue(app.staticTexts.ci("Thought parked.").waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts.ci("The practice interruption was discarded. Real captures appear in Analysis.").exists)
        let openFocus = app.buttons.ci("Open Today")
        XCTAssertTrue(openFocus.waitForExistence(timeout: 4))
        app.swipeUp()
        XCTAssertTrue(openFocus.isHittable)
        openFocus.tap()
        let focus = app.tabBars.buttons.ci("Today")
        XCTAssertTrue(focus.waitForExistence(timeout: 5))
        focus.tap()
        let realGoal = app.textFields.ci("Add an activity")
        if realGoal.waitForExistence(timeout: 2) {
            realGoal.tap()
            realGoal.typeText("Draft the launch note")
            let start = app.buttons.ci("Start focusing")
            XCTAssertTrue(start.isHittable)
            start.tap()
        }
        XCTAssertTrue(app.buttons.ci("Log interruption").waitForExistence(timeout: 4))
        app.buttons.ci("End session").tap()
    }

    func testDayPlanCreatesABlockAndOffersRecurringSchedule() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-plan-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        app.tabBars.buttons.ci("Schedule").tap()
        XCTAssertTrue(app.buttons.ci("Choose date").waitForExistence(timeout: 5), "The schedule must allow choosing a day.")
        app.descendants(matching: .any)["anchor.today.tools"].firstMatch.tap()
        app.buttons["anchor.today.add-scheduled"].tap()
        let title = app.textFields.ci("What will you do?")
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        title.tap()
        title.typeText("Morning walk")
        app.descendants(matching: .any).ci("Entry actions").firstMatch.tap()
        app.descendants(matching: .any).ci("More options…").firstMatch.tap()
        XCTAssertTrue(app.switches.ci("Repeat weekly").exists)
        XCTAssertEqual(app.textFields["anchor.plan.editor.title"].value as? String, "Morning walk")
        app.buttons["anchor.plan.editor.save"].tap()

        XCTAssertTrue(app.staticTexts.ci("Morning walk").waitForExistence(timeout: 4))
    }

    func testTodayCompactControlsRemainReadableAndReachableOnPhone() {
        verifyTodayCompactControls()
    }

    func testTodayCompactControlsRemainReadableAndReachableOnPhone390() {
        verifyTodayCompactControls(expectedWidth: 390)
    }

    func testTodayLongLabelsEmptyDayOnPhone390() throws {
        let app = makeTodayVariantApp()
        defer { app.terminate() }
        launchTodayVariant(app, doublesLabels: true)
        let controls = verifyTodayLongLabelControls(app, copyEnabled: false)
        try keepTodayVariantEvidence(app, controls: controls, scenario: "empty-day",
                                    testCase: "testTodayLongLabelsEmptyDayOnPhone390",
                                    copyEnabled: false)

        let addDone = app.buttons["anchor.today.add-done"]
        XCTAssertTrue(addDone.waitForExistence(timeout: 3))
        addDone.tap()
        let actions = app.descendants(matching: .any)["anchor.plan.entry-actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        let logDetails = app.descendants(matching: .any)["anchor.today.log-time"].firstMatch
        XCTAssertTrue(logDetails.waitForExistence(timeout: 3))
        logDetails.tap()
        let logTitle = app.descendants(matching: .any)["anchor.log.title"]
        XCTAssertTrue(logTitle.waitForExistence(timeout: 5),
                      "The enabled Log time control must open its real editor")
        let cancel = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Cancel")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        cancel.tap()
        XCTAssertTrue(logTitle.waitForNonExistence(timeout: 3))
        app.buttons.ci("anchor.today.tools").tap()
        XCTAssertFalse(app.buttons.ci("anchor.today.copy-day").isEnabled,
                       "Cancelling an empty log must leave Copy day disabled")
    }

    func testTodayLongLabelsEnabledDayOnPhone390() throws {
        let app = makeTodayVariantApp()
        defer { app.terminate() }
        // Seed through the existing editor, then stress the same stored entry
        // under pseudolocalization. No production fixture or UI hook is needed.
        launchTodayVariant(app, doublesLabels: false)
        app.descendants(matching: .any)["anchor.today.tools"].firstMatch.tap()
        let add = app.buttons["anchor.today.add-scheduled"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let title = app.textFields.ci("What will you do?")
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        let titleReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in title.isHittable }, object: nil
        )
        guard XCTWaiter.wait(for: [titleReady], timeout: 5) == .completed else {
            XCTFail("The synthetic entry editor must become hittable before typing")
            return
        }
        title.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("The synthetic entry title must have keyboard focus before typing")
            return
        }
        let entryTitle = "Read the next chapter"
        title.typeText(entryTitle)
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == %@", entryTitle))
            .firstMatch.waitForExistence(timeout: 3))
        app.buttons.ci("Save").tap()
        XCTAssertTrue(scheduledEntry(entryTitle, in: app).waitForExistence(timeout: 4))

        app.terminate()
        launchTodayVariant(app, doublesLabels: true)
        let controls = verifyTodayLongLabelControls(app, copyEnabled: true)
        try keepTodayVariantEvidence(app, controls: controls, scenario: "enabled-day",
                                    testCase: "testTodayLongLabelsEnabledDayOnPhone390",
                                    copyEnabled: true)
        controls[0].tap()
        let sheet = app.navigationBars.ci("Copy day Copy day")
        let copyEntries = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Copy entries")).firstMatch
        let cancel = sheet.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Cancel")).firstMatch
        let more = sheet.buttons.ci("OverflowBarButtonItem")
        func nativeOverflowIsReady() -> Bool {
            guard more.waitForExistence(timeout: 3), more.isEnabled, more.isHittable else {
                XCTFail("The native Copy day overflow must be visible and tappable")
                return false
            }
            guard more.label.lowercased() == "more more" else {
                XCTFail("The native overflow must show the actual doubled More label: \(more.label)")
                return false
            }
            return true
        }
        guard sheet.waitForExistence(timeout: 3), cancel.waitForExistence(timeout: 3),
              cancel.isEnabled, cancel.isHittable else {
            XCTFail("Copy day must open its real sheet with a reachable Cancel action")
            return
        }
        let visibleAction: XCUIElement
        if copyEntries.exists {
            guard copyEntries.isEnabled, copyEntries.isHittable else {
                XCTFail("The direct Copy entries action must be enabled and tappable")
                return
            }
            visibleAction = copyEntries
        } else {
            guard nativeOverflowIsReady() else { return }
            visibleAction = more
        }
        // Keep the actual visible toolbar before opening a menu, so cancellation
        // exercises the sheet rather than a Cancel action covered by that menu.
        try keepTodayVariantEvidence(app, controls: [cancel, visibleAction], scenario: "copy-sheet",
                                    testCase: "testTodayLongLabelsEnabledDayOnPhone390",
                                    copyEnabled: true)
        cancel.tap()
        guard sheet.waitForNonExistence(timeout: 3) else {
            XCTFail("Cancel must dismiss the Copy day sheet")
            return
        }
        XCTAssertTrue(scheduledEntry(entryTitle, in: app).exists,
                      "Cancelling Copy day must preserve the original entry")

        let reopenedControls = verifyTodayLongLabelControls(app, copyEnabled: true)
        reopenedControls[0].tap()
        guard sheet.waitForExistence(timeout: 3), cancel.waitForExistence(timeout: 3),
              cancel.isEnabled, cancel.isHittable else {
            XCTFail("Copy day must reopen its real sheet with a reachable Cancel action")
            return
        }
        if !copyEntries.exists {
            guard nativeOverflowIsReady() else { return }
            more.tap()
        }
        guard copyEntries.waitForExistence(timeout: 3),
              copyEntries.label.lowercased().components(separatedBy: "copy entries").count - 1 == 2,
              copyEntries.isEnabled, copyEntries.isHittable else {
            XCTFail("The actual doubled Copy entries action must be enabled and tappable")
            return
        }
        copyEntries.tap()
        guard sheet.waitForNonExistence(timeout: 3) else {
            XCTFail("Copy entries must complete and dismiss its sheet")
            return
        }
        XCTAssertTrue(scheduledEntry(entryTitle, in: app).waitForExistence(timeout: 4),
                      "The destination day must contain the copied entry")
        let goToToday = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Go to today")).firstMatch
        XCTAssertTrue(goToToday.waitForExistence(timeout: 3))
        goToToday.tap()
        XCTAssertTrue(scheduledEntry(entryTitle, in: app).waitForExistence(timeout: 4),
                      "Copying must also preserve the original day")
    }

    private func makeTodayVariantApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-today-variant-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        return app
    }

    private func launchTodayVariant(_ app: XCUIApplication, doublesLabels: Bool) {
        app.launchArguments = ["-NSDoubleLocalizedStrings", doublesLabels ? "YES" : "NO"]
        app.launch()
        XCTAssertEqual(app.frame.width, 390, accuracy: 0.5,
                       "Variant qualification must use an actual 390-point app")
        let schedule = app.tabBars.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Schedule")).firstMatch
        XCTAssertTrue(schedule.waitForExistence(timeout: 5))
        schedule.tap()
    }

    private func assertVisibleParkedNote(_ note: String, in app: XCUIApplication) {
        let parkedRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", note)).firstMatch
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons.ci("Open (1)").waitForExistence(timeout: 4),
                      "Analysis must report the saved open interruption.")
        for _ in 0..<6 where !parkedRow.exists || !parkedRow.isHittable { scroll.swipeUp() }
        for _ in 0..<3 where !parkedRow.exists || !parkedRow.isHittable { scroll.swipeDown() }
        XCTAssertTrue(parkedRow.waitForExistence(timeout: 4), "The captured note must appear in the interruption log.")
        XCTAssertTrue(parkedRow.isHittable)
    }

    private func openDayTools(_ app: XCUIApplication) {
        let tools = app.buttons.ci("anchor.today.tools")
        for _ in 0..<10 where !tools.isHittable { app.swipeDown() }
        tools.tap()
    }

    private func verifyTodayLongLabelControls(_ app: XCUIApplication, copyEnabled: Bool) -> [XCUIElement] {
        openDayTools(app)
        let controls = [app.buttons.ci("anchor.today.copy-day"),
                        app.buttons.ci("anchor.today.calendars"),
                        app.buttons.ci("anchor.today.customize")]
        for control in controls {
            XCTAssertTrue(control.waitForExistence(timeout: 5))
        }
        // Populated Today deliberately scrolls to the current timetable position.
        // Navigate back to its actions before qualifying their visible layout;
        // this does not assert that the default populated viewport shows them.
        for _ in 0..<8 {
            let viewport = app.frame
            let controlsAreVisible = controls.allSatisfy { control in
                control.frame.minX >= viewport.minX - 0.5 &&
                control.frame.maxX <= viewport.maxX + 0.5 &&
                control.frame.minY >= viewport.minY - 0.5 &&
                control.frame.maxY <= viewport.maxY + 0.5
            }
            let enabledControls = copyEnabled ? controls : Array(controls.dropFirst())
            if controlsAreVisible && enabledControls.allSatisfy({ $0.isHittable }) { break }
            app.swipeDown()
        }
        for (control, baseline) in zip(controls, ["Copy day…", "Calendars…", "Timetable settings…"]) {
            XCTAssertEqual(control.label.lowercased().components(separatedBy: baseline.lowercased()).count - 1, 2,
                           "Pseudolocalization must actually double \(baseline); baseline English is not variant evidence")
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertGreaterThanOrEqual(control.frame.minX, app.frame.minX - 0.5)
            XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX + 0.5)
            XCTAssertGreaterThanOrEqual(control.frame.minY, app.frame.minY - 0.5)
            XCTAssertLessThanOrEqual(control.frame.maxY, app.frame.maxY + 0.5)
        }
        XCTAssertEqual(controls[0].isEnabled, copyEnabled)
        for control in copyEnabled ? controls : Array(controls.dropFirst()) {
            XCTAssertTrue(control.isEnabled)
            XCTAssertTrue(control.isHittable)
        }
        return controls
    }

    private func keepTodayVariantEvidence(_ app: XCUIApplication, controls: [XCUIElement],
                                         scenario: String, testCase: String, copyEnabled: Bool) throws {
        let screenshot = app.screenshot()
        let name = "anchor-r3-390-\(scenario)"
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        // Keep reviewable PNGs from these exact tested states alongside the
        // XCResult attachments, without a raw xcresult export command.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anchor-r3-390-evidence", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screenshot.pngRepresentation.write(to: directory.appendingPathComponent(name + ".png"))
        let metadata: [String: Any] = [
            "testCase": testCase, "scenario": scenario, "logicalWidth": app.frame.width,
            "simulatorId": ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? "",
            "copyEnabled": copyEnabled, "imageName": name + ".png",
            "controls": controls.map { control -> [String: Any] in
                ["identifier": control.identifier, "label": control.label,
                 "isEnabled": control.isEnabled, "isHittable": control.isHittable,
                 "frame": ["x": control.frame.minX, "y": control.frame.minY,
                           "width": control.frame.width, "height": control.frame.height]]
            },
        ]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent(name + ".json"))
    }

    private func verifyTodayCompactControls(expectedWidth: CGFloat? = nil) {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-today-compact-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        if let expectedWidth {
            XCTAssertEqual(app.frame.width, expectedWidth, accuracy: 0.5,
                           "Qualification must use an actual 390-point app surface")
        }

        let scheduleTab = app.tabBars.buttons.ci("Schedule")
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 5))
        scheduleTab.tap()

        openDayTools(app)
        let controls = [
            app.buttons.ci("anchor.today.copy-day"),
            app.buttons.ci("anchor.today.calendars"),
            app.buttons.ci("anchor.today.customize"),
        ]
        let expectedLabels = ["Copy day…", "Calendars…", "Timetable settings…"]
        for (control, expectedLabel) in zip(controls, expectedLabels) {
            XCTAssertTrue(control.waitForExistence(timeout: 5), "Expected Today control \(control.identifier) to be present")
            XCTAssertEqual(control.label.lowercased(), expectedLabel.lowercased(), "The control should retain its clear accessible label")
            XCTAssertTrue(control.isHittable, "Today control \(control.identifier) must be reachable")
            XCTAssertGreaterThanOrEqual(control.frame.width + 0.001, 44, "Today control \(control.identifier) needs a 44pt hit width")
            XCTAssertGreaterThanOrEqual(control.frame.height + 0.001, 44, "Today control \(control.identifier) needs a 44pt hit height")
        }

        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = expectedWidth == nil
            ? "anchor-today-compact-phone-controls"
            : "anchor-today-compact-phone-controls-390"
        evidence.lifetime = .keepAlways
        add(evidence)

        controls[1].tap()
        let calendars = app.navigationBars.ci("Calendars")
        XCTAssertTrue(calendars.waitForExistence(timeout: 5), "Calendars must open its actual settings sheet.")
        XCTAssertTrue(app.buttons["anchor.today.show-calendar-events"].exists)
        calendars.buttons.ci("Done").tap()
        XCTAssertTrue(calendars.waitForNonExistence(timeout: 5))

        openDayTools(app)
        controls[2].tap()
        let startHour = app.descendants(matching: .any)["anchor.timetable.start-hour"].firstMatch
        XCTAssertTrue(startHour.waitForExistence(timeout: 5), "Timetable settings must open its actual editor.")
        app.buttons["anchor.timetable.options-done"].tap()
        XCTAssertTrue(startHour.waitForNonExistence(timeout: 5))
    }

    func testBehaviorProfileSavesImmediatelyAndPersists() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-profile-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        func openPatterns() {
            app.buttons.ci("anchor.toolbar.settings").tap()
            let editor = app.buttons.ci("anchor.settings.patterns")
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            for _ in 0..<5 where !editor.isHittable { app.swipeUp() }
            editor.tap()
        }
        openPatterns()
        let shortVideos = app.buttons.ci("Short videos")
        XCTAssertTrue(shortVideos.waitForExistence(timeout: 4))
        shortVideos.tap()
        XCTAssertTrue(app.staticTexts.ci("anchor.profile.saved").waitForExistence(timeout: 3))

        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "anchor-ios-patterns-saved"
        evidence.lifetime = .keepAlways
        add(evidence)

        app.terminate()
        app.launch()
        openPatterns()
        XCTAssertTrue(shortVideos.waitForExistence(timeout: 4))
        XCTAssertEqual(shortVideos.value as? String, "Selected")
    }

    @MainActor
    func testChecklistSavesCheckmarksAcrossRelaunch() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-checklist-\(UUID().uuidString).store"
        app.launch()

        let checklist = app.buttons["anchor.day-brief.open-checklist"]
        XCTAssertTrue(checklist.waitForExistence(timeout: 4))
        if !checklist.isHittable { app.swipeUp() }
        checklist.tap()
        let field = app.textFields.ci("New checklist item")
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        field.typeText("Review the plan")
        app.buttons.ci("Add").tap()

        let item = app.buttons.ci("Review the plan")
        XCTAssertTrue(item.waitForExistence(timeout: 4))
        XCTAssertEqual(item.value as? String, "Unchecked. No days checked this week")
        let checkedValue = "Checked. Checked this week on \(Date().formatted(.dateTime.weekday(.wide)))"
        item.tap()
        XCTAssertEqual(item.value as? String, checkedValue)

        app.terminate()
        app.launch()
        if !checklist.isHittable { app.swipeUp() }
        checklist.tap()
        XCTAssertTrue(item.waitForExistence(timeout: 4))
        XCTAssertEqual(item.value as? String, checkedValue)
    }

    @MainActor
    func testEmptyAnalysisOmitsRecurringActivities() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-observed-\(UUID().uuidString).store"
        app.launch()
        XCTAssertFalse(app.tabBars.buttons.ci("Habits").exists)
        app.tabBars.buttons.ci("Analysis").tap()
        XCTAssertTrue(app.staticTexts.ci("Where did my time go?").waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts.ci("Recurring activities").exists)
    }

    @MainActor
    func testProjectsAndTagsCanBeManaged() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-metadata-library-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        app.buttons.ci("anchor.toolbar.settings").tap()
        let manage = app.buttons.ci("anchor.settings.manage-metadata")
        for _ in 0..<8 {
            if manage.exists && manage.isHittable { break }
            app.swipeUp()
        }
        guard manage.exists && manage.isHittable else {
            XCTFail("Manage projects and tags must be visible and tappable")
            return
        }
        manage.tap()

        let project = app.textFields.ci("anchor.metadata.new-project")
        guard project.waitForExistence(timeout: 5) else {
            XCTFail("Manage projects and tags did not open its editor")
            return
        }
        let projectReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in project.isHittable }, object: nil
        )
        guard XCTWaiter.wait(for: [projectReady], timeout: 5) == .completed else {
            XCTFail("The new project field must become hittable before typing")
            return
        }
        project.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("The new project field must have keyboard focus before typing")
            return
        }
        project.typeText("Launch\n")
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == %@", "Launch")).firstMatch.waitForExistence(timeout: 3))
        let tag = app.textFields.ci("anchor.metadata.new-tag")
        guard tag.waitForExistence(timeout: 5) else {
            XCTFail("The new tag field must exist before typing")
            return
        }
        let tagReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in tag.isHittable }, object: nil
        )
        guard XCTWaiter.wait(for: [tagReady], timeout: 5) == .completed else {
            XCTFail("The new tag field must become hittable before typing")
            return
        }
        tag.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("The new tag field must have keyboard focus before typing")
            return
        }
        tag.typeText("Deep work\n")

        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == %@", "Launch")).firstMatch.exists)
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == %@", "Deep work")).firstMatch.waitForExistence(timeout: 3))

        keepScreenshot(app, named: "anchor-build19-ios-projects-tags")
    }

    func testSettingsKeepsMacOnlyDiagnosticsOffIPhone() {
        let app = XCUIApplication()
        app.launchEnvironment["ANCHOR_STORE_PATH"] = "/tmp/anchor-settings-ui-\(UUID().uuidString).store"
        app.launchEnvironment["ANCHOR_ONBOARDING_SKIP"] = "1"
        app.launch()

        // iPad can put tab navigation in the title bar instead of a tab bar.
        if app.tabBars.buttons.ci("Today").exists {
            for tab in ["Today", "Analysis"] {
                app.tabBars.buttons.ci(tab).tap()
                let toolbarButton = app.buttons.ci("anchor.toolbar.settings")
                XCTAssertTrue(toolbarButton.waitForExistence(timeout: 3), "Settings toolbar action is missing on \(tab)")
                XCTAssertTrue(toolbarButton.isHittable, "Settings toolbar action is not reachable on \(tab)")
            }
        }

        let settingsButton = app.buttons.ci("anchor.toolbar.settings")
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 4))
        XCTAssertTrue(settingsButton.isHittable)
        settingsButton.tap()

        let appearance = app.segmentedControls["anchor.settings.appearance"]
        XCTAssertTrue(appearance.exists)
        appearance.buttons.ci("Dark").tap()
        XCTAssertTrue(app.staticTexts.ci("iCloud sync").waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts.ci("Sync is off. Changes are saved on this device.").exists)
        keepScreenshot(app, named: "anchor-settings-icloud-status")
        let privacy = app.buttons["anchor.settings.diagnostics"]
        if !privacy.isHittable { app.swipeUp() }
        privacy.tap()
        XCTAssertTrue(app.staticTexts.ci("On-device intelligence").waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts.ci("Significant Hobbies Hub").exists)
        XCTAssertFalse(app.staticTexts.ci("Talk to your data").exists)
        XCTAssertFalse(app.staticTexts.ci("Database").exists)
    }

    @MainActor
    private func keepScreenshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
