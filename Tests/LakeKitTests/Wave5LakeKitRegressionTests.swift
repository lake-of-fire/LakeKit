import Foundation
import KeychainSwift
import Puppy
import SwiftUI
import XCTest
@testable import LakeKit

final class Wave5LakeKitRegressionTests: XCTestCase {
    func testClearLogFilesPreservesDirectoryAndAllowsSubsequentWrites() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave5LakeKitLogs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logURL = tempDir.appendingPathComponent("default.log")
        let archivedURL = tempDir.appendingPathComponent("default.log.1")
        let rotation = RotationConfig(suffixExtension: .date_uuid, maxFileSize: 1024 * 1024, maxArchivedFilesCount: 1)
        let fileLogger = try FileRotationLogger("wave5.test.file", logLevel: .trace, fileURL: logURL, rotationConfig: rotation)
        fileLogger.log(.info, string: "before clear")
        try "archived".write(to: archivedURL, atomically: true, encoding: .utf8)

        try Logger.clearLogFiles(in: tempDir, fileLogger: fileLogger)

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archivedURL.path))
        let clearedContents = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(clearedContents, "")

        fileLogger.log(.info, string: "after clear")
        fileLogger.flush(logURL)
        let afterContents = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(afterContents.contains("after clear"))

        // Also handles a missing logs directory.
        try FileManager.default.removeItem(at: tempDir)
        try Logger.clearLogFiles(in: tempDir, fileLogger: fileLogger)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
    }

    @MainActor
    func testSessionResetsIsPresentingWebAuthenticationOnAllExits() async {
        let prefix = "io.manabi.tests.wave5-auth.\(UUID().uuidString)."
        let keychain = KeychainSwift(keyPrefix: prefix)
        defer {
            for key in [
                CredentialKeys.canonicalPrimary,
                CredentialKeys.canonicalSecondary,
                CredentialKeys.deprecatedCanonical,
                CredentialKeys.legacyAuthToken,
                CredentialKeys.legacyUserID,
            ] {
                keychain.delete(key)
            }
        }
        let session = Session(keychain: keychain, authenticationPresentationDelayNanoseconds: 0)

        // 1. Cancelled waiter resets flag when no decision waiters remain.
        let waiterTask = Task { @MainActor in
            try await session.requireAuthentication()
        }
        await Task.yield()
        XCTAssertTrue(session.isPresentingWebAuthentication)
        waiterTask.cancel()
        _ = try? await waiterTask.value
        XCTAssertFalse(session.isPresentingWebAuthentication)

        // 2. cancelAuthentication resets flag.
        session.isPresentingWebAuthentication = true
        session.cancelAuthentication()
        XCTAssertFalse(session.isPresentingWebAuthentication)

        // 3. authenticated resets flag.
        session.isPresentingWebAuthentication = true
        session.authenticated(authToken: "wave5-token", userID: 99)
        XCTAssertFalse(session.isPresentingWebAuthentication)

        // 4. logout (settleSignedOut) resets flag.
        session.isPresentingWebAuthentication = true
        session.logout()
        XCTAssertFalse(session.isPresentingWebAuthentication)
    }

    @MainActor
    func testLocationBarProgressHideClampsInvalidDelays() async {
        for badDelay in [-1.0, .nan, .infinity] {
            var observedDelay: UInt64?
            var completed = false
            await LocationBarProgressHide.run(after: badDelay, sleep: { observedDelay = $0 }) {
                completed = true
            }
            XCTAssertEqual(observedDelay, 0)
            XCTAssertTrue(completed)
        }
    }

    func testBoolNegatedSubscriptSetterRespectsNegatedFlag() {
        var value = false
        value[negated: false] = true
        XCTAssertTrue(value)
        value[negated: false] = false
        XCTAssertFalse(value)
        value[negated: true] = true
        XCTAssertFalse(value)
        value[negated: true] = false
        XCTAssertTrue(value)
    }

    func testColorHexadecimalExpandsThreeDigitAndRejectsInvalidStrings() {
        XCTAssertNotNil(Color(hexadecimal: "#f00"))
        XCTAssertEqual(Color(hexadecimal: "#f00"), Color(hexadecimal: "#ff0000"))
        XCTAssertEqual(Color(hexadecimal: "0f8"), Color(hexadecimal: "00ff88"))
        XCTAssertNil(Color(hexadecimal: "#12345"))
        XCTAssertNil(Color(hexadecimal: "#zzzzzz"))
        XCTAssertNil(Color(hexadecimal: "#12zz"))
        XCTAssertNil(Color(hexadecimal: "#123456789"))
        XCTAssertNil(Color(hexadecimal: ""))
    }
}
