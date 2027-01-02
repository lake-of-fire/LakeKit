import Foundation
import StoreKit
import XCTest
@testable import LakeKit

final class UKSubscriptionDisclosureTests: XCTestCase {
    private typealias Disclosure = UKSubscriptionDisclosure
    private typealias Intro = Disclosure.Intro

    private func quote(
        id: String = "monthly",
        price: Decimal = Decimal(799) / 100,
        currency: String = "GBP",
        unit: Product.SubscriptionPeriod.Unit = .month,
        value: Int = 1,
        intro: Intro? = nil,
        date: String = "2027-01-31T12:00:00Z"
    ) throws -> Disclosure {
        try Disclosure(productID: id, title: "Premium", price: price, currencyCode: currency,
                       unit: unit, value: value, intro: intro,
                       now: XCTUnwrap(ISO8601DateFormatter().date(from: date)))
    }

    func testReviewOnlyFinishesWhenTheBottomIsVisibleInALaidOutViewport() {
        func page(_ height: CGFloat, offset: CGFloat = 0, viewport: CGFloat = 600) -> SubscriptionReviewPage {
            SubscriptionReviewPage(content: CGRect(x: 0, y: -offset, width: 320, height: height),
                                   viewportHeight: viewport)
        }
        XCTAssertFalse(page(0).atEnd)
        XCTAssertFalse(page(600, viewport: 0).atEnd)
        XCTAssertTrue(page(450).atEnd)
        XCTAssertTrue(page(600).atEnd)
        XCTAssertNil(page(600).nextAnchor)
        XCTAssertFalse(page(950, offset: 300).atEnd)
        XCTAssertEqual(page(950, offset: 300).nextAnchor, 1)
        XCTAssertTrue(page(950, offset: 349.5).atEnd)
        XCTAssertTrue(page(950, offset: 360).atEnd)
    }

    func testReviewPagesOverlapWithoutSkippingLongDisclosures() throws {
        var offset: CGFloat = 0
        for expected: CGFloat in [510, 1020, 1400] {
            let page = SubscriptionReviewPage(content: CGRect(x: 0, y: -offset, width: 320, height: 2000),
                                              viewportHeight: 600)
            offset = try XCTUnwrap(page.nextAnchor) * 1400
            XCTAssertEqual(offset, expected, accuracy: 0.01)
        }
    }

    func testMonthlyPaymentAndInitialWithdrawalOnly() throws {
        let terms = try quote()
        XCTAssertEqual(terms.amountDue, "£7.99")
        XCTAssertEqual(terms.billing, "per month")
        XCTAssertNil(terms.monthlyEquivalent)
        XCTAssertEqual(terms.subscribeTitle, "Subscribe for £7.99 per month")
        XCTAssertTrue(terms.summary.contains("minimum total is £7.99"))
        XCTAssertTrue(terms.summary.contains("Every six months"))
        XCTAssertTrue(terms.summary.contains("14–30 days"))
        XCTAssertTrue(terms.summary.contains("24 hours"))
        XCTAssertTrue(terms.summary.contains("from the day you subscribe until the end of the 14th day after that"))
        XCTAssertTrue(terms.summary.contains("Withdraw Transaction"))
        XCTAssertFalse(terms.summary.contains("annual renewal"))
        XCTAssertFalse(terms.summary.contains("first full-price"))
    }

    func testAnnualPlansKeepBilledTotalAndShowRoundedEquivalent() throws {
        for (pence, annual, monthly) in [(3999, "£39.99", "£3.33"), (1499, "£14.99", "£1.25")] {
            let terms = try quote(id: "annual", price: Decimal(pence) / 100, unit: .year)
            XCTAssertEqual(terms.amountDue, annual)
            XCTAssertEqual(terms.billing, "per year")
            XCTAssertEqual(terms.monthlyEquivalent, "About \(monthly) a month")
            XCTAssertEqual(terms.subscribeTitle, "Subscribe for \(annual) per year")
            XCTAssertTrue(terms.summary.contains("30–40 days and 5–10 days"))
            XCTAssertTrue(terms.summary.contains("14 days after each annual renewal"))
            XCTAssertTrue(terms.summary.contains("minimum total is \(annual)"))
            for section in terms.sections {
                XCTAssertTrue(terms.summary.contains(section.heading + "\n" + section.text))
            }
        }
    }

    func testMonthlyDiscountUsesCalendarMonthAndFirstHigherPrice() throws {
        let offer = Intro(mode: .payAsYouGo, price: Decimal(699) / 100, unit: .month, value: 1, count: 1)
        let terms = try quote(intro: offer)
        XCTAssertEqual(terms.amountDue, "£6.99")
        XCTAssertEqual(terms.billing, "for the first month")
        XCTAssertNil(terms.monthlyEquivalent)
        XCTAssertTrue(terms.summary.contains("£7.99 per month"))
        XCTAssertTrue(terms.summary.contains("28 February 2027"))
        XCTAssertTrue(terms.summary.contains("27 February 2027"))
        XCTAssertTrue(terms.summary.contains("20–30 days"))
        XCTAssertTrue(terms.summary.contains("14–30 days"))
        XCTAssertFalse(terms.summary.contains("free trial"))
        XCTAssertNotEqual(terms, try quote())
        XCTAssertNotEqual(terms, try quote(intro: offer, date: "2027-02-01T12:00:00Z"))
    }

