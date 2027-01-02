import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Tests for the Proactive Typing AI Preferences card, status bar toggle synchronization,
/// cancel-on-disable behavior, unreadable app-list recovery, and live repetition hint gating.
@MainActor
final class ProactiveCompletionPreferencesAndMenuTests: XCTestCase {

    private let loc = LocalizationManager.shared
    private var savedDefaults: [String: Any?] = [:]

    private let trackedKeys = [
        AIPreferences.enabledKey,
        AIPreferences.proactiveCompletionEnabledKey,
        AIPreferences.proactiveCompletionDebounceMsKey,
        AIPreferences.proactiveCompletionAllowlistKey,
        AIPreferences.proactiveCompletionBlocklistKey,
        TypedRepetitionPreferences.enabledKey,
        TypedRepetitionPreferences.consentKey
    ]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        savedDefaults = [:]
        for key in trackedKeys {
            savedDefaults[key] = defaults.object(forKey: key)
            defaults.removeObject(forKey: key)
        }
        TypedRepetitionDetector.shared.forgetAll()
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for (key, value) in savedDefaults {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        TypedRepetitionDetector.shared.forgetAll()
        EventTapEngine.shared.proactiveCompletionScheduler = ProactiveCompletionScheduler()
        super.tearDown()
    }

    // MARK: - Helpers

    private func allSubviews(of view: NSView) -> [NSView] {
        var result: [NSView] = []
        for subview in view.subviews {
            result.append(subview)
            result.append(contentsOf: allSubviews(of: subview))
        }
        return result
    }

    private func trigger(_ control: NSControl) {
        guard let action = control.action else {
            XCTFail("Control \(control) has no action")
            return
        }
        NSApp.sendAction(action, to: control.target, from: control)
    }

    // MARK: - Preferences UI Binding & Persistence

    func testProactiveTypingCardDefaultsOffAndDisablesDependentControls() throws {
        AIPreferences.isEnabled = true

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .off)
        XCTAssertTrue(pane.proactiveCompletionSwitch.isEnabled)

        let debounceRow = try XCTUnwrap(pane.proactiveDebounceSliderRow)
        XCTAssertEqual(debounceRow.slider.minValue, Double(AIPreferences.proactiveCompletionDebounceMsRange.lowerBound))
        XCTAssertEqual(debounceRow.slider.maxValue, Double(AIPreferences.proactiveCompletionDebounceMsRange.upperBound))
        XCTAssertEqual(debounceRow.slider.doubleValue, Double(AIPreferences.defaultProactiveCompletionDebounceMs))
        XCTAssertFalse(debounceRow.slider.isEnabled)

        XCTAssertFalse(pane.isProactiveAllowlistExpanded)
        XCTAssertFalse(pane.isProactiveBlocklistExpanded)
        XCTAssertFalse(pane.proactiveAllowlistEditor.isEnabled)
        XCTAssertFalse(pane.proactiveBlocklistEditor.isEnabled)
        XCTAssertEqual(pane.proactiveAllowlistDisclosureButton?.isEnabled, false)
        XCTAssertEqual(pane.proactiveBlocklistDisclosureButton?.isEnabled, false)
        XCTAssertFalse(pane.isProactiveListRecoveryVisibleForTesting)

        let labelTexts = allSubviews(of: pane.view)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
            .joined(separator: "\n")
        XCTAssertTrue(labelTexts.contains("Tab"))
        XCTAssertTrue(labelTexts.contains("Option+Right"))
        XCTAssertTrue(labelTexts.contains("Escape"))

