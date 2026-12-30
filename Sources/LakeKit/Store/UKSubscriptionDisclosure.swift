import Foundation
import StoreKit

/// A snapshot of the exact terms shown before handing a UK subscription to StoreKit.
/// Compare a fresh snapshot on confirmation, including any change in offer eligibility.
struct UKSubscriptionDisclosure: Equatable, Sendable {
    struct Section: Equatable, Sendable {
        let heading: String
        let text: String
    }

    struct Intro: Equatable, Sendable {
        let mode: Product.SubscriptionOffer.PaymentMode
        let price: Decimal
        let unit: Product.SubscriptionPeriod.Unit
        let value: Int
        let count: Int
    }

    enum DisclosureError: Error {
        case unsupportedProduct
        case unsupportedOffer
    }

    let productID: String
    let title: String
    let amountDue: String
    let billing: String
    let monthlyEquivalent: String?
    let sections: [Section]
    let subscribeTitle: String

    // Retain the unrounded values for equality even when the display strings round identically.
    private let price: Decimal
    private let intro: Intro?

    var summary: String {
        let header = [title, "\(amountDue) \(billing)", monthlyEquivalent].compactMap { $0 }.joined(separator: "\n")
        return ([header] + sections.map { "\($0.heading)\n\($0.text)" }).joined(separator: "\n\n")
    }

    static func load(product: Product) async throws -> Self {
        guard product.type == .autoRenewable, let info = product.subscription else {
            throw DisclosureError.unsupportedProduct
        }
        // StoreKit applies an eligible introductory offer automatically. Promotional
        // offers require an explicit purchase option, which this checkout never supplies.
        var intro: Intro?
        if let offer = info.introductoryOffer, await info.isEligibleForIntroOffer {
            intro = Intro(mode: offer.paymentMode, price: offer.price, unit: offer.period.unit,
                          value: offer.period.value, count: offer.periodCount)
        }
        return try Self(productID: product.id, title: product.displayName, price: product.price,
                        currencyCode: product.priceFormatStyle.currencyCode,
                        unit: info.subscriptionPeriod.unit, value: info.subscriptionPeriod.value,
                        intro: intro, now: Date())
    }

    init(productID: String, title: String, price: Decimal, currencyCode: String,
         unit: Product.SubscriptionPeriod.Unit, value: Int, intro: Intro?, now: Date) throws {
        guard currencyCode == "GBP", price > 0, value == 1, unit == .month || unit == .year else {
            throw DisclosureError.unsupportedProduct
        }
        self.productID = productID
        self.title = title
        self.price = price
        self.intro = intro

        let annual = unit == .year
        let period = annual ? "year" : "month"
        let recurring = "\(Self.pounds(price)) per \(period)"
        let trial = intro?.mode == .freeTrial
        let initial = intro?.price ?? price
        amountDue = Self.pounds(initial)
        monthlyEquivalent = annual && !trial ? "About \(Self.pounds(initial / 12)) a month" : nil

        var renewal: String
        var reminders = annual
            ? "Apple sends annual renewal reminders 30–40 days and 5–10 days before the cancellation deadline."
            : "Every six months, Apple sends a reminder 14–30 days before the cancellation deadline."
        if let intro {
            let timing = try Self.timing(for: intro, regularUnit: unit, regularPrice: price, now: now)
            billing = trial ? "during your free trial" : "for the first \(period)"
            let equivalent = annual ? " (about \(Self.pounds(price / 12)) a month)" : ""
            renewal = "Your \(trial ? "free trial" : "introductory price") lasts \(timing.duration) from Apple confirmation. If you subscribe on \(timing.start), it ends on \(timing.end) and Apple may charge you from \(timing.charge). Unless you cancel, you’ll pay \(recurring)\(equivalent) after the offer ends."
            reminders = "Apple sends a reminder \(timing.window) days before the deadline to avoid the first full-price payment. " + reminders
            subscribeTitle = trial ? "Start free trial, then \(recurring)" : "Subscribe for \(amountDue) \(billing)"
        } else {
            billing = "per \(period)"
            renewal = "You’ll pay \(recurring) until you cancel."
            subscribeTitle = "Subscribe for \(recurring)"
        }

        var withdrawal = "You can withdraw for a full refund from the day you subscribe until the end of the 14th day after that."
        if annual || intro != nil {
            var events: [String] = []
            if intro != nil { events.append(trial ? "your free trial ends" : "your introductory price ends") }
            if annual { events.append("each annual renewal") }
            withdrawal += " You also have 14 days after \(events.joined(separator: " and ")). Apple may deduct the value of service already provided in that period."
        }
        withdrawal += " In Apple Account → Purchase History, select the subscription and choose Withdraw Transaction. See the full terms for details."

        let payment = trial
            ? "Nothing is due when you sign up. Apple bills your Apple Account payment method if you continue after the trial."
            : "Apple charges your Apple Account payment method when you subscribe."
        sections = [
            Section(heading: "Payment", text: "\(payment) Your minimum total is \(amountDue). You can cancel at any time."),
            Section(heading: "Automatic renewal", text: renewal + " Prices may rise if the cost of providing the service increases. Apple will email you at least 30 days in advance. You can cancel before the change."),
            Section(heading: "How to stop renewal", text: "Open Apple Account → Subscriptions, select \(title) and cancel at least 24 hours before the current period ends to avoid the next charge."),
            Section(heading: "Reminders", text: reminders),
            Section(heading: "How to withdraw", text: withdrawal)
        ]
    }

    private static func pounds(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: "GBP").locale(Locale(identifier: "en_GB")))
    }

    /// Only quote offers for which Apple specifies a reminder window. The UK
    /// terms currently omit offers longer than one week but shorter than a month.
    private static func timing(for offer: Intro, regularUnit: Product.SubscriptionPeriod.Unit,
                               regularPrice: Decimal, now: Date) throws -> (duration: String, start: String, end: String, charge: String, window: String) {
        guard offer.count == 1, offer.value > 0 else { throw DisclosureError.unsupportedOffer }
        if offer.mode == .payAsYouGo {
            guard offer.unit == regularUnit, offer.value == 1, offer.price > 0, offer.price < regularPrice else {
                throw DisclosureError.unsupportedOffer
            }
        } else if offer.mode != .freeTrial || offer.price != 0 {
            throw DisclosureError.unsupportedOffer
        }

        let component: Calendar.Component
        let unit: String
        let window: String
        switch offer.unit {
        case .day where offer.value <= 7:
            component = .day
            unit = "day"
            window = "1–2"
        case .week where offer.value == 1:
            component = .weekOfYear
            unit = "week"
            window = "1–2"
        case .month:
            component = .month
            unit = "month"
            window = "20–30"
        case .year:
            component = .year
            unit = "year"
            window = "20–30"
        default:
            throw DisclosureError.unsupportedOffer
        }

        var calendar = Calendar(identifier: .gregorian)
        guard let uk = TimeZone(identifier: "Europe/London") else { throw DisclosureError.unsupportedOffer }
        calendar.timeZone = uk
        guard let end = calendar.date(byAdding: component, value: offer.value, to: now) else {
            throw DisclosureError.unsupportedOffer
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = uk
        formatter.dateFormat = "d MMMM yyyy"
        let duration = "\(offer.value) \(unit)\(offer.value == 1 ? "" : "s")"
        return (duration, formatter.string(from: now), formatter.string(from: end),
                formatter.string(from: end.addingTimeInterval(-86400)), window)
    }
}
