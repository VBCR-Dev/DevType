import Carbon.HIToolbox
import Foundation
import XCTest
@testable import ExpanderEngine

final class ProactiveCompletionPreferencesTests: XCTestCase {
    private var savedEnabled: Any?
    private var savedDebounce: Any?
    private var savedAllowlist: Any?
    private var savedBlocklist: Any?
    private var savedSelfBundleProvider: (() -> String?)?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedEnabled = defaults.object(forKey: AIPreferences.proactiveCompletionEnabledKey)
        savedDebounce = defaults.object(forKey: AIPreferences.proactiveCompletionDebounceMsKey)
        savedAllowlist = defaults.object(forKey: AIPreferences.proactiveCompletionAllowlistKey)
        savedBlocklist = defaults.object(forKey: AIPreferences.proactiveCompletionBlocklistKey)
        savedSelfBundleProvider = AIPreferences.selfBundleIdentifierProvider
        AIPreferences.selfBundleIdentifierProvider = { "com.devtype.app" }

        defaults.removeObject(forKey: AIPreferences.proactiveCompletionEnabledKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionDebounceMsKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionAllowlistKey)
        defaults.removeObject(forKey: AIPreferences.proactiveCompletionBlocklistKey)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        restore(savedEnabled, forKey: AIPreferences.proactiveCompletionEnabledKey, in: defaults)
        restore(savedDebounce, forKey: AIPreferences.proactiveCompletionDebounceMsKey, in: defaults)
        restore(savedAllowlist, forKey: AIPreferences.proactiveCompletionAllowlistKey, in: defaults)
        restore(savedBlocklist, forKey: AIPreferences.proactiveCompletionBlocklistKey, in: defaults)
        if let savedSelfBundleProvider {
            AIPreferences.selfBundleIdentifierProvider = savedSelfBundleProvider
        }
        super.tearDown()
    }

    private func restore(_ value: Any?, forKey key: String, in defaults: UserDefaults) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func testDefaultsAreOptInOffAnd400MsDebounce() {
        XCTAssertFalse(AIPreferences.isProactiveCompletionEnabled)
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 400)
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceInterval, 0.4, accuracy: 0.0_001)
    }

    func testDebounceDelayClampsToValidRange() {
        AIPreferences.proactiveCompletionDebounceMs = 20
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 150)

        AIPreferences.proactiveCompletionDebounceMs = 9_999
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 2_000)

        AIPreferences.proactiveCompletionDebounceMs = 550
        XCTAssertEqual(AIPreferences.proactiveCompletionDebounceMs, 550)
    }

    func testAllowlistBlocklistAndFailClosedCorruptDefaults() {
        XCTAssertTrue(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Notes"))
        XCTAssertFalse(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.devtype.app"))

        AIPreferences.addProactiveCompletionBlocklistApp("com.apple.Terminal")
        XCTAssertFalse(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Terminal"))
        XCTAssertTrue(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Notes"))

        AIPreferences.addProactiveCompletionAllowlistApp("com.apple.Notes")
        XCTAssertTrue(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Notes"))
        XCTAssertFalse(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Safari"))

        // Corrupt allowlist fails closed.
        UserDefaults.standard.set(Data([0xFF, 0xFE, 0x00]), forKey: AIPreferences.proactiveCompletionAllowlistKey)
        XCTAssertTrue(AIPreferences.proactiveCompletionAllowlistIsUnreadable)
        XCTAssertFalse(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.Notes"))
    }

    func testBuiltInPasswordManagersAreRejectedByDefaultUnlessExplicitlyAllowlisted() {
        for passwordManager in AppRuleStore.defaultBlockedBundleIDs {
            XCTAssertFalse(
                AIPreferences.isProactiveCompletionAllowed(bundleID: passwordManager),
                "Expected \(passwordManager) to be blocked by default"
            )
        }

        // Explicit user allowlist override permits proactive completion for that app.
        AIPreferences.addProactiveCompletionAllowlistApp("com.1password.1password")
        XCTAssertTrue(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.1password.1password"))
        XCTAssertFalse(AIPreferences.isProactiveCompletionAllowed(bundleID: "com.apple.passwords"))
    }
}

final class ProactiveCompletionContractAndAssemblerTests: XCTestCase {
    func testSanitizeStripsPrefixOverlapQuotesAndEnforcesPromptLeakGuard() {
        let prefix = "Please send the quarterly report "
        let overlapped = "\"quarterly report to the finance team by Friday.\""
        let clean = ProactiveCompletionContract.sanitizeAndValidate(overlapped, prefix: prefix)
        XCTAssertEqual(clean, .success("to the finance team by Friday."))

        let leakedGlobal = "Return only the corrected text — no commentary, labels, or quotes."
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate(leakedGlobal, prefix: prefix),
            .failure(.promptLeak)
        )

        let leakedContract = "Output ONLY the continuation text to append."
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate(leakedContract, prefix: prefix),
            .failure(.promptLeak)
        )
    }

    func testSanitizeStripsLongAndRespacedEchoes() {
        let typed = "The committee has reviewed every proposal that was submitted during the spring session and"
        XCTAssertGreaterThan(typed.count, 64)
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate(typed + " will vote soon.", prefix: typed + " "),
            .success("will vote soon.")
        )
        let respaced = typed.uppercased().replacingOccurrences(of: " ", with: "  ")
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate(respaced + " will vote soon.", prefix: typed + " "),
            .success("will vote soon.")
        )
        // A shared run inside a word is not an echo.
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate("thatched roofs", prefix: "we did that "),
            .success("thatched roofs")
        )
    }

    func testSanitizeRejectsRepeatFromTheMiddleOfThePrefix() {
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate(
                "The quarterly numbers look strong",
                prefix: "The quarterly numbers look strong this year. We should "
            ),
            .failure(.repeatsPrefix)
        )
    }

    func testSanitizeSeparatesContinuationFromTheTypedWord() {
        let cases: [(prefix: String, raw: String, expected: String)] = [
            ("send it", "to the team", " to the team"),
            ("send it ", " to the team ", "to the team"),
            ("Done.", "Then we go.", " Then we go."),
            ("Done", ", then we go", ", then we go"),
            ("send the quart", "quarterly report", "erly report"),
            ("Hel", "Hello world.", "lo world."),
            ("We", "went home early.", " went home early."),
            ("I", "imagine we could", " imagine we could"),
            ("the ", "theory holds", "theory holds"),
            ("he said \"", "yes", "yes"),
            ("meet at 5:", "30 sharp", "30 sharp"),
            ("これは本", "です。", "です。")
        ]
        for item in cases {
            XCTAssertEqual(
                ProactiveCompletionContract.sanitizeAndValidate(item.raw, prefix: item.prefix),
                .success(item.expected),
                item.prefix
            )
        }
    }

    func testSanitizeRejectsTheReferenceSectionButNotItsContent() {
        let context = ProactiveCompletionContext(
            typedTail: "Best ",
            effectivePrefix: "Best ",
            bundleID: "com.apple.Notes",
            windowTitle: "Release Notes Q3",
            browserURL: "https://example.com/a",
            snippetHints: [ProactiveCompletionSnippetHint(trigger: ";sig", body: "Best regards, the whole team")]
        )
        for leak in [
            "app=com.apple.Notes",
            "window=Release Notes Q3",
            "url=https://example.com/a",
            "- ;sig: Best regards, the"
        ] {
            XCTAssertEqual(
                ProactiveCompletionContract.sanitizeAndValidate(leak, context: context),
                .failure(.promptLeak),
                leak
            )
        }
        XCTAssertEqual(
            ProactiveCompletionContract.sanitizeAndValidate("Best regards, the whole team", context: context),
            .success("regards, the whole team")
        )
    }

    /// The typed buffer spans fields and sent messages; the field does not.
    func testReadableFieldWinsOverTheTypedBuffer() {
        let cases: [(typed: String, field: String?, expected: String)] = [
            ("sent message there", "Fresh note ", "Fresh note "),
            ("old text\rHello wor", "Hello wo", "Hello wor"),
            ("ha ha ha ha ", "ha ha ", "ha ha ha ha "),
            ("first\rHello world ", "Dear Bob,\nHello world ", "Dear Bob,\nHello world "),
            ("sent message\rHel", nil, "Hel"),
            ("sent message\r", nil, ""),
            ("Hello world ", nil, "Hello world ")
        ]
        for item in cases {
            XCTAssertEqual(
                ProactiveCompletionContextAssembler.effectivePrefix(typedTail: item.typed, axPrefix: item.field),
                item.expected,
                item.typed
            )
        }
    }

    func testNextWordChunkSplitsSequentially() {
        let first = ProactiveCompletionContract.nextWordChunk(from: "to the team tomorrow.")
        XCTAssertEqual(first.accepted, "to ")
        XCTAssertEqual(first.remaining, "the team tomorrow.")

        let second = ProactiveCompletionContract.nextWordChunk(from: first.remaining)
        XCTAssertEqual(second.accepted, "the ")
        XCTAssertEqual(second.remaining, "team tomorrow.")
    }

    func testAssemblerIncludesNonSecretScopedSnippetsAndExcludesSecrets() {
        let secret = SnippetModel(
            title: "Production API Token",
            triggerKeyword: ";tok",
            replacementText: "sk-live-super-secret-deployment-token",
            isSecret: true
        )
        let matching = SnippetModel(
            title: "Deployment Checklist",
            triggerKeyword: ";deploy",
            replacementText: "Run canary health checks before promoting the release.",
            includeApps: ["com.apple.Notes"]
        )
        let wrongApp = SnippetModel(
            title: "Deployment Notes",
            triggerKeyword: ";dnotes",
            replacementText: "Deployment rollback instructions for terminal.",
            includeApps: ["com.apple.Terminal"]
        )
        let disabled = SnippetModel(
            title: "Disabled Deploy",
            triggerKeyword: ";dd",
            replacementText: "Deployment disabled snippet body.",
            enabled: false
        )

        let assembler = ProactiveCompletionContextAssembler(axPrefixReader: { _ in
            "Preparing the deployment checklist for tonight: "
        })
        let frontmost = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Notes",
            processID: 42,
            windowTitle: "Release Notes",
            browserURL: nil
        )
        let context = assembler.assemble(
            typedTail: "checklist for tonight: ",
            frontmostContext: frontmost,
            snippets: [secret, matching, wrongApp, disabled],
            repetitionCandidates: ["deployment checklist verified"],
            allowAXEnrichment: true
        )

        XCTAssertEqual(context.effectivePrefix, "Preparing the deployment checklist for tonight: ")
        XCTAssertEqual(context.snippetHints.map(\.trigger), [";deploy"])
        XCTAssertFalse(context.snippetHints.contains { $0.trigger == ";tok" })
        XCTAssertEqual(context.repetitionHints, ["deployment checklist verified"])
    }

    func testAssemblerSkipsAXReadForPasswordManagersSensitiveDomainsAndSecrets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-assembler-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let ledger = RecentSecretFingerprintLedger()
        ledger.record(secret: "TouchIDVaultSecret_2026")
        let gate = ProactivePrivacyGate(appRuleStore: ruleStore, secretLedger: ledger)

        let axCalls = LockedBox(0)
        let assembler = ProactiveCompletionContextAssembler(
            axPrefixReader: { _ in
                axCalls.withValue { $0 += 1 }
                return "Should never be read from AX"
            },
            privacyGate: gate
        )

        // 1. Password manager skips AX reading and produces empty context.
        let pmContext = assembler.assemble(
            typedTail: "My vault note ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.1password.1password",
                processID: 101
            ),
            snippets: [],
            allowAXEnrichment: true
        )
        XCTAssertTrue(pmContext.effectivePrefix.isEmpty)
        XCTAssertNil(pmContext.axPrefix)
        XCTAssertEqual(axCalls.withValue { $0 }, 0)

        // 2. Sensitive banking domain skips AX reading.
        let bankContext = assembler.assemble(
            typedTail: "Transfer to savings ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.apple.Safari",
                processID: 102,
                browserURL: "https://secure.chase.com/accounts"
            ),
            snippets: [],
            allowAXEnrichment: true
        )
        XCTAssertTrue(bankContext.effectivePrefix.isEmpty)
        XCTAssertEqual(axCalls.withValue { $0 }, 0)

        // 3. Recorded Touch ID secret in typedTail skips AX reading.
        let secretTailContext = assembler.assemble(
            typedTail: "Token is TouchIDVaultSecret_2026 ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.apple.Notes",
                processID: 103
            ),
            snippets: [],
            allowAXEnrichment: true
        )
        XCTAssertTrue(secretTailContext.effectivePrefix.isEmpty)
        XCTAssertEqual(axCalls.withValue { $0 }, 0)

        // 4. Pasted secret returned by AX reader is discarded after assembly.
        let axSecretAssembler = ProactiveCompletionContextAssembler(
            axPrefixReader: { _ in
                "Pasted secret TouchIDVaultSecret_2026 in editor "
            },
            privacyGate: gate
        )
        let axSecretContext = axSecretAssembler.assemble(
            typedTail: "in editor ",
            frontmostContext: EventTapEngine.FrontmostContext(
                bundleID: "com.apple.Notes",
                processID: 104
            ),
            snippets: [],
            allowAXEnrichment: true
        )
        XCTAssertTrue(axSecretContext.effectivePrefix.isEmpty)
        XCTAssertNil(axSecretContext.axPrefix)
    }
}

