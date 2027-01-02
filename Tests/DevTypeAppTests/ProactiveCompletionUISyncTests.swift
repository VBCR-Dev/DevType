import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Verifies proactive completion discovery and control across onboarding, AI Preferences,
/// status bar menu, and live memory-only repetition hint wiring.
@MainActor
final class ProactiveCompletionUISyncTests: XCTestCase {

    private var savedProactiveEnabled: Any?
    private var savedProactiveDebounce: Any?
    private var savedProactiveAllowlist: Any?
    private var savedProactiveBlocklist: Any?
    private var savedRepetitionEnabled: Any?
    private var savedRepetitionConsent: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        savedProactiveEnabled = defaults.object(forKey: AIPreferences.proactiveCompletionEnabledKey)
        savedProactiveDebounce = defaults.object(forKey: AIPreferences.proactiveCompletionDebounceMsKey)
        savedProactiveAllowlist = defaults.object(forKey: AIPreferences.proactiveCompletionAllowlistKey)
        savedProactiveBlocklist = defaults.object(forKey: AIPreferences.proactiveCompletionBlocklistKey)
        savedRepetitionEnabled = defaults.object(forKey: TypedRepetitionPreferences.enabledKey)
        savedRepetitionConsent = defaults.object(forKey: TypedRepetitionPreferences.consentKey)

