import Foundation
import StoreKit
import XCTest
@testable import LakeKit

@MainActor
final class SubscriptionCheckoutTests: XCTestCase {
    private final class Input {
        var region: String? = "GBR"
        var quotedProductID = "premium"
        var price: Decimal = 8
        var quotes = 0
        var purchases = 0
        var errors = [String]()
    }

    private func request(_ checkout: SubscriptionCheckout, _ input: Input) {
        checkout.begin(productID: "premium", terms: "Full terms", storefront: { input.region }, quote: {
            input.quotes += 1
            let disclosure = try UKSubscriptionDisclosure(
                productID: input.quotedProductID, title: "Premium", price: input.price, currencyCode: "GBP",
                unit: .month, value: 1, intro: nil, now: Date()
            )
            return .init(disclosure: disclosure) { input.purchases += 1 }
        }, otherStorefront: { region in
            XCTAssertEqual(region, input.region)
            input.purchases += 1
        }, failure: { input.errors.append($0) })
    }

    func testOnlyUKReviewsAndUnresolvedRegionCanRetry() async {
        for region in ["USA", "JPN", "FRA", "IRL"] {
            let checkout = SubscriptionCheckout()
            let input = Input()
            input.region = region
            request(checkout, input)
            await checkout.validation?.value
            XCTAssertNil(checkout.review)
            XCTAssertEqual(input.quotes, 0)
            XCTAssertEqual(input.purchases, 1)
        }
        let checkout = SubscriptionCheckout()
        let input = Input()
        input.region = nil
        request(checkout, input)
        await checkout.validation?.value
        XCTAssertEqual(input.purchases, 0)
        XCTAssertEqual(input.errors.count, 1)
        input.region = "GBR"
        request(checkout, input)
        await checkout.validation?.value
        XCTAssertNotNil(checkout.review)
        XCTAssertEqual(input.purchases, 0)
    }

    func testDirectHandoffIsScopedToRegionAndDismissedPaywall() async throws {
        let checkout = SubscriptionCheckout()
        let input = Input()
        input.region = "JPN"
        request(checkout, input)
        await checkout.validation?.value
        let old = try XCTUnwrap(checkout.submission)
        XCTAssertTrue(old.matches(productID: "premium", currentRegion: "JPN"))
        XCTAssertFalse(old.matches(productID: "student", currentRegion: "JPN"))
        XCTAssertFalse(old.matches(productID: "premium", currentRegion: "GBR"))
        XCTAssertFalse(old.matches(productID: "premium", currentRegion: nil))
        request(checkout, input)
        XCTAssertEqual(input.purchases, 1)

        checkout.cancel()
        XCTAssertNil(checkout.submission)
        input.region = "GBR"
        request(checkout, input)
        await checkout.validation?.value
        let review = try XCTUnwrap(checkout.review)
        checkout.confirm(review.id)
        await checkout.validation?.value
        let current = try XCTUnwrap(checkout.submission)
        checkout.finish(old)
        XCTAssertEqual(checkout.submission?.id, current.id)
        XCTAssertEqual(checkout.review?.id, review.id)
        XCTAssertTrue(current.matches(productID: "premium", currentRegion: "GBR"))
        XCTAssertFalse(current.matches(productID: "student", currentRegion: "GBR"))
        XCTAssertFalse(current.matches(productID: "premium", currentRegion: "JPN"))
        checkout.finish(current)
        XCTAssertNil(checkout.review)
        XCTAssertNil(checkout.submission)
    }