final class ProactiveCompletionSchedulerAndRouterTests: XCTestCase {
    func testSchedulerCancelsPreviousTimerOnRapidTypingAndExplicitCancel() {
        let scheduledCallbacks = LockedBox<[(id: Int, cancelled: Bool, fire: @Sendable () -> Void)]>([])

        let scheduler = ProactiveCompletionScheduler(
            debounceIntervalProvider: { 0.4 },
            timerFactory: { _, fire in
                let id: Int = scheduledCallbacks.withValue { list in
                    let next = list.count
                    list.append((id: next, cancelled: false, fire: fire))
                    return next
                }
                return {
                    scheduledCallbacks.withValue { list in
                        list[id].cancelled = true
                    }
                }
            }
        )

        let firedRequests = LockedBox<[ProactiveCompletionScheduleRequest]>([])
        let context = EventTapEngine.FrontmostContext(bundleID: "com.apple.Notes", processID: 99)

        scheduler.schedule(
            typedTail: "Hello ",
            lastCharacter: " ",
            frontmostContext: context,
            onFire: { req in firedRequests.withValue { $0.append(req) } }
        )
        scheduler.schedule(
            typedTail: "Hello world ",
            lastCharacter: " ",
            frontmostContext: context,
            onFire: { req in firedRequests.withValue { $0.append(req) } }
        )

        XCTAssertEqual(scheduledCallbacks.withValue(\.count), 2)
        XCTAssertTrue(scheduledCallbacks.withValue { $0[0].cancelled })
        XCTAssertFalse(scheduledCallbacks.withValue { $0[1].cancelled })

        // Firing the stale timer must be ignored because generation moved forward.
        scheduledCallbacks.withValue { $0[0].fire }()
        XCTAssertTrue(firedRequests.withValue(\.isEmpty))

        // Firing the current timer emits once.
        scheduledCallbacks.withValue { $0[1].fire }()
        XCTAssertEqual(firedRequests.withValue { $0.map(\.typedTail) }, ["Hello world "])

        // Cancelling after scheduling prevents firing.
        scheduler.schedule(
            typedTail: "Hello world again ",
            lastCharacter: " ",
            frontmostContext: context,
            onFire: { req in firedRequests.withValue { $0.append(req) } }
        )
        scheduler.cancel(reason: .backspace)
        XCTAssertTrue(scheduledCallbacks.withValue { $0[2].cancelled })
        scheduledCallbacks.withValue { $0[2].fire }()
        XCTAssertEqual(firedRequests.withValue(\.count), 1)
    }