        defaults.removeObject(forKey: AIPreferences.proactiveCompletionEnabledKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionDebounceMsKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionAllowlistKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionBlocklistKey)
        defaults.removeObject(forKey: TypedRepetitionPreferences.enabledKey)
        defaults.removeObject(forKey: TypedRepetitionPreferences.consentKey)
    }

    override func tearDown() {
        restore(savedProactiveEnabled, forKey: AIPreferences.proactiveCompletionEnabledKey)
        restore(savedProactiveDebounce, forKey: AIPreferences.proactiveCompletionDebounceMsKey)
        restore(savedProactiveAllowlist, forKey: AIPreferences.proactiveCompletionAllowlistKey)
        restore(savedProactiveBlocklist, forKey: AIPreferences.proactiveCompletionBlocklistKey)
        restore(savedRepetitionEnabled, forKey: TypedRepetitionPreferences.enabledKey)
        restore(savedRepetitionConsent, forKey: TypedRepetitionPreferences.consentKey)
        TypedRepetitionDetector.shared.forgetAll()
        super.tearDown()
    }

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func trigger(_ control: NSControl) {
        if let action = control.action {
            NSApp.sendAction(action, to: control.target, from: control)
        }
    }

    // MARK: - Onboarding .done opt-in card

    func testOnboardingDoneStepShowsDefaultOffProactiveOptInWhenAIAvailableAndStaysInSync() {
        XCTAssertEqual(
            PermissionOnboardingController.Step.allCases,
            [.welcome, .inputMonitoring, .accessibilityAndPost, .done],
            "Step enum must remain deterministic without adding new cases"
        )

        let grantedSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: true,
            canPostEvents: true
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { grantedSnapshot },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            aiAvailabilityProvider: { .available },
            onFinished: { _ in }
        )
        _ = controller.view

        XCTAssertEqual(controller.currentStepForTesting, .done)
        XCTAssertFalse(controller.isProactiveTypingCardHiddenForTesting)
        XCTAssertEqual(controller.proactiveTypingSwitchForTesting.state, .off)
        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)

        // Turning on from onboarding updates AIPreferences.
        controller.proactiveTypingSwitchForTesting.state = .on
        trigger(controller.proactiveTypingSwitchForTesting)
        XCTAssertTrue(AIPreferences.isProactiveCompletionEnabled)

        // External preference change synchronizes onboarding switch back off.
        AIPreferences.isProactiveCompletionEnabled = false
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        XCTAssertEqual(controller.proactiveTypingSwitchForTesting.state, .off)
    }

    func testOnboardingDoneStepHidesProactiveOptInWhenAIUnavailable() {
        let grantedSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: true,
            canPostEvents: true
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { grantedSnapshot },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            aiAvailabilityProvider: { .unavailable(.unsupportedOS) },
            onFinished: { _ in }
        )
        _ = controller.view

        XCTAssertEqual(controller.currentStepForTesting, .done)
        XCTAssertTrue(controller.isProactiveTypingCardHiddenForTesting)
        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
    }

    // MARK: - AI Preferences Proactive Typing card

    func testAIPreferencesProactiveCardBindsOptInDebounceListsAndUnreadableReset() throws {
        let pane = AIPreferencesViewController(featureAvailable: true, showExperimentalLappi: false)
        _ = pane.view
        pane.reload()

        // Default state
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .off)
        let slider = try XCTUnwrap(pane.proactiveDebounceSliderForTesting)
        XCTAssertEqual(slider.doubleValue, Double(AIPreferences.defaultProactiveCompletionDebounceMs), accuracy: 0.5)
        XCTAssertTrue(pane.isProactiveUnreadableBannerHiddenForTesting)

        // Toggle opt-in on
        pane.proactiveCompletionSwitch.state = .on
        trigger(pane.proactiveCompletionSwitch)
        XCTAssertTrue(AIPreferences.isProactiveCompletionEnabled)

        // Update debounce slider
        slider.doubleValue = 750
        trigger(slider)
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 750)

        // Allowlist & blocklist collapsible editors
        let allowDisclosure = try XCTUnwrap(pane.proactiveAllowlistDisclosureButton)
        let blockDisclosure = try XCTUnwrap(pane.proactiveBlocklistDisclosureButton)
        XCTAssertFalse(allowDisclosure.isExpanded)
        XCTAssertFalse(blockDisclosure.isExpanded)
        allowDisclosure.performClick(nil)
        blockDisclosure.performClick(nil)
        XCTAssertTrue(allowDisclosure.isExpanded)
        XCTAssertTrue(blockDisclosure.isExpanded)

        pane.proactiveAllowlistEditor.onAdd?(["com.microsoft.VSCode"])
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, ["com.microsoft.VSCode"])
        pane.proactiveBlocklistEditor.onAdd?(["com.apple.Terminal"])
        XCTAssertEqual(AIPreferences.proactiveCompletionBlocklist, ["com.apple.Terminal"])

        // Unreadable list recovery banner and reset
        UserDefaults.standard.set(Data("corrupt-json".utf8), forKey: AIPreferences.proactiveCompletionBlocklistKey)
        pane.reload()
        XCTAssertTrue(AIPreferences.proactiveCompletionBlocklistIsUnreadable)
        XCTAssertFalse(pane.isProactiveUnreadableBannerHiddenForTesting)

        let resetButton = try XCTUnwrap(pane.proactiveUnreadableResetButtonForTesting)
        resetButton.performClick(nil)
        XCTAssertFalse(AIPreferences.proactiveCompletionBlocklistIsUnreadable)
        XCTAssertTrue(pane.isProactiveUnreadableBannerHiddenForTesting)

        // Reload synchronization from external change
        AIPreferences.isProactiveCompletionEnabled = false
        AIPreferences.proactiveCompletionDebounceMs = 1_200
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        XCTAssertEqual(pane.proactiveCompletionSwitch.state, .off)
        XCTAssertEqual(slider.doubleValue, 1_200, accuracy: 0.5)
    }

    // MARK: - Status bar menu global & contextual per-app toggles

    func testStatusMenuGlobalAndContextualPerAppTogglesRespectAllowlistPrecedenceAndCancelActiveChip() throws {
        let loc = LocalizationManager.shared
        let delegate = AppDelegate()
        let tracker = LastExternalAppTracker()
        delegate.lastExternalAppTracker = tracker
        delegate.ownBundleIDProvider = { "com.devtype.DevType" }
        delegate.frontmostAppBundleIDProvider = { "com.devtype.DevType" }

        let coordinator = ProactiveCompletionCoordinator(
            caretBoundsProvider: { _ in nil },
            presentChip: { _, _ in },
            dismissChip: {}
        )
        delegate.proactiveCompletionCoordinator = coordinator
        delegate.rebuildMenuForTesting()

        let globalItem = try XCTUnwrap(delegate.proactiveCompletionToggleMenuItemForTesting)
        let frontItem = try XCTUnwrap(delegate.proactiveCompletionFrontmostMenuItemForTesting)

        // Default off; contextual item disabled when DevType itself is frontmost.
        XCTAssertEqual(globalItem.state, .off)
        XCTAssertFalse(frontItem.isEnabled)
        XCTAssertFalse(delegate.validateMenuItem(frontItem))

        // Global toggle on then off cancels active chip.
        delegate.toggleProactiveCompletions(globalItem)
        XCTAssertTrue(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(globalItem.state, .on)

        coordinator.stageSuggestionForTesting("world", prefix: "Hello ")
        XCTAssertTrue(coordinator.isChipVisible)
        let generationBeforeDisable = EventTapEngine.shared.proactiveCompletionScheduler.currentGeneration
        delegate.toggleProactiveCompletions(globalItem)
        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(globalItem.state, .off)
        XCTAssertFalse(coordinator.isChipVisible)
        XCTAssertGreaterThan(
            EventTapEngine.shared.proactiveCompletionScheduler.currentGeneration,
            generationBeforeDisable
        )

        // Switch frontmost app to Safari.
        tracker.recordActivation(
            bundleIdentifier: "com.apple.Safari",
            localizedName: "Safari",
            processIdentifier: 2_002
        )
        delegate.frontmostAppBundleIDProvider = { "com.apple.Safari" }
        delegate.updateDynamicMenuItemsForTesting()

        XCTAssertTrue(frontItem.isEnabled)
        XCTAssertTrue(delegate.validateMenuItem(frontItem))
        XCTAssertEqual(frontItem.title, loc.s("menu.proactive.disable.front.named", "Safari"))

        // Empty allowlist -> toggles blocklist membership and cancels active chip when blocking.
        coordinator.stageSuggestionForTesting("completion", prefix: "Test ")
        XCTAssertTrue(coordinator.isChipVisible)
        delegate.toggleProactiveCompletionFrontmostApp(frontItem)
        XCTAssertEqual(AIPreferences.proactiveCompletionBlocklist, ["com.apple.Safari"])
        XCTAssertFalse(coordinator.isChipVisible)
        XCTAssertEqual(frontItem.title, loc.s("menu.proactive.enable.front.named", "Safari"))

        delegate.toggleProactiveCompletionFrontmostApp(frontItem)
        XCTAssertTrue(AIPreferences.proactiveCompletionBlocklist.isEmpty)
        XCTAssertEqual(frontItem.title, loc.s("menu.proactive.disable.front.named", "Safari"))

        // Non-empty allowlist -> toggles allowlist membership and clears conflicting blocklist entry.
        AIPreferences.proactiveCompletionAllowlist = ["com.microsoft.VSCode"]
        AIPreferences.proactiveCompletionBlocklist = ["com.apple.Safari"]
        delegate.updateDynamicMenuItemsForTesting()
        XCTAssertEqual(frontItem.title, loc.s("menu.proactive.enable.front.named", "Safari"))

        delegate.toggleProactiveCompletionFrontmostApp(frontItem)
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, ["com.apple.Safari", "com.microsoft.VSCode"])
        XCTAssertTrue(AIPreferences.proactiveCompletionBlocklist.isEmpty)
        XCTAssertEqual(frontItem.title, loc.s("menu.proactive.disable.front.named", "Safari"))

        // Removing from non-empty allowlist disables the app and cancels active chip.
        coordinator.stageSuggestionForTesting("again", prefix: "Try ")
        delegate.toggleProactiveCompletionFrontmostApp(frontItem)
        XCTAssertEqual(AIPreferences.proactiveCompletionAllowlist, ["com.microsoft.VSCode"])
        XCTAssertTrue(AIPreferences.proactiveCompletionBlocklist.isEmpty)
        XCTAssertFalse(coordinator.isChipVisible)
    }

    // MARK: - Repetition hint gating

    func testWireProactiveCompletionGatesRepetitionHintsAndClearsOnForgetAndRevoke() throws {
        let delegate = AppDelegate()
        delegate.wireProactiveCompletion()
        let coordinator = try XCTUnwrap(delegate.proactiveCompletionCoordinator)

        let candidate = TypedRepetitionDetector.Candidate(
            text: "Thanks for reviewing this pull request",
            occurrences: 3,
            bundleID: "com.apple.Safari"
        )

        // Inactive by default -> hints are ignored and never exposed.
        XCTAssertFalse(TypedRepetitionPreferences.isActive)
        delegate.proactiveRepetitionHintStore.record(candidate)
        XCTAssertTrue(coordinator.repetitionHintsForTesting().isEmpty)

        // Active -> hints flow to ProactiveCompletionCoordinator.
        TypedRepetitionPreferences.isEnabled = true
        TypedRepetitionPreferences.grantedConsentVersion = TypedRepetitionPreferences.currentConsentVersion
        XCTAssertTrue(TypedRepetitionPreferences.isActive)

        delegate.proactiveRepetitionHintStore.record(candidate)
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [candidate.text])

        // forgetAll() clears cached hints immediately.
        TypedRepetitionDetector.shared.forgetAll()
        XCTAssertTrue(coordinator.repetitionHintsForTesting().isEmpty)

        // Re-record then revokeConsent() clears cached hints and disables future hints.
        delegate.proactiveRepetitionHintStore.record(candidate)
        XCTAssertEqual(coordinator.repetitionHintsForTesting(), [candidate.text])

        TypedRepetitionPreferences.revokeConsent()
        XCTAssertFalse(TypedRepetitionPreferences.isActive)
        XCTAssertTrue(coordinator.repetitionHintsForTesting().isEmpty)
    }
}