    func testPaywallReappearingAfterReviewDoesNotResetPendingPurchase() async {
        var impression = PaywallImpression()
        XCTAssertTrue(impression.beginPresentation())
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .checking))
        XCTAssertTrue(impression.shouldReport(isPresented: true, entitlement: .inactive))
        XCTAssertFalse(impression.beginPresentation())
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .inactive))
    }

    func testPriceChangeRequiresNewConfirmationAndRejectsDuplicateAndStaleTaps() async throws {
        let checkout = SubscriptionCheckout()
        let input = Input()
        request(checkout, input)
        request(checkout, input)
        await checkout.validation?.value
        let first = try XCTUnwrap(checkout.review)
        XCTAssertEqual(input.quotes, 1)
        XCTAssertFalse(first.changed)
        input.price = 10
        checkout.confirm(first.id)
        await checkout.validation?.value
        let updated = try XCTUnwrap(checkout.review)
        XCTAssertTrue(updated.changed)
        XCTAssertNotEqual(first.id, updated.id)
        XCTAssertEqual(updated.disclosure.amountDue, "£10.00")
        XCTAssertEqual(input.purchases, 0)
        checkout.confirm(first.id)
        XCTAssertFalse(checkout.checking)
        checkout.confirm(updated.id)
        checkout.confirm(updated.id)
        await checkout.validation?.value
        checkout.confirm(updated.id)
        XCTAssertEqual(input.purchases, 1)
        XCTAssertEqual(input.quotes, 3)
    }

    func testCancelAndStorefrontChangeCannotSubmitOldReview() async throws {
        let checkout = SubscriptionCheckout()
        let input = Input()
        request(checkout, input)
        await checkout.validation?.value
        let first = try XCTUnwrap(checkout.review)
        checkout.confirm(first.id)
        let obsolete = checkout.validation
        checkout.cancel()
        request(checkout, input)
        await obsolete?.value
        await checkout.validation?.value
        let next = try XCTUnwrap(checkout.review)
        XCTAssertNotEqual(first.id, next.id)
        input.region = "USA"
        checkout.confirm(next.id)
        await checkout.validation?.value
        XCTAssertEqual(input.purchases, 0)
        XCTAssertEqual(input.errors.count, 1)
        XCTAssertNil(checkout.review)
    }

    func testStorefrontChangeDuringQuoteInvalidatesItBeforeDisplay() async {
        let checkout = SubscriptionCheckout()
        let input = Input()
        checkout.begin(productID: "annual", terms: "Terms", storefront: { input.region }, quote: {
            input.region = "JPN"
            let disclosure = try UKSubscriptionDisclosure(
                productID: "annual", title: "Premium", price: 40, currencyCode: "GBP",
                unit: .year, value: 1, intro: nil, now: Date()
            )
            return .init(disclosure: disclosure) { XCTFail("Stale quote was used") }
        }, otherStorefront: { _ in XCTFail("Storefront change should require a fresh selection") },
           failure: { input.errors.append($0) })
        await checkout.validation?.value
        XCTAssertNil(checkout.review)
        XCTAssertEqual(input.errors.count, 1)
    }

    func testWrongProductCannotReplaceAnApprovedOffer() async throws {
        let checkout = SubscriptionCheckout()
        let input = Input()
        request(checkout, input)
        await checkout.validation?.value
        let review = try XCTUnwrap(checkout.review)
        input.quotedProductID = "other"
        checkout.confirm(review.id)
        await checkout.validation?.value
        XCTAssertNil(checkout.review)
        XCTAssertNil(checkout.submission)
        XCTAssertEqual(input.errors.count, 1)
        XCTAssertEqual(input.purchases, 0)
    }

    func testAnotherWindowCanDismissItsReviewDuringSubmission() async throws {
        let first = SubscriptionCheckout()
        let second = SubscriptionCheckout()
        let input = Input()
        request(first, input)
        request(second, input)
        await first.validation?.value
        await second.validation?.value
        let review = try XCTUnwrap(first.review)
        first.confirm(review.id)
        await first.validation?.value
        XCTAssertNotNil(first.submission)
        XCTAssertNil(second.submission)
        XCTAssertNotNil(second.review)
        second.cancel()
        XCTAssertNil(second.review)
        XCTAssertEqual(first.submission?.review?.id, review.id)
        XCTAssertEqual(input.purchases, 1)
    }

    func testQuoteFailureDoesNotSubmit() async {
        let checkout = SubscriptionCheckout()
        let input = Input()
        input.price = 0
        request(checkout, input)
        await checkout.validation?.value
        XCTAssertNil(checkout.review)
        XCTAssertFalse(checkout.checking)
        XCTAssertEqual(input.purchases, 0)
        XCTAssertEqual(input.errors.count, 1)
    }

    func testSavedTermsPreserveEachCopyIndependentlyOfCurrentPrice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try SubscriptionTermsArchive.save("Your offer £7.99\nFull terms", directory: directory)
        try SubscriptionTermsArchive.save("Your offer £8.99\nNew terms", directory: directory)
        let copies = SubscriptionTermsArchive.load(directory: directory)
        XCTAssertEqual(Set(copies.map(\.text)), ["Your offer £7.99\nFull terms", "Your offer £8.99\nNew terms"])
        XCTAssertEqual(Set(copies.map(\.id)).count, 2)
    }
}