    func testRouterAutomaticFallbackOrderAppleEmbeddedLocal() async {
        let context = ProactiveCompletionContext(
            typedTail: "Please review ",
            effectivePrefix: "Please review ",
            bundleID: "com.apple.Notes"
        )

        // 1. Apple available -> prefers Apple Foundation Models.
        let appleAvail = ProactiveStubBackend(backendID: "apple", available: true, reply: "the attached diff.")
        let embeddedAvail = ProactiveStubBackend(backendID: "embedded", available: true, reply: "from embedded.")
        let localAvail = ProactiveStubBackend(backendID: "local", available: true, reply: "from local.")
        let router1 = AITransformRouter(
            appleBackend: appleAvail,
            embeddedBackend: embeddedAvail,
            localBackend: localAvail,
            providerModeProvider: { .appleIntelligence }
        )
        let r1 = await router1.completeProactively(context: context)
        XCTAssertEqual(r1, .success("the attached diff."))
        XCTAssertEqual(appleAvail.callCount, 1)
        XCTAssertEqual(embeddedAvail.callCount, 0)

        // 2. Apple unavailable -> falls back to EmbeddedLocalLLMBackend.
        let appleDown = ProactiveStubBackend(backendID: "apple", available: false, reply: "")
        let embedded2 = ProactiveStubBackend(backendID: "embedded", available: true, reply: "from embedded.")
        let local2 = ProactiveStubBackend(backendID: "local", available: true, reply: "from local.")
        let router2 = AITransformRouter(
            appleBackend: appleDown,
            embeddedBackend: embedded2,
            localBackend: local2,
            providerModeProvider: { .appleIntelligence }
        )
        let r2 = await router2.completeProactively(context: context)
        XCTAssertEqual(r2, .success("from embedded."))
        XCTAssertEqual(embedded2.callCount, 1)
        XCTAssertEqual(local2.callCount, 0)

        // 3. Apple + Embedded unavailable -> falls back to LocalHTTPTransformBackend.
        let embeddedDown = ProactiveStubBackend(backendID: "embedded", available: false, reply: "")
        let local3 = ProactiveStubBackend(backendID: "local", available: true, reply: "from local http.")
        let router3 = AITransformRouter(
            appleBackend: appleDown,
            embeddedBackend: embeddedDown,
            localBackend: local3,
            providerModeProvider: { .appleIntelligence }
        )
        let r3 = await router3.completeProactively(context: context)
        XCTAssertEqual(r3, .success("from local http."))
        XCTAssertEqual(local3.callCount, 1)
    }

