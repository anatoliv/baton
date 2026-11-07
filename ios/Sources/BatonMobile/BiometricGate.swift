import LocalAuthentication

/// Face ID / Touch ID in front of the few things worth protecting.
///
/// Keep the phone's passcode fallback and support secure owner authentication on a paired
/// companion during iPhone Mirroring (Apple TN3210).
///
/// A phone without a passcode retains access. Other availability failures and cancelled
/// authentication must leave secrets locked. The DEBUG environment bypass is test-only.
///
/// Deliberately **not** an app-wide lock. KeepFloat locks its whole shell because it holds
/// invoices; Baton is a music player, and prompting every time someone returns to skip a
/// track would be the most annoying feature in the app. This guards secrets, nothing else.
@MainActor
enum BiometricGate {
    /// Environment key that satisfies the gate in DEBUG builds, for UI tests and simulator
    /// runs. Never compiled into release.
    ///
    /// Was a bare `-uitestBypassBiometrics` launch argument. An internal task:
    /// `XCUIApplication.launchArguments` drops a whole `-key value` group about one launch in
    /// four, so every UI test now sets this through `app.launchEnvironment` instead, read here
    /// via `ProcessInfo.processInfo.environment`.
    static let bypassArgument = "uitestBypassBiometrics"

    /// Prefer the companion-capable policy only when a paired companion can authenticate.
    /// Preserve device-passcode authentication when the owner explicitly selects it.
    /// Cancellation and other failures never retry another policy or grant access.
    static func authenticate(reason: String, context: LAContext = LAContext()) async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment[bypassArgument] != nil { return true }
        #endif

        context.localizedFallbackTitle = "Use Passcode"

        let policy = authenticationPolicy(context)
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            // Only this exact condition establishes that the phone has no passcode.
            return policy == .deviceOwnerAuthentication
                && error?.domain == LAError.errorDomain
                && error?.code == LAError.passcodeNotSet.rawValue
        }
        let result = await evaluate(policy, reason: reason, context: context)
        guard !result.accepted,
              policy == .deviceOwnerAuthenticationWithBiometricsOrCompanion,
              result.error?.domain == LAError.errorDomain,
              result.error?.code == LAError.userFallback.rawValue else {
            return result.accepted
        }
        // This is the owner's explicit "Use Passcode" request, not an automatic retry
        // after cancellation or a framework failure. The second challenge must succeed.
        return await evaluate(.deviceOwnerAuthentication, reason: reason, context: context).accepted
    }

    private static func evaluate(_ policy: LAPolicy, reason: String, context: LAContext) async
        -> (accepted: Bool, error: NSError?) {
        await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { ok, error in
                continuation.resume(returning: (ok, error as NSError?))
            }
        }
    }

    private static func authenticationPolicy(_ context: LAContext) -> LAPolicy {
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithCompanion, error: nil) {
            return .deviceOwnerAuthenticationWithBiometricsOrCompanion
        }
        return .deviceOwnerAuthentication
    }

    /// Whether the device can actually challenge — drives whether a screen bothers to show
    /// "protected by Face ID" affordances.
    static var isAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(authenticationPolicy(context), error: nil)
    }
}