    func testStudentReferralUsesBothAnnualRatesAndLeapYearCalendar() throws {
        let offer = Intro(mode: .payAsYouGo, price: Decimal(999) / 100, unit: .year, value: 1, count: 1)
        let terms = try quote(id: "student", price: Decimal(1299) / 100, unit: .year,
                              intro: offer, date: "2028-02-29T12:00:00Z")
        XCTAssertEqual(terms.monthlyEquivalent, "About £0.83 a month")
        XCTAssertTrue(terms.summary.contains("£12.99 per year (about £1.08 a month)"))
        XCTAssertTrue(terms.summary.contains("28 February 2029"))
        XCTAssertTrue(terms.summary.contains("minimum total is £9.99"))
        XCTAssertTrue(terms.summary.contains("20–30 days"))
        XCTAssertTrue(terms.summary.contains("30–40 days and 5–10 days"))
    }

    func testTrialStatesFuturePaymentAndUsesUKDateEvenWhenUTCDayDiffers() throws {
        let offer = Intro(mode: .freeTrial, price: 0, unit: .week, value: 1, count: 1)
        let terms = try quote(intro: offer, date: "2027-06-01T23:30:00Z")
        XCTAssertEqual(terms.amountDue, "£0.00")
        XCTAssertEqual(terms.subscribeTitle, "Start free trial, then £7.99 per month")
        XCTAssertTrue(terms.summary.contains("9 June 2027"))
        XCTAssertTrue(terms.summary.contains("1–2 days"))
        XCTAssertTrue(terms.summary.contains("minimum total is £0.00"))
    }

    func testConfirmationDetectsChangedIdentityAndPrice() throws {
        let terms = try quote()
        XCTAssertEqual(terms, try quote())
        XCTAssertNotEqual(terms, try quote(id: "other"))
        XCTAssertNotEqual(terms, try quote(price: 8))
    }

    func testTrialDatesDependOnTheConfirmationDayInLondon() throws {
        let trial = Intro(mode: .freeTrial, price: 0, unit: .week, value: 1, count: 1)
        let before = try quote(intro: trial, date: "2027-03-28T22:59:59Z")
        let after = try quote(intro: trial, date: "2027-03-28T23:00:00Z")
        XCTAssertTrue(before.summary.contains("lasts 1 week from Apple confirmation"))
        XCTAssertTrue(before.summary.contains("If you subscribe on 28 March 2027, it ends on 4 April 2027"))
        XCTAssertTrue(after.summary.contains("If you subscribe on 29 March 2027, it ends on 5 April 2027"))
        XCTAssertNotEqual(before, after)
    }

    func testChargeDateUsesCalendarDayAcrossLondonDSTBoundaries() throws {
        let offer = Intro(mode: .payAsYouGo, price: Decimal(699) / 100, unit: .month, value: 1, count: 1)
        // Spring-forward: 2027-02-28 23:30 GMT + 1 month = 2027-03-29 00:30 BST (charge date must be 28 March, not 27 March)
        let spring = try quote(intro: offer, date: "2027-02-28T23:30:00Z")
        XCTAssertTrue(spring.summary.contains("29 March 2027"), spring.summary)
        XCTAssertTrue(spring.summary.contains("28 March 2027"), spring.summary)
        XCTAssertFalse(spring.summary.contains("27 March 2027"), spring.summary)

        // Fall-back: 2027-09-30 22:30 BST + 1 month = 2027-10-30 22:30 GMT; test 1-week trial ending 2027-10-31 23:30 GMT
        let trial = Intro(mode: .freeTrial, price: 0, unit: .week, value: 1, count: 1)
        let fallBack = try quote(intro: trial, date: "2027-10-24T23:30:00Z")
        XCTAssertTrue(fallBack.summary.contains("31 October 2027"), fallBack.summary)
        XCTAssertTrue(fallBack.summary.contains("30 October 2027"), fallBack.summary)
    }

    func testUnsupportedTermsDoNotFallBackToAStandardPrice() {
        XCTAssertThrowsError(try quote(currency: "USD"))
        XCTAssertThrowsError(try quote(price: 0))
        XCTAssertThrowsError(try quote(unit: .week))
        XCTAssertThrowsError(try quote(value: 3))
        for offer in [
            Intro(mode: .freeTrial, price: 0, unit: .week, value: 2, count: 1),
            Intro(mode: .payAsYouGo, price: 5, unit: .month, value: 1, count: 3),
            Intro(mode: .payAsYouGo, price: 5, unit: .year, value: 1, count: 1),
            Intro(mode: .payUpFront, price: 5, unit: .month, value: 1, count: 1)
        ] {
            XCTAssertThrowsError(try quote(intro: offer))
        }
    }
}