    func testRouterSendsOnlyThePrefixAsInput() async {
        let backend = ProactiveStubBackend(backendID: "apple", available: true, reply: "the attached diff.")
        let router = AITransformRouter(
            appleBackend: backend,
            embeddedBackend: nil,
            localBackend: backend,
            providerModeProvider: { .appleIntelligence }
        )
        _ = await router.completeProactively(context: ProactiveCompletionContext(
            typedTail: "Please review ",
            effectivePrefix: "Please review ",
            bundleID: "com.apple.Notes",
            windowTitle: "Release Notes",
            repetitionHints: ["please review the pull request"]
        ))

        XCTAssertEqual(backend.lastRequest?.input, "Please review ")
        let instructions = backend.lastRequest?.instructions ?? ""
        XCTAssertTrue(instructions.hasPrefix(ProactiveCompletionContract.systemInstructions))
        XCTAssertTrue(instructions.contains("window=Release Notes"))
        XCTAssertTrue(instructions.contains("please review the pull request"))
    }

    func testRouterSingleFlightCancelsSupersededRequest() async {
        let context = ProactiveCompletionContext(
            typedTail: "Drafting update ",
            effectivePrefix: "Drafting update ",
            bundleID: "com.apple.Notes"
        )
        let slowBackend = GatedProactiveBackend()
        let router = AITransformRouter(
            appleBackend: slowBackend,
            embeddedBackend: nil,
            localBackend: slowBackend,
            providerModeProvider: { .automatic }
        )

        let firstTask = Task {
            await router.completeProactively(context: context)
        }
        await slowBackend.waitUntilRequestCount(1)

        let secondTask = Task {
            await router.completeProactively(context: context)
        }
        await slowBackend.waitUntilRequestCount(2)
        slowBackend.completeLatest(with: .success("for tomorrow's standup."))

        let firstResult = await firstTask.value
        let secondResult = await secondTask.value

        XCTAssertEqual(firstResult, .failure(.discarded))
        XCTAssertEqual(secondResult, .success("for tomorrow's standup."))
    }

