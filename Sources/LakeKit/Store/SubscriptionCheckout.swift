import Foundation
import Combine
import StoreKit

/// One instance per paywall. A quote never grants purchase authority to another
/// window or a subsequent presentation of the same product.
@MainActor
public final class SubscriptionCheckout: ObservableObject {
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

        func matches(productID: String, currentRegion: String?) -> Bool {
            guard self.productID == productID, currentRegion == region else { return false }
            if region == "GBR" { return review?.disclosure.productID == productID }
            return review == nil
        }
    }

    struct Quote {
        let disclosure: UKSubscriptionDisclosure
        let purchase: @MainActor () -> Void
    }

    @Published private(set) var review: Review?
    @Published private(set) var checking = false
    private(set) var validation: Task<Void, Never>?
    @Published private(set) var submission: Submission?
    private var submit: (() -> Void)?

    public init() {}

    func cancel() {
        validation?.cancel()
        validation = nil
        submission = nil
        submit = nil
        checking = false
        review = nil
    }

    func confirm(_ id: UUID) {
        guard !checking, review?.id == id else { return }
        submit?()
    }

    func finish(_ submitted: Submission) {
        // A previous StoreKit response must not dismiss a newer checkout.
        guard submission?.id == submitted.id else { return }
        cancel()
    }

    private func handOff(productID: String, in region: String) {
        submission = Submission(productID: productID, region: region, review: review)
        submit = nil
    }

    /// Fresh data is required both on the way in and on confirmation. Never
    /// reinterpret a confirmation of UK prices as consent in another storefront.
    func begin(
        productID: String,
        terms: String,
        storefront: @escaping @MainActor () async -> String?,
        quote: @escaping @MainActor () async throws -> Quote,
        otherStorefront: @escaping @MainActor (String) -> Void,
        failure: @escaping @MainActor (String) -> Void
    ) {
        guard review == nil, !checking, submission == nil else { return }
        submit = { [weak self] in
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
                let region = await storefront()
                guard !Task.isCancelled, let self else { return }
                guard let region, region.utf8.count == 3, region.utf8.allSatisfy({ (65...90).contains($0) }) else {
                    self.cancel()
                    failure("Couldn’t check your App Store region. Check your connection and select a plan again.")
                    return
                }
                guard region == "GBR" else {
                    if previous == nil {
                        self.handOff(productID: productID, in: region)
                        otherStorefront(region)
                    } else {
                        self.cancel()
                        failure("Your App Store region changed. Please select a plan again.")
                    }
                    return
                }
                do {
                    let fresh = try await quote()
                    guard !Task.isCancelled else { return }
                    guard fresh.disclosure.productID == productID else {
                        throw UKSubscriptionDisclosure.DisclosureError.unsupportedProduct
                    }
                    let current = await storefront()
                    guard !Task.isCancelled else { return }
                    guard current == region else {
                        self.cancel()
                        failure("Your App Store region changed. Please select a plan again.")
                        return
                    }
                    if let previous, previous.disclosure == fresh.disclosure {
                        self.handOff(productID: productID, in: region)
                        fresh.purchase()
                    } else {
                        self.review = Review(disclosure: fresh.disclosure, terms: terms, changed: previous != nil)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.cancel()
                    failure("Couldn’t confirm the current subscription terms. Please select a plan again.")
                }
            }
        }
        submit?()
    }
}
