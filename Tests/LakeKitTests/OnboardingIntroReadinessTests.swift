import Foundation
import XCTest
@testable import LakeKit

final class OnboardingIntroReadinessTests: XCTestCase {
    private typealias Selection = OnboardingIntroReadinessGate.Selection

    func testWrongNotificationOrSenderDoesNotReleaseCurrentIntro() throws {
        let intro = Selection(presentationID: UUID(), cardID: "video-welcome")
        var gate = OnboardingIntroReadinessGate()
        gate.updateSelection(intro)
        let attempt = try XCTUnwrap(gate.attempt(for: intro))

        let wrongNotifications = [
            Notification(name: .init("UnrelatedNotification"), object: attempt.notificationID),
            readyNotification(from: nil),
            readyNotification(from: UUID()),
            readyNotification(from: attempt.notificationID.uuidString),
            readyNotification(from: intro.presentationID),
        ]
        for notification in wrongNotifications {
            XCTAssertFalse(gate.receive(notification, for: intro))
        }
        XCTAssertFalse(gate.isReleased)
        XCTAssertTrue(gate.receive(readyNotification(from: attempt.notificationID), for: intro))
        XCTAssertTrue(gate.isReleased)
    }

    func testUnchangedSelectionRetainsAttemptAndOnlyReleasesOnce() throws {
        let intro = Selection(presentationID: UUID(), cardID: "video-welcome")
        var gate = OnboardingIntroReadinessGate()
        gate.updateSelection(intro)
        let attempt = try XCTUnwrap(gate.attempt(for: intro))
        let notification = readyNotification(from: attempt.notificationID)

        XCTAssertFalse(gate.receive(notification, for: nil))
        XCTAssertTrue(gate.receive(notification, for: intro))
        gate.updateSelection(intro)
        XCTAssertEqual(gate.attempt(for: intro), attempt)
        XCTAssertTrue(gate.isReleased)
        XCTAssertFalse(gate.receive(notification, for: intro))
    }

    func testRetiredCardCannotReleaseAnotherIntroInTheSamePresentation() throws {
        let presentation = UUID()
        let original = Selection(presentationID: presentation, cardID: "video-welcome")
        let replacement = Selection(presentationID: presentation, cardID: "video-reading")
        var gate = OnboardingIntroReadinessGate()
        gate.updateSelection(original)
        let originalAttempt = try XCTUnwrap(gate.attempt(for: original))
        let retiredNotification = readyNotification(from: originalAttempt.notificationID)

        // The card can change before its selection observer updates the attempt.
        XCTAssertNil(gate.attempt(for: replacement))
        XCTAssertFalse(gate.receive(retiredNotification, for: replacement))
        gate.updateSelection(replacement)
        let currentAttempt = try XCTUnwrap(gate.attempt(for: replacement))
        XCTAssertFalse(gate.receive(retiredNotification, for: replacement))
        XCTAssertTrue(gate.receive(readyNotification(from: currentAttempt.notificationID), for: replacement))
    }

    func testReturningToTheSameIntroRequiresReadinessFromItsNewMount() throws {
        let intro = Selection(presentationID: UUID(), cardID: "video-welcome")
        var gate = OnboardingIntroReadinessGate()
        gate.updateSelection(intro)
        let original = try XCTUnwrap(gate.attempt(for: intro))
        let retiredNotification = readyNotification(from: original.notificationID)
        XCTAssertTrue(gate.receive(retiredNotification, for: intro))

        gate.updateSelection(nil)
        XCTAssertNil(gate.attempt(for: intro))
        XCTAssertFalse(gate.isReleased)

        gate.updateSelection(intro)
        let remounted = try XCTUnwrap(gate.attempt(for: intro))
        XCTAssertNotEqual(remounted.notificationID, original.notificationID)
        XCTAssertFalse(gate.receive(retiredNotification, for: intro))
        XCTAssertTrue(gate.receive(readyNotification(from: remounted.notificationID), for: intro))
    }

    func testReadinessFromOldPresentationCannotReleaseReplacement() throws {
        let original = Selection(presentationID: UUID(), cardID: "video-welcome")
        let replacement = Selection(presentationID: UUID(), cardID: original.cardID)
        var gate = OnboardingIntroReadinessGate()
        gate.updateSelection(original)
        let originalAttempt = try XCTUnwrap(gate.attempt(for: original))
        let retiredNotification = readyNotification(from: originalAttempt.notificationID)
        XCTAssertTrue(gate.receive(retiredNotification, for: original))

        gate.updateSelection(replacement)
        let currentAttempt = try XCTUnwrap(gate.attempt(for: replacement))
        XCTAssertFalse(gate.isReleased)
        XCTAssertFalse(gate.receive(retiredNotification, for: replacement))
        XCTAssertTrue(gate.receive(readyNotification(from: currentAttempt.notificationID), for: replacement))
    }

    private func readyNotification(from sender: Any?) -> Notification {
        Notification(name: OnboardingIntroReadinessNotification.name, object: sender)
    }
}
