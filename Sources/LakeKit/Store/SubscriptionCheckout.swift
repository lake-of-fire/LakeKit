import Foundation
import Combine
import StoreKit

extension Product.SubscriptionInfo {
    /// This checkout never supplies a signed promotional-offer purchase option.
    /// Only an eligible introductory offer will be applied automatically by Apple.
    var automaticIntroductoryOffer: Product.SubscriptionOffer? {
        get async {
            guard let introductoryOffer, await isEligibleForIntroOffer else { return nil }
            return introductoryOffer
        }
    }
}

private extension Product {
    func hasSameSubscriptionTerms(as quoted: Product) -> Bool {
        id == quoted.id && type == .autoRenewable && quoted.type == .autoRenewable
            && price == quoted.price
            && priceFormatStyle.currencyCode == quoted.priceFormatStyle.currencyCode
            && subscription?.subscriptionPeriod == quoted.subscription?.subscriptionPeriod
            && subscription?.introductoryOffer == quoted.subscription?.introductoryOffer
    }
}

/// One instance per paywall. A quote never grants purchase authority to another
/// window or a subsequent presentation of the same product.
@MainActor
public final class SubscriptionCheckout: ObservableObject {
    typealias Presenter = @MainActor (Product, Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult

    struct Review: Identifiable {
        let id = UUID()
        let disclosure: UKSubscriptionDisclosure
        let terms: String
        let changed: Bool
        var fullText: String { disclosure.summary + "\n\n" + terms }
    }

    /// Single-use permission for the admitted StoreKit task. Unlike a review,
    /// this also exists for direct purchases outside the UK.
    struct Submission {
        let id = UUID()
        let productID: String
        let region: String
        let review: Review?
        let presenter: Presenter?

        func matches(productID: String, currentRegion: String?) -> Bool {
            guard self.productID == productID, currentRegion == region else { return false }
            if region == "GBR" { return review?.disclosure.productID == productID }
            return review == nil
        }

        /// Ownership lookup can suspend after confirmation. Re-fetch the
        /// catalog entry and pass only the revalidated product to StoreKit.
        @MainActor
        func revalidatedProduct(for quoted: Product, displayedOffer: Product.SubscriptionOffer?) async throws -> Product? {
            guard quoted.id == productID,
                  let fresh = try await Product.products(for: [productID]).first,
                  !Task.isCancelled, fresh.hasSameSubscriptionTerms(as: quoted),
                  let subscription = fresh.subscription else { return nil }
            if let review {
                let current = try await UKSubscriptionDisclosure.load(product: fresh)
                return current == review.disclosure ? fresh : nil
            }
            let current = await subscription.automaticIntroductoryOffer
            return current == displayedOffer ? fresh : nil
        }
    }

    enum Quote {
        case uk(UKSubscriptionDisclosure, purchase: @MainActor () -> Void)
        case direct(purchase: @MainActor () -> Void)
    }

    private enum CatalogError: Error { case changed }

    // When StoreKit updates a product before the storefront, a new GBP price
    // must not silently take the previous storefront's direct payment path.
    static func catalogMatchesStorefront(region: String, storefrontRegion: String?,
                                         storefrontCurrency: String?, productCurrency: String) -> Bool {
        guard region == storefrontRegion else { return false }
        // Older StoreKit versions lack currency. A US storefront paired
        // with a UK quote is still a known conflict, even without that API.
        if region == "USA", productCurrency == "GBP" { return false }
        return storefrontCurrency.map { $0 == productCurrency } ?? true
    }

    static func catalogMatchesStorefront(_ product: Product, region: String, storefront: Storefront?) -> Bool {
        let currency: String?
        if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
            currency = storefront?.currency?.identifier
        } else {
            currency = nil
        }
        return catalogMatchesStorefront(region: region, storefrontRegion: storefront?.countryCode,
                                        storefrontCurrency: currency, productCurrency: product.priceFormatStyle.currencyCode)
    }

    @Published private(set) var review: Review?
    @Published private(set) var checking = false
    private(set) var validation: Task<Void, Never>?
    @Published private(set) var submission: Submission?
    private var submit: (@MainActor (Presenter?) -> Void)?

    public init() {}

    func cancel() {
        validation?.cancel()
        validation = nil
        submission = nil
        submit = nil
        checking = false
        review = nil
    }

    func confirm(_ id: UUID, using presenter: Presenter? = nil) {
        guard !checking, review?.id == id else { return }
        submit?(presenter)
    }