    func testRouterBlocksSecretsPasswordManagersAndSensitiveDomainsWithoutCallingBackend() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-proactive-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let ledger = RecentSecretFingerprintLedger()
        ledger.record(secret: "TouchIDExpandedSecret_99")

        let localBackend = ProactiveStubBackend(backendID: "local.http", available: true, reply: "should never run.")
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            secretLedger: ledger,
            appRuleStore: ruleStore
        )

        // 1. Touch ID secret in effectivePrefix
        let touchIDResult = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "Use TouchIDExpandedSecret_99 ",
                effectivePrefix: "Use TouchIDExpandedSecret_99 ",
                bundleID: "com.apple.Notes"
            )
        )
        XCTAssertEqual(touchIDResult, .failure(.egressBlocked(.recentTouchIDSecret)))

        // 2. PEM private key header in effectivePrefix
        let pemResult = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "-----BEGIN OPENSSH PRIVATE KEY-----\n",
                effectivePrefix: "-----BEGIN OPENSSH PRIVATE KEY-----\n",
                bundleID: "com.apple.Notes"
            )
        )
        XCTAssertEqual(pemResult, .failure(.egressBlocked(.privateKey)))

        // 3. High-entropy API token in effectivePrefix
        let tokenResult = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "API_KEY=sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz123456 ",
                effectivePrefix: "API_KEY=sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz123456 ",
                bundleID: "com.apple.Notes"
            )
        )
        XCTAssertEqual(tokenResult, .failure(.egressBlocked(.highEntropyCredential)))

        // 4. Secret in windowTitle
        let windowSecretResult = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "Hello ",
                effectivePrefix: "Hello ",
                bundleID: "com.apple.Notes",
                windowTitle: "Notes - TouchIDExpandedSecret_99"
            )
        )
        XCTAssertEqual(windowSecretResult, .failure(.egressBlocked(.recentTouchIDSecret)))

        // 5. Sensitive banking and medical domains in browserURL
        for sensitiveURL in [
            "https://secure.chase.com/accounts",
            "https://portal.mychart.com/visits"
        ] {
            let domainResult = await router.completeProactively(
                context: ProactiveCompletionContext(
                    typedTail: "Please send ",
                    effectivePrefix: "Please send ",
                    bundleID: "com.apple.Safari",
                    browserURL: sensitiveURL
                )
            )
            XCTAssertEqual(domainResult, .failure(.egressBlocked(.appPolicyLocalOnly)), sensitiveURL)
        }

        // 6. Built-in password manager bundle ID
        let pmResult = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "Account recovery ",
                effectivePrefix: "Account recovery ",
                bundleID: "com.apple.passwords"
            )
        )
        XCTAssertEqual(pmResult, .failure(.egressBlocked(.appPolicyBlocked)))

        XCTAssertEqual(localBackend.callCount, 0)
    }

    func testRouterScrubsPIIBeforeLocalHTTPDispatchAndAllowsSafeProse() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-proactive-localhttp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let localHTTPBackend = ProactiveStubBackend(
            backendID: "local.http",
            available: true,
            reply: "by Friday afternoon."
        )
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localHTTPBackend,
            providerModeProvider: { .localLLM },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )

        let result = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "Please email alice@example.com the update ",
                effectivePrefix: "Please email alice@example.com the update ",
                bundleID: "com.apple.Notes"
            )
        )

        XCTAssertEqual(result, .success("by Friday afternoon."))
        XCTAssertEqual(localHTTPBackend.callCount, 1)
        let dispatchedInput = localHTTPBackend.lastRequest?.input ?? ""
        XCTAssertFalse(dispatchedInput.contains("alice@example.com"))
        XCTAssertTrue(dispatchedInput.contains("[[DT_EMAIL_1]]"))
    }

    func testRouterRejectsSimulatedModelEchoOfSecretBeforeReturning() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-proactive-echo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let ledger = RecentSecretFingerprintLedger()
        ledger.record(secret: "SimulatedEchoSecret_42")

        let leakyBackend = ProactiveStubBackend(
            backendID: "local.http",
            available: true,
            reply: "using SimulatedEchoSecret_42 right away."
        )
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: leakyBackend,
            providerModeProvider: { .localLLM },
            secretLedger: ledger,
            appRuleStore: ruleStore
        )

        let result = await router.completeProactively(
            context: ProactiveCompletionContext(
                typedTail: "Please finish the deploy ",
                effectivePrefix: "Please finish the deploy ",
                bundleID: "com.apple.Notes"
            )
        )

        XCTAssertEqual(result, .failure(.egressBlocked(.recentTouchIDSecret)))
        XCTAssertEqual(leakyBackend.callCount, 1)
    }
}

