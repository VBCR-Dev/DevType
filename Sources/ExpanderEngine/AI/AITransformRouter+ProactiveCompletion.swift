import Foundation

extension AITransformRouter {
    /// Cancels any in-flight proactive completion request immediately.
    public func cancelProactiveCompletion() {
        activeProactiveCompletionHandle?.discard()
        activeProactiveCompletionHandle = nil
    }

    /// Runs a single-flight proactive completion request for `context`.
    ///
    /// Cancels any previously in-flight proactive completion request before starting a new one.
    /// Defaults to `AIProviderMode.automatic` so macOS 26+ prefers Apple Foundation Models while
    /// macOS 14–25 falls back to `EmbeddedLocalLLMBackend` or `LocalHTTPTransformBackend`.
    public func completeProactively(
        context: ProactiveCompletionContext,
        providerModeOverride: AIProviderMode? = .automatic
    ) async -> Result<String, AITransformError> {
        // Single-flight cancellation: supersede any prior proactive request immediately.
        let previous = activeProactiveCompletionHandle
        previous?.discard()
        activeProactiveCompletionHandle = nil

        let trimmedPrefix = context.effectivePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrefix.isEmpty else {
            return .failure(.emptyInput)
        }

        let privacyGate = ProactivePrivacyGate(
            appRuleStore: appRuleStore,
            secretLedger: secretLedger
        )
        let resolvedPageHost = ProactivePrivacyGate.pageHost(from: context.browserURL)
            ?? pageHostResolver.cached(context.bundleID)
        let hintSurfaces: [String] = context.snippetHints.flatMap { [$0.trigger, $0.body] }
            + context.repetitionHints
        let preDispatchDecision = privacyGate.evaluateProactiveContext(
            bundleID: context.bundleID,
            browserURL: context.browserURL,
            windowTitle: context.windowTitle,
            effectivePrefix: context.effectivePrefix,
            additionalSurfaces: hintSurfaces,
            pageHost: resolvedPageHost
        )
        if case .blocked(let reason) = preDispatchDecision {
            DevTypeLog.store.info(
                "[AI] proactive completion blocked pre-dispatch reason=\(reason.rawValue, privacy: .public)"
            )
            return .failure(.egressBlocked(reason))
        }

        let resolution = await resolveBackendForProactiveCompletion(modeOverride: providerModeOverride)
        guard !Task.isCancelled else {
            return .failure(.discarded)
        }

        let backend: any AITransformBackend
        switch resolution {
        case .backend(let selected):
            backend = selected
        case .unavailable(let reason):
            return .failure(.unavailable(reason))
        }
        // Text the user has not chosen to send anywhere never leaves the Mac.
        guard backend.dataLocality == .onDevice else {
            return .failure(.egressBlocked(.appPolicyLocalOnly))
        }

        // Only the user's own text is the input. Metadata and hints are instructions, or they
        // would be framed as text to transform and exempted from the backends' echo checks.
        let instructions = ProactiveCompletionContract.instructions(context: context)

        let isLocalHTTPBackend = backend.backendID == "local.http" || backend is LocalHTTPTransformBackend
        let dispatchInput: String
        let dispatchInstructions: String
        let redactionContext: PreEgressPrivacyGuard.RedactionContext?
        if isLocalHTTPBackend {
            switch PreEgressPrivacyGuard.evaluate(
                input: context.effectivePrefix,
                customInstructions: instructions,
                ledger: secretLedger
            ) {
            case .blocked(let reason):
                DevTypeLog.store.info(
                    "[AI] proactive local HTTP blocked reason=\(reason.rawValue, privacy: .public)"
                )
                return .failure(.egressBlocked(reason))
            case .allowed(let redaction):
                dispatchInput = redaction.redactedText
                dispatchInstructions = redaction.redactedCustomInstructions ?? instructions
                redactionContext = redaction
            }
        } else {
            dispatchInput = context.effectivePrefix
            dispatchInstructions = instructions
            redactionContext = nil
        }

        let childBox = ProactiveChildHandleBox()
        let rawResult: Result<String, AITransformError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let handle = backend.transform(
                    kind: .custom,
                    input: dispatchInput,
                    customInstructions: dispatchInstructions,
                    after: previous,
                    completionQueue: .global(qos: .userInitiated),
                    completion: { outcome in
                        continuation.resume(returning: outcome)
                    }
                )
                childBox.attach(handle)
                Task { [weak self] in
                    await self?.registerProactiveCompletionHandle(handle)
                }
            }
        } onCancel: {
            childBox.discard()
        }

        await childBox.settled()
        clearProactiveCompletionHandleIfMatching(childBox.currentHandle)

        switch rawResult {
        case .failure(let error):
            return .failure(error)
        case .success(let rawText):
            let candidateText: String
            if let redactionContext, redactionContext.redactedCount > 0 {
                let restored = redactionContext.restore(rawText, isFinal: true)
                guard !restored.containsDamagedPlaceholder else {
                    return .failure(.discarded)
                }
                candidateText = restored.text
            } else {
                candidateText = rawText
            }

            if case .blocked(let reason) = privacyGate.evaluateText([rawText, candidateText]) {
                DevTypeLog.store.info(
                    "[AI] proactive completion output blocked reason=\(reason.rawValue, privacy: .public)"
                )
                return .failure(.egressBlocked(reason))
            }

            switch ProactiveCompletionContract.sanitizeAndValidate(
                candidateText,
                context: context
            ) {
            case .success(let clean):
                if case .blocked(let reason) = privacyGate.evaluateText(clean) {
                    DevTypeLog.store.info(
                        "[AI] proactive completion sanitized output blocked reason=\(reason.rawValue, privacy: .public)"
                    )
                    return .failure(.egressBlocked(reason))
                }
                return .success(clean)
            case .failure(.promptLeak):
                return .failure(.promptEcho)
            case .failure(.empty), .failure(.repeatsPrefix):
                return .failure(.discarded)
            }
        }
    }

    private func registerProactiveCompletionHandle(_ handle: AITransformDiscardHandle) {
        activeProactiveCompletionHandle = handle
    }

    private func clearProactiveCompletionHandleIfMatching(_ handle: AITransformDiscardHandle?) {
        guard let handle, let current = activeProactiveCompletionHandle, current === handle else {
            return
        }
        activeProactiveCompletionHandle = nil
    }
}

private final class ProactiveChildHandleBox: @unchecked Sendable {
    private let lock = UnfairLock()
    private var handle: AITransformDiscardHandle?
    private var discardRequested = false

    var currentHandle: AITransformDiscardHandle? {
        lock.withLock { handle }
    }

    func attach(_ handle: AITransformDiscardHandle) {
        let shouldDiscard: Bool = lock.withLock {
            self.handle = handle
            return discardRequested
        }
        if shouldDiscard {
            handle.discard()
        }
    }

    func discard() {
        let current: AITransformDiscardHandle? = lock.withLock {
            discardRequested = true
            return handle
        }
        current?.discard()
    }

    func settled() async {
        guard let current = lock.withLock({ handle }) else { return }
        await current.settled()
    }
}