    func reviewDisappeared(_ id: UUID) {
        guard review?.id == id else { return }
        cancel()
    }

    func finish(_ submitted: Submission) {
        // A previous StoreKit response must not dismiss a newer checkout.
        guard submission?.id == submitted.id else { return }
        cancel()
    }

    private func handOff(productID: String, in region: String, presenter: Presenter? = nil) {
        submission = Submission(productID: productID, region: region, review: review, presenter: presenter)
        submit = nil
    }

    func begin(
        product: Product, terms: String,
        prerequisite: @escaping @MainActor () async -> Bool = { true },
        storefront: @escaping @MainActor () async -> String? = { await Storefront.current?.countryCode },
        refreshCatalog: @escaping @MainActor () -> Void,
        purchase: @escaping @MainActor (Product) -> Void,
        failure: @escaping @MainActor (String) -> Void
    ) {
        let id = product.id
        begin(productID: id, terms: terms, prerequisite: prerequisite, storefront: storefront, quote: { region in
            guard let current = try await Product.products(for: [id]).first, current.id == id else {
                throw UKSubscriptionDisclosure.DisclosureError.unsupportedProduct
            }
            if region == "GBR" {
                let disclosure = try await UKSubscriptionDisclosure.load(product: current)
                return .uk(disclosure) { purchase(current) }
            }
            // A storefront update can arrive before the displayed tiles refresh.
            // A direct purchase has no review step to correct a stale price.
            let currentStorefront = await Storefront.current
            guard Self.catalogMatchesStorefront(current, region: region, storefront: currentStorefront),
                  current.hasSameSubscriptionTerms(as: product) else {
                if !Task.isCancelled { refreshCatalog() }
                throw CatalogError.changed
            }
            return .direct { purchase(current) }
        }, failure: failure)
    }

    /// Fresh data is required both on the way in and on confirmation. Never
    /// reinterpret a confirmation of UK prices as consent in another storefront.
    func begin(
        productID: String,
        terms: String,
        prerequisite: @escaping @MainActor () async -> Bool = { true },
        storefront: @escaping @MainActor () async -> String?,
        quote: @escaping @MainActor (String) async throws -> Quote,
        failure: @escaping @MainActor (String) -> Void
    ) {
        guard review == nil, !checking, submission == nil else { return }
        submit = { [weak self] presenter in
            guard let self else { return }
            let previous = self.review
            self.checking = true
            self.validation = Task { @MainActor [weak self] in
                defer {
                    if !Task.isCancelled {
                        self?.checking = false
                        self?.validation = nil
                    }
                }
                guard !Task.isCancelled else { return }
                if previous == nil {
                    let allowed = await prerequisite()
                    guard !Task.isCancelled else { return }
                    guard allowed else {
                        self?.cancel()
                        return
                    }
                }
                let region = await storefront()
                guard !Task.isCancelled, let self else { return }
                guard let region, region.utf8.count == 3, region.utf8.allSatisfy({ (65...90).contains($0) }) else {
                    self.cancel()
                    failure("Couldn’t check your App Store region. Check your connection and select a plan again.")
                    return
                }
                if previous != nil, region != "GBR" {
                    self.cancel()
                    failure("Your App Store region changed. Please select a plan again.")
                    return
                }
                do {
                    let fresh = try await quote(region)
                    guard !Task.isCancelled else { return }
                    let current = await storefront()
                    guard !Task.isCancelled else { return }
                    guard current == region else {
                        self.cancel()
                        failure("Your App Store region changed. Please select a plan again.")
                        return
                    }
                    switch fresh {
                    case .direct(let purchase) where region != "GBR":
                        self.handOff(productID: productID, in: region)
                        purchase()
                    case .uk(let disclosure, let purchase) where region == "GBR" && disclosure.productID == productID:
                        if let previous, previous.disclosure == disclosure {
                            self.handOff(productID: productID, in: region, presenter: presenter)
                            purchase()
                        } else {
                            self.review = Review(disclosure: disclosure, terms: terms, changed: previous != nil)
                        }
                    default:
                        throw UKSubscriptionDisclosure.DisclosureError.unsupportedProduct
                    }
                } catch CatalogError.changed {
                    guard !Task.isCancelled else { return }
                    self.cancel()
                    failure("The App Store offer changed. Check the updated price and select a plan again.")
                } catch {
                    guard !Task.isCancelled else { return }
                    self.cancel()
                    failure("Couldn’t confirm the current subscription terms. Please select a plan again.")
                }
            }
        }
        submit?(nil)
    }
}
