import LocalAuthentication
import XCTest
@testable import BatonMobile

@MainActor
final class BiometricGateTests: XCTestCase {
    func testAvailableCompanionUsesBiometricsOrCompanion() async {
        let context = AuthenticationContextStub(companion: true)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertTrue(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthenticationWithBiometricsOrCompanion])
    }

    func testNoCompanionPreservesDevicePasscodePolicy() async {
        let context = AuthenticationContextStub(companion: false)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertTrue(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthentication])
    }

    func testCompanionCancellationDoesNotRetryAnotherPolicy() async {
        let context = AuthenticationContextStub(companion: true)
        context.accepted = false
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthenticationWithBiometricsOrCompanion])
    }

    func testExplicitPasscodeFallbackAuthenticatesDeviceOwner() async {
        let context = AuthenticationContextStub(companion: true)
        context.replies = [(false, NSError(domain: LAError.errorDomain, code: LAError.userFallback.rawValue)), (true, nil)]
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertTrue(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthenticationWithBiometricsOrCompanion, .deviceOwnerAuthentication])
    }

    func testPasscodeFallbackFailureDoesNotUnlock() async {
        let context = AuthenticationContextStub(companion: true)
        context.replies = [(false, NSError(domain: LAError.errorDomain, code: LAError.userFallback.rawValue)), (false, NSError(domain: LAError.errorDomain, code: LAError.authenticationFailed.rawValue))]
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthenticationWithBiometricsOrCompanion, .deviceOwnerAuthentication])
    }

    func testForeignDomainFallbackDoesNotRetry() async {
        let context = AuthenticationContextStub(companion: true)
        context.replies = [(false, NSError(domain: "fixture.other", code: LAError.userFallback.rawValue))]
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertEqual(context.evaluated.count, 1)
    }

    func testOrdinaryOwnerFallbackDoesNotLoop() async {
        let context = AuthenticationContextStub(companion: false)
        context.replies = [(false, NSError(domain: LAError.errorDomain, code: LAError.userFallback.rawValue))]
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertEqual(context.evaluated, [.deviceOwnerAuthentication])
    }

    func testCompanionAuthenticationFailureDoesNotRetry() async {
        let context = AuthenticationContextStub(companion: true)
        context.replies = [(false, NSError(domain: LAError.errorDomain, code: LAError.authenticationFailed.rawValue))]
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertEqual(context.evaluated.count, 1)
    }

    func testNoPasscodeRetainsExistingAccessRule() async {
        let context = AuthenticationContextStub(companion: false)
        context.ownerAvailable = false
        context.availabilityError = NSError(domain: LAError.errorDomain, code: LAError.passcodeNotSet.rawValue)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertTrue(accepted)
        XCTAssertTrue(context.evaluated.isEmpty)
    }

    func testNoninteractiveAvailabilityFailureDoesNotUnlock() async {
        let context = AuthenticationContextStub(companion: false)
        context.ownerAvailable = false
        context.availabilityError = NSError(domain: LAError.errorDomain, code: LAError.notInteractive.rawValue)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertTrue(context.evaluated.isEmpty)
    }

    func testUnknownAvailabilityFailureDoesNotUnlock() async {
        let context = AuthenticationContextStub(companion: false)
        context.ownerAvailable = false
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertTrue(context.evaluated.isEmpty)
    }

    func testForeignDomainCannotImpersonateNoPasscode() async {
        let context = AuthenticationContextStub(companion: false)
        context.ownerAvailable = false
        context.availabilityError = NSError(domain: "fixture.other", code: LAError.passcodeNotSet.rawValue)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
    }

    func testUnavailableSelectedCompanionPolicyDoesNotUnlock() async {
        let context = AuthenticationContextStub(companion: true)
        context.combinedAvailable = false
        context.availabilityError = NSError(domain: LAError.errorDomain, code: LAError.companionNotAvailable.rawValue)
        let accepted = await BiometricGate.authenticate(reason: "Fixture", context: context)
        XCTAssertFalse(accepted)
        XCTAssertTrue(context.evaluated.isEmpty)
    }

}

private final class AuthenticationContextStub: LAContext, @unchecked Sendable {
    let companion: Bool
    var ownerAvailable = true
    var combinedAvailable = true
    var availabilityError: NSError?
    var accepted = true
    var evaluated: [LAPolicy] = []
    var replies: [(Bool, NSError?)] = []

    init(companion: Bool) {
        self.companion = companion
        super.init()
    }

    override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
        let available: Bool
        switch policy {
        case .deviceOwnerAuthenticationWithCompanion: available = companion
        case .deviceOwnerAuthenticationWithBiometricsOrCompanion: available = combinedAvailable
        default: available = ownerAvailable
        }
        if !available { error?.pointee = availabilityError }
        return available
    }

    override func evaluatePolicy(_ policy: LAPolicy, localizedReason: String,
                                reply: @escaping (Bool, (any Error)?) -> Void) {
        evaluated.append(policy)
        if !replies.isEmpty {
            let result = replies.removeFirst()
            reply(result.0, result.1)
        } else {
            reply(accepted, accepted ? nil : NSError(domain: LAError.errorDomain, code: LAError.userCancel.rawValue))
        }
    }
}
