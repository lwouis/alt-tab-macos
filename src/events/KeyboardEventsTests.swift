import ShortcutRecorder
import XCTest

final class KeyboardEventsUtilsTests: XCTestCase {
    func testEscapeTapKeepsBothEdgesOfARapidKeyPressOnTheSamePath() {
        let mask = KeyboardEventsTestable.escapeTapMask
        let routed = [CGEventType.keyDown, .keyUp, .flagsChanged, .mouseMoved].filter { mask & (1 << $0.rawValue) != 0 }
        XCTAssertEqual(routed, [.keyDown, .keyUp])
    }

    // alt-down > tab-down > tab-up > alt-up
    func testMostCommonSequence() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    // alt-down > tab-down > alt-up > tab-up
    func testSecondMostCommonSequence() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    // alt-down > tab-down > alt-up > tab-up
    func testSecondMostCommonSequenceVariation() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    // alt-down > alt-up > nextWindowShortcut-down
    // under heavy stress, macOS may miss sending us events
    // we poll NSEvent.modifierFlags to try to see if modifiers are up
    func testSequenceWithMissingEventAndWeCanSaveTheDay() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    // alt-down > alt-up > nextWindowShortcut-down
    // under heavy stress, macOS may miss sending us events
    // we poll NSEvent.modifierFlags to try to see if modifiers are up
    func testSequenceWithMissingEventAndWeCanNotSaveTheDay() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
    }

    // alt-down > alt-up > nextWindowShortcut-down > nextWindowShortcut-up
    func testOutOfOrderEvents() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        ModifierFlags.current = [.option]
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    // alt-down > tab-down > tab-up > (alt-up never lands) > tab-down
    // The first pair's release is lost, so its session is still open when the second pair's tab-down
    // arrives. That release must be honoured on the tile the user was looking at, BEFORE the tab-down
    // cycles: honoured after, the focus commits one tile too far, and the alt-tabs after it ping-pong
    // against a window that was never picked, seen live.
    func testLostHoldReleaseIsSettledBeforeTheNextSummonCycles() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered,
                       ["nextWindowShortcut", "holdShortcut", "nextWindowShortcut", "holdShortcut"])
    }

    func testReleaseBeforeReopeningCannotCommitTheNewSelection() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        let oldRelease = ModifierReleaseLog.record([], timestamp: 100)
        let newHold = ModifierReleaseLog.record(.option, timestamp: 200)
        let tab = KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"]
        handleKeyboardEvent(tab, .down, nil, nil, false, nil, .init(pressedAt: .init(uptimeNanoseconds: 300), holdReleased: false))
        handleKeyboardEvent(tab, .up, nil, nil, false)
        handleModifierChange([], oldRelease)
        handleModifierChange(.option, newHold)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        XCTAssertTrue(SwitcherSession.isActive)
        handleModifierChange([], ModifierReleaseLog.record([], timestamp: 400))
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
        XCTAssertFalse(SwitcherSession.isActive)
    }

    func testRecordedReleaseSettlesTheSessionOpenedByItsDelayedHotkey() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down,
                            nil, nil, false, nil, .init(pressedAt: .now(), holdReleased: true))
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "holdShortcut"])
    }

    func testInputLogSeparatesTwoPairsButKeepsTwoTabsUnderOneHoldTogether() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
        XCTAssertTrue(claimReleasedPress(tab, option))

        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertFalse(claimReleasedPress(tab, option))
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testInputLogDoesNotClaimAKeyDownFromBeforeRegistrationChanged() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
    }

    func testInputLogDoesNotLetALateKeyDownPoisonTheNextGesture() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testInputLogIgnoresAutoRepeatsSoAHeldTabDoesNotShiftLaterPairs() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        // a held ⌥⇥: one press, then the OS's repeats, then the release. Carbon fires once and claims once
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        for _ in 0..<5 { ModifierReleaseLog.recordKeyDown(48, [.option], isARepeat: true) }
        XCTAssertFalse(claimReleasedPress(tab, option))
        ModifierReleaseLog.record([])
        // two complete pairs delayed behind a stall must each pair with their own release
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testInputLogForgetsAKeyDownCarbonNeverReportedSoLaterPairsStayAligned() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        // another app swallowed this ⌥⇥ after our tap saw it: Carbon never reports it
        ModifierReleaseLog.record([.option])
        let dead = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, [.option]))
        ModifierReleaseLog.record([])
        ModifierReleaseLog.forgetUnreported(dead)
        // the next ⌥⇥ is still held: its claim must not find the dead press's release
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        let claimed = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, [.option]))
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
        // forgetting a key-down Carbon did claim changes nothing
        ModifierReleaseLog.forgetUnreported(claimed)
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
    }

    func testInputLogOldExpiryCannotForgetAPressAfterRegistrationChanged() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        let old = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, [.option]))
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.forgetUnreported(old)
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    private func claimReleasedPress(_ chord: ModifierReleaseLog.Chord, _ hold: CarbonModifierFlags) -> Bool {
        ModifierReleaseLog.claimPress(chord, holdModifiers: hold)?.holdReleased ?? false
    }

    func testDisplayDelayUsesTheTimestampOfThePressCarbonClaimed() {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.recordKeyDown(48, [.option], timestamp: 1_000_000)
        ModifierReleaseLog.recordKeyDown(48, [.option], timestamp: 2_000_000)
        XCTAssertEqual(ModifierReleaseLog.claimPress(tab, holdModifiers: option)?.pressedAt, DispatchTime(uptimeNanoseconds: 1_000_000))
        XCTAssertEqual(ModifierReleaseLog.claimPress(tab, holdModifiers: option)?.pressedAt, DispatchTime(uptimeNanoseconds: 2_000_000))
        XCTAssertNil(ModifierReleaseLog.claimPress(tab, holdModifiers: option))
    }

    func testInputLogDropsAnUnmatchedClaimAtTheGestureRelease() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testInputLogRecordsOnlySwitchingChordsSoTypingCannotEvictADelayedHotkey() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        // a sentence of capitals while main is stalled: well past the log's capacity if it were recorded
        for _ in 0..<40 {
            ModifierReleaseLog.record([.shift])
            ModifierReleaseLog.recordKeyDown(0, [.shift])
            ModifierReleaseLog.record([])
        }
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testInputLogMatchesTheChordWithCapsLockLit() throws {
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option, .capsLock])
        ModifierReleaseLog.recordKeyDown(48, [.option, .capsLock])
        ModifierReleaseLog.record([.capsLock])
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    // alt-down > tab-down > tab-up > w-down > w-up > alt-up
    func testCloseWindowShortcut() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(nil, nil, keycodeMap["w"], [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "closeWindowShortcut"])
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "closeWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "closeWindowShortcut", "holdShortcut"])
    }

    func testOnReleaseDoNothing() throws {
        resetState()
        Preferences.shortcutStyle = .doNothingOnRelease
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
    }

    func testOnReleaseToggleSearchModeDoesNotFocus() throws {
        resetState()
        Preferences.shortcutStyle = .searchOnRelease
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
    }

    // alt-down > tab-down > tab-up > `-down > `-up
    func testTransitionFromOneShortcutToAnother() throws {
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .down, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"], .up, nil, nil, false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut"])
        handleKeyboardEvent(nil, nil, keycodeMap["`"], [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "nextWindowShortcut2"])
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "nextWindowShortcut2"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "nextWindowShortcut2", "holdShortcut2"])
    }

    func testConfiguredIndexedShortcutChangesScopeWithoutReleasingOption() throws {
        let saved = ControlsTab.shortcuts
        defer { ControlsTab.shortcuts = saved; resetState() }
        ControlsTab.shortcuts["nextWindowShortcut"] = try ATShortcut(
            XCTUnwrap(Shortcut(keyEquivalent: "⌥⇥")),
            "nextWindowShortcut",
            .global,
            .down,
            0
        )
        ControlsTab.shortcuts["nextWindowShortcut2"] = try ATShortcut(
            XCTUnwrap(Shortcut(keyEquivalent: "⌥`")),
            "nextWindowShortcut2",
            .global,
            .down,
            1
        )
        resetState()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(
            KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"],
            .down,
            nil,
            nil,
            false
        )
        let session = SwitcherSession.current
        XCTAssertEqual(session?.shortcutIndex, 0)
        handleKeyboardEvent(nil, nil, keycodeMap["`"], [.option], false)
        XCTAssertTrue(SwitcherSession.current === session)
        XCTAssertEqual(session?.shortcutIndex, 1)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "nextWindowShortcut2"])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertNil(SwitcherSession.current)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered.last, "holdShortcut2")
    }

    func testThreeQueuedTabsUnderOneReleasedOptionCommitOnce() {
        resetState()
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        let id = KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"]
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierFlags.current = [.option]
        ModifierReleaseLog.record([.option])
        handleKeyboardEvent(nil, nil, nil, [.option], false)
        ModifierReleaseLog.recordKeyDown(48, [.option])
        handleKeyboardEvent(id, .down, nil, nil, false, nil, ModifierReleaseLog.claimPress(tab, holdModifiers: option))
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, nil, [], false)
        handleKeyboardEvent(id, .up, nil, nil, false)
        for _ in 0..<2 {
            handleKeyboardEvent(id, .down, nil, nil, false, nil, ModifierReleaseLog.claimPress(tab, holdModifiers: option))
            handleKeyboardEvent(id, .up, nil, nil, false)
        }
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "nextWindowShortcut", "nextWindowShortcut", "holdShortcut"])
    }

    func testLiveOptionReadCannotOvertakeTheNextPhysicalTab() throws {
        resetState()
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        let id = KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"]
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierFlags.current = []
        for _ in 0..<3 {
            ModifierReleaseLog.recordKeyDown(48, [.option])
            handleKeyboardEvent(id, .down, nil, nil, false, nil, ModifierReleaseLog.claimPress(tab, holdModifiers: option))
            handleKeyboardEvent(id, .up, nil, nil, false)
        }
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, Array(repeating: "nextWindowShortcut", count: 3))
        let lastPress = try XCTUnwrap(SwitcherSession.current?.pendingReleaseKeyDown)
        expireSwitchPress(lastPress)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered.last, "holdShortcut")
        XCTAssertNil(SwitcherSession.current)
    }

    func testNewOptionHoldDoesNotDelayThePreviousRelease() {
        resetState()
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
        XCTAssertNil(ModifierReleaseLog.pressAwaitedByRelease(option, confirmed: true))
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    func testSwallowedContinuationExpiresWithoutClaimingTheNextPress() throws {
        resetState()
        let option = CarbonModifierFlags(1 << 11)
        let tab = ModifierReleaseLog.Chord(keyCode: 48, modifiers: option)
        ModifierReleaseLog.setSwitchingChords([tab])
        ModifierReleaseLog.record([.option])
        XCTAssertFalse(claimReleasedPress(tab, option))
        XCTAssertNotNil(ModifierReleaseLog.recordKeyDown(48, [.option]))
        let pending = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, [.option]))
        ModifierReleaseLog.record([])
        XCTAssertEqual(ModifierReleaseLog.pressAwaitedByRelease(option, confirmed: true), pending)
        XCTAssertTrue(ModifierReleaseLog.forgetUnreported(pending))
        XCTAssertNil(ModifierReleaseLog.pressAwaitedByRelease(option, confirmed: true))
        XCTAssertFalse(ModifierReleaseLog.forgetUnreported(pending))
        ModifierReleaseLog.record([.option])
        ModifierReleaseLog.recordKeyDown(48, [.option])
        ModifierReleaseLog.record([])
        XCTAssertTrue(claimReleasedPress(tab, option))
    }

    private let held = NSEvent.ModifierFlags.option
    private let tabChord = ModifierReleaseLog.Chord(keyCode: 48, modifiers: UInt32(optionKey))
    private let w: UInt32 = 13
    private let q: UInt32 = 12

    private var originalSwitch: ATShortcut?

    override func tearDown() {
        if let originalSwitch {
            SwitcherSession.current = nil
            KeyboardEventsTestable.drainHotkeys()
            ControlsTab.shortcuts["nextWindowShortcut"] = originalSwitch
            resetState()
        }
        super.tearDown()
    }

    @discardableResult
    private func openForWindowCommands(since: UInt64 = 100) -> SwitcherSession {
        resetState()
        if originalSwitch == nil { originalSwitch = ControlsTab.shortcuts["nextWindowShortcut"] }
        ControlsTab.shortcuts["nextWindowShortcut"] = ATShortcut(Shortcut(keyEquivalent: "⌥⇥")!, "nextWindowShortcut", .global, .down, 0)
        ModifierReleaseLog.setSwitchingChords([tabChord])
        ModifierFlags.current = held
        ModifierReleaseLog.record(held, timestamp: since)
        ModifierReleaseLog.recordKeyDown(48, held, timestamp: since)
        _ = ModifierReleaseLog.claimPress(tabChord, holdModifiers: UInt32(optionKey))
        let session = SwitcherSession()
        session.selectedTarget = "original"
        SwitcherSession.current = session
        ModifierReleaseLog.trackWindowCommands(in: session, since: since)
        handleKeyboardEvent(nil, nil, nil, held, false)
        return session
    }

    private func postKey(_ code: UInt32, flags: NSEvent.ModifierFlags = .option, at timestamp: UInt64) throws {
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true))
        cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        cg.timestamp = timestamp
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        handleKeyboardEvent(nil, nil, code, flags, false, event)
    }

    private func changeModifiers(_ flags: NSEvent.ModifierFlags, at timestamp: UInt64) {
        ModifierFlags.current = flags
        handleModifierChange(flags, ModifierReleaseLog.record(flags, timestamp: timestamp))
    }

    func testHoldingShiftDoesNotNavigateOnMinimizePressOrRelease() throws {
        try checkMinimizeWhileHoldingShift("m", extra: [])
    }

    func testHoldingShiftDoesNotNavigateOnCommandReleaseAfterMinimize() throws {
        for releaseCommandFirst in [false, true] {
            try checkMinimizeWhileHoldingShift("⌘m", extra: .command, releaseModifierFirst: releaseCommandFirst)
        }
    }

    private func checkMinimizeWhileHoldingShift(_ key: String, extra: NSEvent.ModifierFlags, releaseModifierFirst: Bool = false) throws {
        let saved = ControlsTab.shortcuts
        let flags = ModifierFlags.current
        defer {
            resetState()
            ControlsTab.shortcuts = saved
            ModifierFlags.current = flags
        }
        ControlsTab.shortcuts = ControlsTab.defaultShortcuts
        ControlsTab.shortcuts["holdShortcut"] = ATShortcut(Shortcut(keyEquivalent: "⌃⇧")!, "holdShortcut", .global, .up, 0)
        ControlsTab.shortcuts["nextWindowShortcut"] = ATShortcut(Shortcut(keyEquivalent: "⌃⇧⇥")!, "nextWindowShortcut", .global, .down, 0)
        let minimize = Shortcut(keyEquivalent: key)!
        ControlsTab.shortcuts["minDeminWindowShortcut"] = ATShortcut(minimize, "minDeminWindowShortcut", .local, .down)
        resetState()
        let hold: NSEvent.ModifierFlags = [.control, .shift]
        changeModifiers(hold, at: 100)
        let tab = KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"]
        handleKeyboardEvent(tab, .down, nil, nil, false)
        handleKeyboardEvent(tab, .up, nil, nil, false)
        XCTAssertTrue(SwitcherSession.isActive)
        ControlsTab.shortcutsActionsTriggered = []
        let combined = hold.union(extra)
        if !extra.isEmpty { changeModifiers(combined, at: 400) }
        let m = minimize.carbonKeyCode
        try postKey(m, flags: combined, at: 500)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["minDeminWindowShortcut"])
        if releaseModifierFirst { changeModifiers(hold, at: 550) }
        let remaining = releaseModifierFirst ? hold : combined
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(m), keyDown: false))
        cg.flags = CGEventFlags(rawValue: UInt64(remaining.rawValue))
        cg.timestamp = 600
        let release = try XCTUnwrap(NSEvent(cgEvent: cg))
        handleKeyboardEvent(nil, nil, nil, remaining, false, release)
        if remaining != hold { changeModifiers(hold, at: 700) }
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["minDeminWindowShortcut"])
    }

    func testEveryModifierTransitionWhileChoosingAWindow() {
        let saved = ControlsTab.shortcuts
        let flags = ModifierFlags.current
        defer {
            ControlsTab.shortcuts = saved
            ModifierFlags.current = flags
            resetState()
        }
        let id = "previousWindowShortcut"
        let bits: [NSEvent.ModifierFlags] = [.control, .shift, .command, .option]
        let states = bits.reduce([NSEvent.ModifierFlags()]) { sets, flag in sets + sets.map { $0.union(flag) } }
        let hold = ATShortcut(Shortcut(keyEquivalent: "⌥")!, "holdShortcut", .global, .up, 0)
        var transitions = 0
        for binding in states where !binding.isEmpty {
            let key = Shortcut(code: .none, modifierFlags: binding, characters: nil, charactersIgnoringModifiers: nil)
            ControlsTab.shortcuts = [hold.id: hold, id: ATShortcut(key, id, .local, .down)]
            for before in states {
                for bit in bits {
                    resetState()
                    Preferences.shortcutStyle = .doNothingOnRelease
                    SwitcherSession.current = SwitcherSession()
                    changeModifiers(before, at: 100)
                    ControlsTab.shortcutsActionsTriggered = []
                    let after = before.symmetricDifference(bit)
                    let pressed = !before.contains(bit) && binding.contains(bit)
                    let complete = after == binding || after == binding.union(held)
                    changeModifiers(after, at: 200)
                    let expected = pressed && complete ? [id] : []
                    XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, expected, "\(binding): \(before) → \(after)")
                    changeModifiers(after, at: 300)
                    handleKeyboardEvent(nil, nil, 46, after, false)
                    handleKeyboardEvent(nil, nil, 46, after, true)
                    handleKeyboardEvent(nil, nil, nil, after, false)
                    XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, expected, "repeated state \(after), binding \(binding)")
                    transitions += 1
                }
            }
        }
        XCTAssertEqual(transitions, 15 * 64)
    }

    func testPreviousWindowRequiresAFreshModifierPress() {
        let flags = ModifierFlags.current
        defer { ModifierFlags.current = flags }
        openForWindowCommands()
        ControlsTab.shortcutsActionsTriggered = []
        changeModifiers([held, .shift], at: 200)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["previousWindowShortcut"])
        changeModifiers([held, .shift, .command], at: 300)
        changeModifiers([held, .shift], at: 400)
        changeModifiers([held, .shift], at: 500)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["previousWindowShortcut"])
        changeModifiers(held, at: 600)
        XCTAssertEqual(ControlsTab.shortcuts["previousWindowShortcut"]?.state, .up)
        changeModifiers([held, .shift], at: 700)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["previousWindowShortcut", "previousWindowShortcut"])
    }

    func testCustomPreviousWindowOnlyMovesWhenCompletingItsModifiers() {
        let id = "previousWindowShortcut"
        let original = ControlsTab.shortcuts[id]
        let flags = ModifierFlags.current
        defer { ControlsTab.shortcuts[id] = original; ModifierFlags.current = flags }
        ControlsTab.shortcuts[id] = ATShortcut(Shortcut(keyEquivalent: "⌃⇧")!, id, .local, .down)
        openForWindowCommands()
        ControlsTab.shortcutsActionsTriggered = []
        changeModifiers([held, .control], at: 200)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        changeModifiers([held, .control, .shift], at: 300)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [id])
        changeModifiers([held, .control, .shift, .command], at: 400)
        changeModifiers([held, .control, .shift], at: 500)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [id])
        changeModifiers([held, .shift], at: 600)
        changeModifiers([held, .shift, .control], at: 700)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [id, id])
    }

    private func release(at timestamp: UInt64, deliver: Bool = true) {
        ModifierReleaseLog.record([], timestamp: timestamp)
        ModifierFlags.current = []
        if deliver { handleKeyboardEvent(nil, nil, nil, [], false) }
    }

    func testDeliveredCloseSurvivesEarlierInterceptedTab() throws {
        let session = openForWindowCommands()
        let tab = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, held, timestamp: 105))
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        try postKey(w, at: 110)
        release(at: 120)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        let grace = try XCTUnwrap(session.expiringWindowCommand)
        KeyboardEventsTestable.expireWindowCommand(grace, session)
        expireSwitchPress(tab)
        XCTAssertEqual(ShortcutActions.windowCommandTargets, ["original"])
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut"])
    }

    func testWindowCommandsPrecedeReleaseInBothMainLoopDrainOrders() throws {
        for (code, action) in [(w, "closeWindowShortcut"), (q, "quitAppShortcut")] {
            for releaseDelivered in [true, false] {
                openForWindowCommands()
                ModifierReleaseLog.recordKeyDown(code, held, timestamp: 110)
                release(at: 120, deliver: releaseDelivered)
                XCTAssertNotNil(SwitcherSession.current)
                try postKey(code, at: 110)
                handleKeyboardEvent(nil, nil, nil, [], false)
                XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [action, "holdShortcut"])
                XCTAssertEqual(ShortcutActions.windowCommandTargets, ["original"])
            }
        }
    }

    func testTypingAfterReleaseCannotActWhileTheSwitcherAwaitsAnInterceptedCommand() throws {
        for key in [w, q, UInt32(4)] {
            for deliverRelease in [false, true] {
                let session = openForWindowCommands()
                ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
                release(at: 120, deliver: deliverRelease)
                for isARepeat in [false, true] {
                    XCTAssertTrue(handleKeyboardEvent(nil, nil, key, [], isARepeat, timestamp: 130))
                    XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
                }
                handleKeyboardEvent(nil, nil, nil, [], false)
                let pending = try XCTUnwrap(session.expiringWindowCommand)
                KeyboardEventsTestable.expireWindowCommand(pending, session)
                XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["holdShortcut"])
                XCTAssertNil(SwitcherSession.current)
            }
        }
    }

    func testBareTypingCannotStandInForAHeldCommandBeforeTheReleaseTapCatchesUp() throws {
        openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        try postKey(q, flags: [], at: 130)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        release(at: 120)
        try postKey(w, at: 110)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut"])
        XCTAssertEqual(ShortcutActions.windowCommandTargets, ["original"])
    }

    func testTwoPhysicalCommandsRetainTheirOwnTargetsAcrossCatalogueChanges() throws {
        let session = openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        session.selectedTarget = "second"
        ModifierReleaseLog.recordKeyDown(q, held, timestamp: 120)
        session.selectedTarget = "new neighbour"
        release(at: 130)
        try postKey(w, at: 110)
        XCTAssertNotNil(SwitcherSession.current)
        try postKey(q, at: 120)
        XCTAssertEqual(ShortcutActions.windowCommandTargets, ["original", "second"])
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "quitAppShortcut", "holdShortcut"])
    }

    func testUnclaimedCommandExpiresWithoutActingAndLateDeliveryCannotAffectReopenedSession() throws {
        let session = openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(q, held, timestamp: 110)
        release(at: 120)
        let sequence = try XCTUnwrap(session.expiringWindowCommand)
        KeyboardEventsTestable.expireWindowCommand(sequence, session)
        XCTAssertNil(SwitcherSession.current)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["holdShortcut"])
        openForWindowCommands(since: 200)
        try postKey(q, at: 110)
        KeyboardEventsTestable.expireWindowCommand(sequence, session)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        XCTAssertNotNil(SwitcherSession.current)
    }

    func testUnreportedAppKitEventAndLateTapAreConsumedOnlyOnce() throws {
        openForWindowCommands()
        try postKey(w, at: 110)
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        try postKey(w, at: 110)
        XCTAssertNil(ModifierReleaseLog.windowCommandAwaited())
        release(at: 120)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut"])
    }

    func testUnobservedCommandCannotUseASelectionWithUnsettledOrLaterNavigation() throws {
        for key in [w, q] {
            for handled in [false, true] {
                openForWindowCommands()
                let shift: NSEvent.ModifierFlags = [.option, .shift]
                let change = ModifierReleaseLog.record(shift, timestamp: 120)
                if handled { handleModifierChange(shift, change) }
                try postKey(key, at: handled ? 110 : 130)
                XCTAssertTrue(ShortcutActions.windowCommandTargets.isEmpty)
            }
        }
    }

    func testLaterHoldTypingAndAutorepeatCannotPostponeARelease() throws {
        openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(w, [], timestamp: 110)
        ModifierReleaseLog.recordKeyDown(q, [.option, .shift], timestamp: 111)
        ModifierReleaseLog.recordKeyDown(w, held, isARepeat: true, timestamp: 112)
        ModifierReleaseLog.recordKeyDown(0, held, timestamp: 113)
        release(at: 120, deliver: false)
        ModifierReleaseLog.record(held, timestamp: 130)
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 140)
        XCTAssertNil(ModifierReleaseLog.windowCommandAwaited())
        try postKey(w, at: 140)
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["holdShortcut"])
    }

    func testCustomBindingsRespectTheCurrentHoldAndDoNothingOrSearchHasNoPendingCommands() throws {
        let original = ControlsTab.shortcuts
        defer { ControlsTab.shortcuts = original; resetState() }
        ControlsTab.shortcuts["closeWindowShortcut"] = try ATShortcut(XCTUnwrap(Shortcut(keyEquivalent: "⌃a")), "closeWindowShortcut", .local, .down)
        let session = openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        ModifierReleaseLog.recordKeyDown(0, held, timestamp: 111)
        XCTAssertNil(ModifierReleaseLog.windowCommandAwaited())
        ModifierReleaseLog.recordKeyDown(0, [.option, .control], timestamp: 112)
        release(at: 120)
        try postKey(0, flags: [.option, .control], at: 112)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut"])
        for style: ShortcutStylePreference in [.doNothingOnRelease, .searchOnRelease] {
            Preferences.shortcutStyle = style
            SwitcherSession.current = session
            ModifierReleaseLog.trackWindowCommands(in: session, since: 200)
            ModifierReleaseLog.recordKeyDown(q, held, timestamp: 210)
            XCTAssertNil(ModifierReleaseLog.windowCommandAwaited())
        }
    }

    func testALaterCarbonGestureWaitsForThePreviousCommandAndItsOwnRelease() throws {
        let session = openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        release(at: 120, deliver: false)
        ModifierReleaseLog.record(held, timestamp: 130)
        ModifierReleaseLog.recordKeyDown(48, held, timestamp: 140)
        release(at: 150, deliver: false)
        let id = try XCTUnwrap(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"])
        KeyboardEventsTestable.receiveHotkey(id, .down) { ModifierReleaseLog.claimPress(self.tabChord, holdModifiers: UInt32(optionKey)) }
        KeyboardEventsTestable.receiveHotkey(id, .up)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        XCTAssertTrue(SwitcherSession.current === session)
        try postKey(w, at: 110)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut", "nextWindowShortcut", "holdShortcut"])
        XCTAssertEqual(ShortcutActions.windowCommandTargets, ["original"])
    }

    func testNavigationWhichPhysicallyPrecededWCorrectsOnlyItsLaterDestination() throws {
        let session = openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(48, held, timestamp: 105)
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        XCTAssertNil(ModifierReleaseLog.windowCommandAwaited(before: tabChord))
        _ = ModifierReleaseLog.claimPress(tabChord, holdModifiers: UInt32(optionKey))
        session.selectedTarget = "next"
        ModifierReleaseLog.didNavigate(to: "next", at: nil)
        ModifierReleaseLog.recordKeyDown(q, held, timestamp: 130)
        ModifierReleaseLog.didNavigate(to: "arrow pick", at: 120)
        release(at: 140)
        try postKey(w, at: 110)
        try postKey(q, at: 130)
        XCTAssertEqual(ShortcutActions.windowCommandTargets, ["next", "arrow pick"])
    }

    func testCustomCloseAndQuitWaitForEarlierTabAcrossModifierChanges() throws {
        let original = ControlsTab.shortcuts
        defer { ControlsTab.shortcuts = original }
        let flags: NSEvent.ModifierFlags = [.option, .control]
        for (key, action, binding) in [(w, "closeWindowShortcut", "⌃w"), (q, "quitAppShortcut", "⌃q")] {
            ControlsTab.shortcuts[action] = try ATShortcut(XCTUnwrap(Shortcut(keyEquivalent: binding)), action, .local, .down)
            let session = openForWindowCommands()
            ModifierReleaseLog.recordKeyDown(48, held, timestamp: 105)
            handleModifierChange(flags, ModifierReleaseLog.record(flags, timestamp: 108))
            ModifierReleaseLog.recordKeyDown(key, flags, timestamp: 110)
            release(at: 120, deliver: false)
            try postKey(key, flags: flags, at: 110)
            XCTAssertTrue(ShortcutActions.windowCommandTargets.isEmpty, action)
            _ = ModifierReleaseLog.claimPress(tabChord, holdModifiers: UInt32(optionKey))
            session.selectedTarget = "after Tab"
            ModifierReleaseLog.didNavigate(to: session.selectedTarget, at: nil)
            KeyboardEventsTestable.drainHotkeys()
            XCTAssertEqual(ShortcutActions.windowCommandTargets, ["after Tab"], action)
        }
    }

    func testCloseAndQuitRespectModifierNavigationInEitherDeliveryOrder() throws {
        for key in [w, q] {
            for modifierFirst in [false, true] {
                for localDeliveredFirst in [false, true] {
                    let session = openForWindowCommands()
                    let at: UInt64 = modifierFirst ? 110 : 140
                    let shift: NSEvent.ModifierFlags = [.option, .shift]
                    if !modifierFirst { ModifierReleaseLog.recordKeyDown(key, held, timestamp: at) }
                    let down = ModifierReleaseLog.record(shift, timestamp: 120)
                    let up = ModifierReleaseLog.record(held, timestamp: 130)
                    if modifierFirst { ModifierReleaseLog.recordKeyDown(key, held, timestamp: at) }
                    if localDeliveredFirst { try postKey(key, at: at) }
                    handleModifierChange(shift, down)
                    handleModifierChange(held, up)
                    XCTAssertEqual(session.selectedTarget, "previous")
                    if !localDeliveredFirst { try postKey(key, at: at) }
                    release(at: 150)
                    XCTAssertEqual(ShortcutActions.windowCommandTargets, [modifierFirst ? "previous" : "original"])
                    XCTAssertNil(SwitcherSession.current)
                }
            }
        }
    }

    func testIdenticalUnclaimedTabsStraddlingACommandLeaveBothWindowsUntouched() throws {
        for key in [w, q] {
            openForWindowCommands()
            ModifierReleaseLog.recordKeyDown(48, held, timestamp: 105)
            ModifierReleaseLog.recordKeyDown(key, held, timestamp: 110)
            let last = try XCTUnwrap(ModifierReleaseLog.recordKeyDown(48, held, timestamp: 115))
            try postKey(key, at: 110)
            let id = try XCTUnwrap(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"])
            KeyboardEventsTestable.receiveHotkey(id, .down) { ModifierReleaseLog.claimPress(self.tabChord, holdModifiers: UInt32(optionKey)) }
            release(at: 120)
            expireSwitchPress(last)
            XCTAssertTrue(ShortcutActions.windowCommandTargets.isEmpty)
            XCTAssertNil(SwitcherSession.current)
        }
    }

    func testAppKitOvertakesCarbonAndTheAlreadyDeliveredCommandRunsAfterNavigation() throws {
        openForWindowCommands()
        ModifierReleaseLog.recordKeyDown(48, held, timestamp: 105)
        ModifierReleaseLog.recordKeyDown(w, held, timestamp: 110)
        release(at: 120)
        try postKey(w, at: 110)
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        let id = try XCTUnwrap(KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"])
        KeyboardEventsTestable.receiveHotkey(id, .down) { ModifierReleaseLog.claimPress(self.tabChord, holdModifiers: UInt32(optionKey)) }
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["nextWindowShortcut", "closeWindowShortcut", "holdShortcut"])
    }

    func testAllInterceptedCommandsUnderOneReleasedHoldExpireTogether() throws {
        let session = openForWindowCommands()
        for stamp in 110..<120 { ModifierReleaseLog.recordKeyDown(w, held, timestamp: UInt64(stamp)) }
        release(at: 130)
        let first = try XCTUnwrap(session.expiringWindowCommand)
        KeyboardEventsTestable.expireWindowCommand(first, session)
        XCTAssertNil(SwitcherSession.current)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["holdShortcut"])
    }

    func testCapsLockAndAnAbsorbedRemappedEscapeUseTheSameDestinationRules() throws {
        let original = ControlsTab.shortcuts
        defer { ControlsTab.shortcuts = original; resetState() }
        ControlsTab.shortcuts.removeValue(forKey: "cancelShortcut")
        ControlsTab.shortcuts["closeWindowShortcut"] = try ATShortcut(XCTUnwrap(Shortcut(keyEquivalent: "⎋")), "closeWindowShortcut", .local, .down)
        openForWindowCommands()
        ModifierReleaseLog.recordAbsorbedCommand(escapeKeycode, [.option, .capsLock], timestamp: 110)
        release(at: 120)
        handleKeyboardEvent(nil, nil, escapeKeycode, [.option, .capsLock], false, nil, timestamp: 110)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["closeWindowShortcut", "holdShortcut"])
    }

    func testSearchReceivesBareQAndTheReleaseDoesNotCreateAWindowCommand() throws {
        let session = openForWindowCommands()
        session.forceDoNothingOnRelease = true
        let key = TilesPanel.shared.isKeyWindow
        let editing = TilesView.isSearchEditing
        defer { TilesPanel.shared.isKeyWindow = key; TilesView.isSearchEditing = editing }
        TilesPanel.shared.isKeyWindow = true
        TilesView.isSearchEditing = true
        ModifierReleaseLog.recordKeyDown(q, [], timestamp: 110)
        try postKey(q, flags: [], at: 110)
        release(at: 120)
        XCTAssertNil(ModifierReleaseLog.windowCommandAwaited())
        XCTAssertTrue(ControlsTab.shortcutsActionsTriggered.isEmpty)
        XCTAssertTrue(SwitcherSession.current === session)
    }

    func testNoObservationAfterTheHoldEndedCannotCloseAReplacement() throws {
        let session = openForWindowCommands()
        release(at: 120, deliver: false)
        session.selectedTarget = "replacement"
        try postKey(w, at: 110)
        handleKeyboardEvent(nil, nil, nil, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["holdShortcut"])
        XCTAssertTrue(ShortcutActions.windowCommandTargets.isEmpty)
    }

    private func resetState() {
        SwitcherSession.current = nil
        Preferences.shortcutStyle = .focusOnRelease
        ControlsTab.shortcuts.values.forEach { $0.state = .up }
        ControlsTab.shortcutsActionsTriggered = []
        ShortcutActions.windowCommandTargets = []
        ModifierReleaseLog.reset()
    }

    // Issue #5585: Escape (kVK_Escape = 53) reaches the matcher via the cghid event tap in
    // KeyboardEvents on the real device. These tests exercise the matcher logic that the tap
    // routes into — not the OS event delivery itself.
    func testEscapeFiresCancelShortcutWhileSwitcherActiveWithOptionHeld() throws {
        resetState()
        // Set up: switcher is open, Option still held (the original bug repro).
        SwitcherSession.current = SwitcherSession()
        ModifierFlags.current = [.option]
        handleKeyboardEvent(nil, nil, escapeKeycode, [.option], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, ["cancelShortcut"])
    }

    func testEscapeDoesNothingWhenSwitcherIsClosed() throws {
        resetState()
        SwitcherSession.current = nil
        ModifierFlags.current = []
        handleKeyboardEvent(nil, nil, escapeKeycode, [], false)
        XCTAssertEqual(ControlsTab.shortcutsActionsTriggered, [])
    }

    private let escapeKeycode: UInt32 = 53 // kVK_Escape

    private let keycodeMap: [Character: UInt32] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03,
        "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C,
        "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
        "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C,
        "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25,
        "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D,
        "m": 0x2E, ".": 0x2F, "`": 0x32, " ": 0x31
    ]
}
