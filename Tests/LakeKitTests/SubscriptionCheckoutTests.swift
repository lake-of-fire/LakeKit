import Foundation
import StoreKit
import XCTest
@testable import LakeKit

@MainActor
final class SubscriptionCheckoutTests: XCTestCase {
    private final class Input {
        var region: String? = "GBR"
        var price: Decimal = 8
        var quotes = 0
        var purchases = 0
        var errors = [String]()
    }

    private func request(_ checkout: SubscriptionCheckout, _ input: Input) {
        checkout.begin(terms: "Full terms", storefront: { input.region }, quote: {
            input.quotes += 1
            let disclosure = try UKSubscriptionDisclosure(
                productID: "premium", title: "Premium", price: input.price, currencyCode: "GBP",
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
        checkout.begin(terms: "Terms", storefront: { input.region }, quote: {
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