final class ProactiveCompletionTapIntegrationTests: TapEventTestCase {
    func testSeparate512CharBufferDoesNotAlter64CharRingBuffer() {
        let longText = String(repeating: "a", count: 100)
        for char in longText {
            key(String(char))
        }

        XCTAssertEqual(engine.proactiveContextBufferSnapshot.count, 100)
        let ringCount = engine.lock.withLock { engine.ringBuffer.count }
        XCTAssertEqual(ringCount, EventTapEngine.maxBufferCapacity)
    }

    func testSecureInputAndMuteClearProactiveContextBuffer() {
        for char in "Hello world " {
            key(String(char))
        }
        XCTAssertEqual(engine.proactiveContextBufferSnapshot, "Hello world ")

        engine.isSecureInputActive = true
        XCTAssertEqual(engine.proactiveContextBufferSnapshot, "")
        engine.isSecureInputActive = false

        for char in "Muted test " {
            key(String(char))
        }
        XCTAssertEqual(engine.proactiveContextBufferSnapshot, "Muted test ")

        setFrontmost(pid: 735, bundleID: "com.apple.Safari", muted: true)
        key("x")
        XCTAssertEqual(engine.proactiveContextBufferSnapshot, "")
    }

    func testKeyInterceptionActiveOnlyWhileChipVisible() {
        let state = LockedBox<(visible: Bool, actions: [EventTapEngine.ProactiveCompletionKeyAction])>(
            (visible: false, actions: [])
        )
        engine.onProactiveCompletionKey = { action in
            state.withValue { current in
                guard current.visible else { return false }
                current.actions.append(action)
                return true
            }
        }

        // Hidden chip: Tab, Option+Right, and Escape pass through untouched.
        XCTAssertNotNil(key("\t", keyCode: Int64(kVK_Tab)))
        XCTAssertNotNil(key("", keyCode: Int64(kVK_RightArrow), flags: .maskAlternate))
        XCTAssertNotNil(key("", keyCode: Int64(kVK_Escape)))
        XCTAssertTrue(state.withValue(\.actions.isEmpty))

        // Visible chip: Tab, Option+Right, and Escape are swallowed and routed.
        state.withValue { $0.visible = true }
        XCTAssertNil(key("\t", keyCode: Int64(kVK_Tab)))
        XCTAssertNil(key("", keyCode: Int64(kVK_RightArrow), flags: .maskAlternate))
        XCTAssertNil(key("", keyCode: Int64(kVK_Escape)))
        XCTAssertEqual(state.withValue(\.actions), [.acceptFull, .acceptNextWord, .dismiss])
    }