        // Turning global AI off disables the proactive opt-in switch as well.
        AIPreferences.isEnabled = false
        pane.reload()
        XCTAssertFalse(pane.proactiveCompletionSwitch.isEnabled)
        XCTAssertFalse(debounceRow.slider.isEnabled)
    }

    func testProactiveTypingControlsPersistAcrossReload() throws {
        AIPreferences.isEnabled = true

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        // Enable proactive completion via switch.
        pane.proactiveCompletionSwitch.state = .on
        trigger(pane.proactiveCompletionSwitch)
        XCTAssertTrue(AIPreferences.isProactiveCompletionEnabled)

        let debounceRow = try XCTUnwrap(pane.proactiveDebounceSliderRow)
        XCTAssertTrue(debounceRow.slider.isEnabled)
        XCTAssertTrue(pane.proactiveAllowlistEditor.isEnabled)
        XCTAssertTrue(pane.proactiveBlocklistEditor.isEnabled)

        // Update debounce delay via slider.
        debounceRow.slider.doubleValue = 850
        trigger(debounceRow.slider)
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 850)

        // Expand and mutate allowlist and blocklist via AppListEditorView.
        let allowDisclosure = try XCTUnwrap(pane.proactiveAllowlistDisclosureButton)
        trigger(allowDisclosure)
        XCTAssertTrue(pane.isProactiveAllowlistExpanded)
        pane.proactiveAllowlistEditor.addEntries(["com.apple.TextEdit"])
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, ["com.apple.TextEdit"])

        let blockDisclosure = try XCTUnwrap(pane.proactiveBlocklistDisclosureButton)
        trigger(blockDisclosure)
        XCTAssertTrue(pane.isProactiveBlocklistExpanded)
        pane.proactiveBlocklistEditor.addEntries(["com.apple.Terminal"])
        XCTAssertEqual(AIPreferences.proactiveCompletionBlocklist, ["com.apple.Terminal"])

        // Reload and verify values persist.
        pane.reload()
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .on)
        XCTAssertEqual(debounceRow.slider.doubleValue, 850)
        XCTAssertEqual(pane.proactiveAllowlistEditor.tableView.numberOfRows, 1)
        XCTAssertEqual(pane.proactiveBlocklistEditor.tableView.numberOfRows, 1)

        // Remove entries and verify persistence.
        pane.proactiveAllowlistEditor.onRemove?(["com.apple.TextEdit"])
        pane.proactiveBlocklistEditor.onRemove?(["com.apple.Terminal"])
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, [])
        XCTAssertEqual(AIPreferences.proactiveCompletionBlocklist, [])
    }

    // MARK: - Unreadable App List Recovery

    func testCorruptedAllowlistOrBlocklistDisplaysRecoveryBannerAndResets() throws {
        AIPreferences.isEnabled = true
        UserDefaults.standard.set(Data("not-json".utf8), forKey: AIPreferences.proactiveCompletionAllowlistKey)
        UserDefaults.standard.set(Data("{bad".utf8), forKey: AIPreferences.proactiveCompletionBlocklistKey)

        XCTAssertTrue(AIPreferences.proactiveCompletionAllowlistIsUnreadable)
        XCTAssertTrue(AIPreferences.proactiveCompletionBlocklistIsUnreadable)

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        XCTAssertTrue(pane.isProactiveListRecoveryVisibleForTesting)
        XCTAssertEqual(pane.proactiveListRecoveryMessageForTesting, loc.s("prefs.ai.proactive.unreadable.both"))

        let resetButton = try XCTUnwrap(pane.proactiveListRecoveryResetButtonForTesting)
        XCTAssertTrue(resetButton.isEnabled)
        trigger(resetButton)

        XCTAssertFalse(AIPreferences.proactiveCompletionAllowlistIsUnreadable)
        XCTAssertFalse(AIPreferences.proactiveCompletionBlocklistIsUnreadable)
        XCTAssertFalse(pane.isProactiveListRecoveryVisibleForTesting)
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, [])
        XCTAssertEqual(AIPreferences.proactiveCompletionBlocklist, [])
    }

    // MARK: - Cancel-on-Disable & Menu Bar Synchronization

    func testDisablingFromPreferencesCancelsSchedulerAndCoordinator() {
        AIPreferences.isEnabled = true
        AIPreferences.isProactiveCompletionEnabled = true

        let cancelledTimerCount = LockedCounter()
        let scheduler = ProactiveCompletionScheduler(
            debounceIntervalProvider: { 0.4 },
            timerFactory: { _, _ in
                { cancelledTimerCount.increment() }
            }
        )
        EventTapEngine.shared.proactiveCompletionScheduler = scheduler

        let dismissCount = LockedCounter()
        let coordinator = ProactiveCompletionCoordinator(
            caretBoundsProvider: { _ in nil },
            presentChip: { _, _ in },
            dismissChip: { dismissCount.increment() }
        )
        coordinator.stageSuggestionForTesting("world", prefix: "Hello ")
        XCTAssertTrue(coordinator.isChipVisible)

        _ = scheduler.schedule(
            typedTail: "Hello ",
            lastCharacter: " ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.apple.TextEdit",
                processID: 42
            ),
            onFire: { _ in }
        )

        let pane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            onProactiveCompletionDisabled: {
                EventTapEngine.shared.proactiveCompletionScheduler.cancel(reason: .disabled)
                coordinator.handleCancelled(.disabled)
            }
        )
        _ = pane.view
        pane.reload()

        pane.proactiveCompletionSwitch.state = .off
        trigger(pane.proactiveCompletionSwitch)

        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(cancelledTimerCount.value, 1)
        XCTAssertFalse(coordinator.isChipVisible)
        XCTAssertEqual(dismissCount.value, 1)
    }

    func testMenuBarToggleSyncsCheckmarkPreferencesAndCancelsWhenTurnedOff() throws {
        AIPreferences.isEnabled = true
        AIPreferences.isProactiveCompletionEnabled = false

        let cancelledTimerCount = LockedCounter()
        let scheduler = ProactiveCompletionScheduler(
            debounceIntervalProvider: { 0.4 },
            timerFactory: { _, _ in
                { cancelledTimerCount.increment() }
            }
        )
        EventTapEngine.shared.proactiveCompletionScheduler = scheduler

        let dismissCount = LockedCounter()
        let coordinator = ProactiveCompletionCoordinator(
            caretBoundsProvider: { _ in nil },
            presentChip: { _, _ in },
            dismissChip: { dismissCount.increment() }
        )

        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        let delegate = AppDelegate()
        delegate.proactiveCompletionCoordinator = coordinator
        delegate.refreshPreferencesAIPane = { pane.reload() }
        delegate.rebuildMenu()

        let menuItem = try XCTUnwrap(delegate.proactiveCompletionToggleMenuItem)
        XCTAssertEqual(menuItem.state, .off)
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .off)

        // Toggle ON from menu bar -> updates preference, checkmark, and Preferences switch.
        delegate.toggleProactiveCompletion(menuItem)
        XCTAssertTrue(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(delegate.proactiveCompletionToggleMenuItem?.state, .on)
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .on)

        // Stage a pending timer and visible chip, then toggle OFF from menu bar.
        coordinator.stageSuggestionForTesting("world", prefix: "Hello ")
        _ = scheduler.schedule(
            typedTail: "Hello ",
            lastCharacter: " ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.apple.TextEdit",
                processID: 42
            ),
            onFire: { _ in }
        )

        delegate.toggleProactiveCompletion(delegate.proactiveCompletionToggleMenuItem)
        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(delegate.proactiveCompletionToggleMenuItem?.state, .off)
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .off)
        XCTAssertEqual(cancelledTimerCount.value, 1)
        XCTAssertFalse(coordinator.isChipVisible)
        XCTAssertEqual(dismissCount.value, 1)

        // Toggle back ON from Preferences -> updateDynamicMenuItems syncs menu checkmark.
        pane.proactiveCompletionSwitch.state = .on
        trigger(pane.proactiveCompletionSwitch)
        delegate.updateDynamicMenuItems()
        XCTAssertEqual(delegate.proactiveCompletionToggleMenuItem?.state, .on)
    }

    // MARK: - Repetition Hints Provider Gating

    func testWireProactiveCompletionGatesRepetitionHintsOnConsentAndClearsOnForgetOrRevoke() throws {
        let delegate = AppDelegate()
        delegate.wireProactiveCompletion()
        let coordinator = try XCTUnwrap(delegate.proactiveCompletionCoordinator)

        let phrase = "thanks for following up today"
        for _ in 0..<TypedRepetitionDetector.repeatThreshold {
            _ = TypedRepetitionDetector.shared.record(phrase: phrase)
        }

        // Without active consent, provider must return empty.
        XCTAssertFalse(TypedRepetitionPreferences.isActive)
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [])

        // Enable with current consent -> confirmed phrase flows into provider.
        TypedRepetitionPreferences.grantedConsentVersion = TypedRepetitionPreferences.currentConsentVersion
        TypedRepetitionPreferences.isEnabled = true
        XCTAssertTrue(TypedRepetitionPreferences.isActive)
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [phrase])

        // forgetAll() clears cached hints immediately.
        TypedRepetitionDetector.shared.forgetAll()
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [])

        // Re-confirm phrase, then revokeConsent() -> clears hints and disables active state.
        for _ in 0..<TypedRepetitionDetector.repeatThreshold {
            _ = TypedRepetitionDetector.shared.record(phrase: phrase)
        }
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [phrase])

        TypedRepetitionPreferences.revokeConsent()
        XCTAssertFalse(TypedRepetitionPreferences.isActive)
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [])
        XCTAssertEqual(TypedRepetitionDetector.shared.recentConfirmedPhrases, [])
    }

    // MARK: - Localization Parity

    func testProactiveCompletionLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "menu.proactiveCompletion.toggle",
            "prefs.ai.proactive.card",
            "prefs.ai.proactive.enable",
            "prefs.ai.proactive.hint",
            "prefs.ai.proactive.debounce",
            "prefs.ai.proactive.debounce.value",
            "prefs.ai.proactive.debounce.hint",
            "prefs.ai.proactive.allowlist",
            "prefs.ai.proactive.allowlist.empty",
            "prefs.ai.proactive.allowlist.hint",
            "prefs.ai.proactive.allowlist.show",
            "prefs.ai.proactive.allowlist.hide",
            "prefs.ai.proactive.allowlist.summary.all",
            "prefs.ai.proactive.allowlist.summary.count",
            "prefs.ai.proactive.blocklist",
            "prefs.ai.proactive.blocklist.empty",
            "prefs.ai.proactive.blocklist.hint",
            "prefs.ai.proactive.blocklist.blockRecent",
            "prefs.ai.proactive.blocklist.show",
            "prefs.ai.proactive.blocklist.hide",
            "prefs.ai.proactive.blocklist.summary.none",
            "prefs.ai.proactive.blocklist.summary.count",
            "prefs.ai.proactive.unreadable.allowlist",
            "prefs.ai.proactive.unreadable.blocklist",
            "prefs.ai.proactive.unreadable.both",
            "prefs.ai.proactive.unreadable.reset",
            "prefs.ai.proactive.unreadable.resetDone"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing key \(key) in \(language.rawValue)")
            }
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = UnfairLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}
