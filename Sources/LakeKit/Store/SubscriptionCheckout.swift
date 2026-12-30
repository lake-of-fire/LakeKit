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

    struct Quote {
        let disclosure: UKSubscriptionDisclosure
        let purchase: @MainActor () -> Void
    }

    @Published private(set) var review: Review?
    @Published private(set) var checking = false
    private(set) var validation: Task<Void, Never>?
    private var submit: (() -> Void)?

    public init() {}

    func cancel() {
        validation?.cancel()
        validation = nil
        submit = nil
        checking = false
        review = nil
    }

    func confirm(_ id: UUID) {
        guard !checking, review?.id == id else { return }
        submit?()
    }

    /// Fresh data is required both on the way in and on confirmation. Never
    /// reinterpret a confirmation of UK prices as consent in another storefront.
    func begin(
        terms: String,
        storefront: @escaping @MainActor () async -> String?,
        quote: @escaping @MainActor () async throws -> Quote,
        otherStorefront: @escaping @MainActor (String) -> Void,
        failure: @escaping @MainActor (String) -> Void
    ) {
        guard review == nil, !checking else { return }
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
                guard let region, region.count == 3 else {
                    self.cancel()
                    failure("Couldn’t check your App Store region. Check your connection and select a plan again.")
                    return
                }
                guard region == "GBR" else {
                    self.cancel()
                    if previous == nil {
                        otherStorefront(region)
                    } else {
                        failure("Your App Store region changed. Please select a plan again.")
                    }
                    return
                }
                do {
                    let fresh = try await quote()
                    guard !Task.isCancelled else { return }
                    let current = await storefront()
                    guard !Task.isCancelled else { return }
                    guard current == region else {
                        self.cancel()
                        failure("Your App Store region changed. Please select a plan again.")
                        return
                    }
                    if let previous, previous.disclosure == fresh.disclosure {
                        self.submit = nil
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