    func testSnippetTriggerCancelsProactiveCompletion() {
        let cancelReasons = LockedBox<[ProactiveCompletionCancelReason]>([])
        engine._proactiveCompletionEnabledProvider = { true }
        engine._proactiveCompletionAllowedProvider = { _ in true }
        engine.onProactiveCompletionTriggered = { _ in }
        engine.onProactiveCompletionCancelled = { reason in
            cancelReasons.withValue { $0.append(reason) }
        }

        // Typing "`slm" matches the ambiguous prefix trigger from `TapEventTestCase.setUp()`.
        for char in "`slm" {
            key(String(char))
        }

        let expectation = expectation(description: "snippetMatched cancel delivered")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)

        XCTAssertTrue(cancelReasons.withValue { $0.contains(.snippetMatched) })
        XCTAssertTrue(engine.heldCoordinator.hasHold)
    }
}

// MARK: - Test stubs

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = UnfairLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withValue<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

private final class ProactiveStubBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    private let available: Bool
    private let reply: String
    private let lock = UnfairLock()
    private var _callCount = 0

    private var _lastRequest: (input: String, instructions: String?)?

    var callCount: Int { lock.withLock { _callCount } }
    var lastRequest: (input: String, instructions: String?)? { lock.withLock { _lastRequest } }

    init(backendID: String, available: Bool, reply: String) {
        self.backendID = backendID
        self.available = available
        self.reply = reply
    }

    func availability() async -> AIModelAvailability {
        available ? .available : .unavailable(.modelNotReady)
    }

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.withLock {
            _callCount += 1
            _lastRequest = (input, customInstructions)
        }
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let text = reply
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            once.complete(.success(text))
        }
        handle.attach(task)
        return handle
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock { _callCount += 1 }
        return .success(reply)
    }
}

private final class GatedProactiveBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "stub.gated"
    private let lock = UnfairLock()
    private var continuations: [CheckedContinuation<Result<String, AITransformError>, Never>] = []
    private var requestCount = 0

    func availability() async -> AIModelAvailability { .available }

    func waitUntilRequestCount(_ expected: Int) async {
        while lock.withLock({ requestCount < expected }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func completeLatest(with result: Result<String, AITransformError>) {
        let latest: CheckedContinuation<Result<String, AITransformError>, Never>? = lock.withLock {
            continuations.popLast()
        }
        latest?.resume(returning: result)
    }

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            let result: Result<String, AITransformError> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.lock.withLock {
                        self.requestCount += 1
                        self.continuations.append(continuation)
                    }
                }
            } onCancel: {
                let pending: [CheckedContinuation<Result<String, AITransformError>, Never>] = self.lock.withLock {
                    let drained = self.continuations
                    self.continuations.removeAll()
                    return drained
                }
                for cont in pending {
                    cont.resume(returning: .failure(.discarded))
                }
            }
            once.complete(result)
        }
        handle.attach(task)
        return handle
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        .failure(.discarded)
    }
}
