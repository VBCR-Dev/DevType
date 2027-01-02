import Foundation

/// Unified, strictly in-RAM privacy gate shared across proactive completion assembly,
/// proactive completion routing/output validation, and writing-style memory capture.
///
/// Evaluates `AppRuleStore` policies (including built-in password manager blocks and
/// sensitive banking/medical browser domains), `RecentSecretFingerprintLedger`, and
/// `PreEgressPrivacyGuard` hard-block secret detectors without logging any plaintext.
public struct ProactivePrivacyGate: @unchecked Sendable {
    public enum Decision: Equatable, Sendable {
        case allowed
        case blocked(AIEgressBlockReason)

        public var isAllowed: Bool {
            if case .allowed = self { return true }
            return false
        }

        public var blockReason: AIEgressBlockReason? {
            if case .blocked(let reason) = self { return reason }
            return nil
        }
    }

    public let appRuleStore: AppRuleStore
    public let secretLedger: RecentSecretFingerprintLedger

    public init(
        appRuleStore: AppRuleStore = .shared,
        secretLedger: RecentSecretFingerprintLedger = .shared
    ) {
        self.appRuleStore = appRuleStore
        self.secretLedger = secretLedger
    }

    /// Extracts a normalized lowercase host from a browser page URL or address-bar string.
    public static func pageHost(from browserURL: String?) -> String? {
        AISourcePageHostResolver.host(ofPage: browserURL)
    }

    /// Evaluates app and browser-domain policies for proactive (ambient) completion.
    ///
    /// - Returns `.blocked(.appPolicyBlocked)` when the resolved egress policy is `.blockAI`
    ///   (including built-in password managers unless explicitly overridden by a user rule).
    /// - Returns `.blocked(.appPolicyLocalOnly)` when a parsed browser host matches a built-in
    ///   sensitive banking/medical domain and no explicit user override allows cloud egress.
    public func evaluateProactiveAppAndDomain(
        bundleID: String?,
        browserURL: String? = nil,
        pageHost explicitPageHost: String? = nil
    ) -> Decision {
        let resolvedHost = explicitPageHost ?? Self.pageHost(from: browserURL)
        let policy = appRuleStore.resolvedAIEgressPolicy(for: bundleID, pageHost: resolvedHost)
        if policy == .blockAI {
            return .blocked(.appPolicyBlocked)
        }
        if policy == .localOnly,
           let resolvedHost,
           AppRuleStore.isSensitiveDomain(resolvedHost) {
            return .blocked(.appPolicyLocalOnly)
        }
        return .allowed
    }

    /// Evaluates one or more text surfaces against `RecentSecretFingerprintLedger` and
    /// `PreEgressPrivacyGuard` hard-block secret detectors (`containsPrivateKeyHeader`,
    /// `containsHighEntropyCredential`).
    public func evaluateText(_ surfaces: [String?]) -> Decision {
        let nonEmpty = surfaces.compactMap { surface -> String? in
            guard let surface, !surface.isEmpty else { return nil }
            return surface
        }
        for surface in nonEmpty where secretLedger.containsRecordedSecret(in: surface) {
            return .blocked(.recentTouchIDSecret)
        }
        for surface in nonEmpty where PreEgressPrivacyGuard.containsPrivateKeyHeader(in: surface) {
            return .blocked(.privateKey)
        }
        for surface in nonEmpty where PreEgressPrivacyGuard.containsHighEntropyCredential(in: surface) {
            return .blocked(.highEntropyCredential)
        }
        return .allowed
    }

    /// Convenience overload for checking a single text surface for secrets.
    public func evaluateText(_ text: String) -> Decision {
        evaluateText([text])
    }

    /// Evaluates app policy, parsed browser host, and proactive completion text surfaces
    /// (`effectivePrefix`, `windowTitle`, `browserURL`, and optional additional surfaces).
    public func evaluateProactiveContext(
        bundleID: String?,
        browserURL: String?,
        windowTitle: String?,
        effectivePrefix: String,
        additionalSurfaces: [String] = [],
        pageHost explicitPageHost: String? = nil
    ) -> Decision {
        let appDecision = evaluateProactiveAppAndDomain(
            bundleID: bundleID,
            browserURL: browserURL,
            pageHost: explicitPageHost
        )
        guard appDecision.isAllowed else {
            return appDecision
        }
        var surfaces: [String?] = [effectivePrefix, windowTitle, browserURL]
        surfaces.append(contentsOf: additionalSurfaces)
        return evaluateText(surfaces)
    }

    /// Evaluates whether writing-style memory may capture from `bundleID` and optional text surfaces.
    /// Blocks muted/paused style policies, `.blockAI` apps, built-in password managers, recorded
    /// Touch ID secrets, private keys, and high-entropy credentials.
    public func evaluateStyleCapture(
        bundleID: String?,
        text surfaces: [String?] = []
    ) -> Decision {
        if let bundleID, !bundleID.isEmpty {
            let stylePolicy = appRuleStore.styleLearningPolicy(for: bundleID)
            if stylePolicy == .mute || stylePolicy == .pause {
                return .blocked(.appPolicyBlocked)
            }
            if appRuleStore.resolvedAIEgressPolicy(for: bundleID) == .blockAI {
                return .blocked(.appPolicyBlocked)
            }
        }
        return evaluateText(surfaces)
    }
}
