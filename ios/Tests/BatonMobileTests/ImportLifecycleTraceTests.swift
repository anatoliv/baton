import XCTest
@testable import BatonMobile

@MainActor
final class ImportLifecycleTraceTests: XCTestCase {
    func testShareStageTraceContainsOnlyStateBits() {
        let entry = ImportLifecycleTrace.Entry(event: .sharePresenterUpdated, generation: -1,
            flags: [.pending, .active, .sourcePending, .windowAttached])
        XCTAssertEqual(entry.line, "import-lifecycle event=sharePresenterUpdated generation=-1 flags=771")
        XCTAssertFalse(ImportLifecycleTrace.internalFlagEnabled(nil))
        XCTAssertFalse(ImportLifecycleTrace.isEnabled)
    }

    func testInternalArchiveMarkerFailsClosed() {
        XCTAssertTrue(ImportLifecycleTrace.internalFlagEnabled("YES"))
        XCTAssertTrue(ImportLifecycleTrace.internalFlagEnabled("yes"))
        for value in [nil, "NO", "1", "true", "unexpected"] as [String?] {
            XCTAssertFalse(ImportLifecycleTrace.internalFlagEnabled(value))
        }
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "BatonImportDiagnostics") as? String, "NO")
        XCTAssertFalse(ImportLifecycleTrace.isEnabled, "ordinary hosted tests have neither internal marker nor DEBUG request")
    }

    func testReconciliationRecordsStateWithoutTheSensitiveURL() throws {
        let secret = try XCTUnwrap(URL(string: "https://private.example/owner-document?token=secret#key"))
        let situation = ImportPresentation.Situation(pending: secret, isActive: true, waitsForGate: false,
                                                      otherPresentationUp: false, now: .now)
        let before = ImportPresentation()
        var after = before
        let step = after.step(situation)
        let entry = ImportLifecycleTrace.reconciliation(step, generation: 7, situation: situation,
                                                       before: before, after: after)
        XCTAssertEqual(entry.event, .reconcileShow)
        XCTAssertEqual(entry.flags, [.pending, .active, .shown])
        XCTAssertEqual(entry.line, "import-lifecycle event=reconcileShow generation=7 flags=19")
        for sensitive in ["private.example", "owner-document", "token", "secret", "key", "https"] {
            XCTAssertFalse(entry.line.contains(sensitive))
        }
    }

    func testLostPresentationCanBeDistinguishedFromAnAppearedScreen() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/article"))
        var presentation = ImportPresentation()
        let start = Date()
        _ = presentation.step(.init(pending: url, isActive: true, waitsForGate: false,
                                    otherPresentationUp: false, now: start))
        let before = presentation
        let away = ImportPresentation.Situation(pending: url, isActive: false, waitsForGate: false,
                                                otherPresentationUp: true, now: start.addingTimeInterval(0.1))
        let step = presentation.step(away)
        let entry = ImportLifecycleTrace.reconciliation(step, generation: 1, situation: away,
                                                       before: before, after: presentation)
        XCTAssertEqual(entry.event, .reconcileWait)
        XCTAssertEqual(entry.flags, [.pending, .otherPresentation, .previouslyShown])
        XCTAssertFalse(entry.flags.contains(.shown))
        XCTAssertFalse(entry.flags.contains(.appeared))
        XCTAssertFalse(entry.flags.contains(.previouslyAppeared))
    }
}
