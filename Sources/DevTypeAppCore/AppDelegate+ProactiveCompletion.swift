import AppKit
import ExpanderEngine
import Foundation

/// Bounded, memory-only cache of recently confirmed `TypedRepetitionDetector.Candidate` phrases
/// supplied to `ProactiveCompletionContextAssembler` only while `TypedRepetitionPreferences.isActive`
/// is true. Never writes to disk or `UserDefaults`.
final class ProactiveRepetitionHintStore: @unchecked Sendable {
    static let defaultMaxHints = 20

    private let lock = UnfairLock()
    private let maxHints: Int
    private let isActiveProvider: @Sendable () -> Bool
    private var phrases: [String] = []

    init(
        maxHints: Int = ProactiveRepetitionHintStore.defaultMaxHints,
        isActiveProvider: @escaping @Sendable () -> Bool = { TypedRepetitionPreferences.isActive }
    ) {
        self.maxHints = max(1, maxHints)
        self.isActiveProvider = isActiveProvider
    }

    func record(_ candidate: TypedRepetitionDetector.Candidate) {
        guard isActiveProvider() else {
            clear()
            return
        }
        let trimmed = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        lock.withLock {
            phrases.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            phrases.append(trimmed)
            if phrases.count > maxHints {
                phrases.removeFirst(phrases.count - maxHints)
            }
        }
    }

    func hints() -> [String] {
        guard isActiveProvider() else {
            clear()
            return []
        }
        return lock.withLock { phrases }
    }

    func clear() {
        lock.withLock {
            phrases.removeAll()
        }
    }
}

extension AppDelegate {
    /// Wires `EventTapEngine.shared` to `ProactiveCompletionCoordinator` so pause-debounced
    /// proactive completions stay completely off `TapRunLoopThread` and never steal focus.
    func wireProactiveCompletion() {
        if let observer = repetitionForgetObserver {
            NotificationCenter.default.removeObserver(observer)
            repetitionForgetObserver = nil
        }

        let hintStore = proactiveRepetitionHintStore
        repetitionForgetObserver = NotificationCenter.default.addObserver(
            forName: TypedRepetitionDetector.didForgetAllNotification,
            object: TypedRepetitionDetector.shared,
            queue: nil
        ) { [weak hintStore] _ in
            hintStore?.clear()
        }

        let coordinator = ProactiveCompletionCoordinator(
            repetitionHintsProvider: { [weak hintStore] in
                hintStore?.hints() ?? []
            }
        )
        coordinator.onDeliver = { [weak self] payload in
            self?.injectProactiveCompletion(payload)
        }
        proactiveCompletionCoordinator = coordinator

        EventTapEngine.shared.onProactiveCompletionKey = { [weak coordinator] action in
            coordinator?.handleKeyAction(action) ?? false
        }
        EventTapEngine.shared.onProactiveCompletionTriggered = { [weak coordinator] request in
            coordinator?.handleScheduledTrigger(request)
        }
        EventTapEngine.shared.onProactiveCompletionCancelled = { [weak coordinator] reason in
            coordinator?.handleCancelled(reason)
        }
    }

    /// Cancels any pending pause-debounce timer and dismisses any visible proactive completion chip
    /// when proactive completions are disabled globally or for the active app.
    func cancelActiveProactiveCompletionForDisabledState() {
        EventTapEngine.shared.proactiveCompletionScheduler.cancel(reason: .disabled)
        proactiveCompletionCoordinator?.handleCancelled(.disabled)
    }

    /// Delivers an accepted proactive completion chunk through `TextInjectionPipeline.shared.inject`
    /// with `erasePlan: .empty` and `secureClipboardPaste: true`, gated by `AIPromptLeakGuard`.
    func injectProactiveCompletion(_ payload: ProactiveCompletionCoordinator.DeliveryPayload) {
        guard !payload.text.isEmpty else { return }

        guard ProactiveCompletionContract.isCleanOfPromptLeak(
            payload.text,
            exempting: payload.exemptingPrefix
        ) else {
            DevTypeLog.store.error(
                "[AI] proactive completion refused at delivery boundary — prompt leak guard matched"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: "proactive-completion-boundary",
                error: "promptEcho",
                detail: "proactive completion contained prompt text at delivery boundary"
            )
            return
        }

        let sourceApp = payload.sourcePID.flatMap { NSRunningApplication(processIdentifier: $0) }
            ?? NSWorkspace.shared.frontmostApplication
        let snapshot = PermissionCoordinator.shared.cachedSnapshot
        let snippet = SnippetModel(
            title: "Proactive Completion",
            triggerKeyword: "",
            replacementText: payload.text
        )
        let needsCursor = InjectionPlanner.needsCursorHID(
            cursorOffset: nil,
            totalUTF16Length: payload.text.utf16.count
        )
        let isTerminal = AXContextChecker.shared.isFrontmostAppTerminal()
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: isTerminal,
            needsCursorHID: needsCursor,
            isMultiLine: payload.text.contains(where: \.isNewline)
        )
        if case .refuse = plan {
            return
        }

        let expectedPID = sourceApp?.processIdentifier
        let suspension = EventTapEngine.shared.suspendMatching(reason: "proactiveCompletionDelivery")
        TextInjectionPipeline.shared.inject(
            snippet: snippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            plan: plan,
            erasePlan: .empty,
            preResolvedText: payload.text,
            secureClipboardPaste: true,
            shouldContinue: {
                guard let expectedPID else { return true }
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID
            },
            replacingSelection: nil,
            completion: { [weak self] _ in
                suspension.release()
                self?.refreshStatusItemUI()
            }
        )
    }
}
