import SwiftUI
import OrderedCollections
import StoreKit
import StoreHelper
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if DEBUG
private let lakeKitPretendSubscriptionEnabled = ProcessInfo.processInfo.arguments.contains("pretend-subscribed")
#endif

@MainActor
public class AdsViewModel: NSObject, ObservableObject {
    public static var shared = AdsViewModel()
    
    @Published public var isInitialized = false
    @Published public var showAds = true
}

public enum SubscriptionPurchaseOutcome: Equatable, Sendable {
    case trial
    case paid
    case verifiedUnknown
    case pending
    case cancelled
    case failed

    static func delivered(isFreeTrial: Bool, price: Decimal?) -> Self {
        if isFreeTrial { return .trial }
        if let price, price > 0 { return .paid }
        return .verifiedUnknown
    }
}

@MainActor
public class StoreViewModel: NSObject, ObservableObject {
    public typealias SubscriptionPurchaseCompletion = @MainActor (SubscriptionPurchaseOutcome) -> Void

    /// Validates and reserves  a referral code asynchronously.
    let reserveReferralCodeForPurchase: (String, UUID) async throws -> Void
    /// For server overrides, other apps, etc.
    public var isInitialized: Bool { entitlementState != .checking }
    @Published public private(set) var entitlementState: SubscriptionEntitlementState = .checking
    @Published public var restorePurchasesError: String?
    @Published private(set) var subscriptionOfferRevision = 0
    
    @Published public private(set) var isRestoringPurchases = false
    
    let satisfyingPrerequisite: () async -> Bool
    let onPaywallPresented: (@MainActor () -> Void)?
    private let onSubscriptionPurchaseStarted: (@MainActor () -> SubscriptionPurchaseCompletion?)?
    
    let highlightedProductID: String
    @Published public var products: [StoreProductVersions]
    @Published public var studentProducts: [StoreProductVersions]
    
    @Published public var headline: String
    @Published public var subheadline: String
    public let purchaseEnvironmentNotice: String?
    let ukSubscriptionTerms: String?
    @Published public var productGroupHeading: String
    @Published public var productGroupSubtitle: String?
    @Published public var freeTierExplanation: String?
    @Published public var awardTitle: String?
    @Published public var awardImage: Image?
    @Published public var awardTestimonial: String?
    @Published public var awardLink: URL?
    @Published public var benefits: [String]
    @Published public var termsOfService: URL
    @Published public var privacyPolicy: URL
    @Published public var chatURL: URL? = nil
    @Published public var faq = OrderedDictionary<String, String>()
    
    @Published public var purchaseState: PurchaseState = .unknown
    @Published public var purchaseError: String?
    @Published private var pendingPurchaseProductIDs: Set<String> = []
    private var purchaseGeneration: UInt64 = 0
    
    @AppStorage("pendingReferralCode") private var pendingReferralCode: String?
    public var isSubscribed: Bool { entitlementState == .active }
    @Published public private(set) var isSubscribedFromElsewhere = false
    @MainActor var isSubscribedFromElsewhereCallback: ((StoreViewModel) async throws -> Bool)? = nil
    // Internal read access lets regression tests join obsolete workers after
    // releasing their providers. UI callers use reconcileEntitlements().
    private(set) var subscriptionRefreshTask: Task<Void, Never>?
    private var subscriptionBoundaryTask: Task<Void, Never>?
    private var subscriptionMonitorTask: Task<Void, Never>?
    private(set) var externalSubscriptionTask: Task<Void, Never>?
    private var externalSubscriptionTimeoutTask: Task<Void, Never>?
    var waitForExternalSubscriptionTimeout: @MainActor () async throws -> Void = {
        try await Task.sleep(nanoseconds: 15_000_000_000)
    }
    private var restorePurchasesTask: Task<String?, Never>?
    private var admittingPurchase = false
    private(set) var purchaseTask: Task<Void, Never>?
    private var externalAccountObservation: AnyCancellable?
    @Published public private(set) var externalEntitlementState: SubscriptionEntitlementState = .inactive
    private var subscriptionRefreshGeneration: UInt64 = 0
    private var externalSubscriptionGeneration: UInt64 = 0
    @Published private(set) var appleRefreshPending = false
    @Published private(set) var externalRefreshPending = false
    private var reconciliationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @Published public private(set) var appleEntitlementState: SubscriptionEntitlementState = .checking
    private var externalSubscriptionEnabled = true
    private var hadPriorPersistedSubscriptionHint: Bool
    var restoreRetryDelaysNanoseconds: [UInt64] = [300_000_000, 700_000_000]
    var coldLaunchRetryDelaysNanoseconds: [UInt64] = [300_000_000]
    var verifiedPurchaseGraceInterval: TimeInterval = 30
    var now: () -> Date = Date.init
    private struct RecentVerifiedPurchase {
        let transactionID: UInt64
        let expirationDate: Date?
        let graceDeadline: Date
        let supersededGeneration: UInt64?
    }
    private var recentVerifiedPurchase: RecentVerifiedPurchase?

    public var effectiveAppleEntitlementState: SubscriptionEntitlementState {
        appleRefreshPending && appleEntitlementState != .active ? .checking : appleEntitlementState
    }

    public var effectiveExternalEntitlementState: SubscriptionEntitlementState {
        externalRefreshPending && externalEntitlementState != .active ? .checking : externalEntitlementState
    }

    /// A review may outlive the ownership check that enabled its plan card.
    /// Ignore our own in-progress purchase lock when rechecking before StoreKit.
    var subscriptionPurchaseAllowed: Bool {
        !isRestoringPurchases && SubscriptionPurchasePolicy.presentationState(
            entitlementState: entitlementState,
            appleEntitlementState: effectiveAppleEntitlementState,
            externalEntitlementState: effectiveExternalEntitlementState,
            purchaseState: .notPurchased
        ) == .notPurchased
    }
    private let additionalSubscriptionProductIDs: Set<String>
    // Compatibility snapshots are outputs of fenced reconciliation, never authority
    // for a fresh model or a replacement account.
    private let subscriptionDefaults: UserDefaults
    var entitlementClient = SubscriptionEntitlementClient.live
    // A verified purchase update can precede its current-entitlements row
    // by over a second. Keep the early reads and one bounded later check.
    static let deliveryRetrySchedule: [UInt64] = [200_000_000, 500_000_000, 1_500_000_000]
    var deliveryRetryDelaysNanoseconds = StoreViewModel.deliveryRetrySchedule
    private var verifiedAppleTransactionIDs: Set<UInt64> = []
    private var unfinishedSweepGeneration: UInt64?

    var subscriptionProductIDs: Set<String> {
        Set((products + studentProducts).flatMap { [$0.product, $0.referralProduct] }
            .filter(\.isSubscription).map(\.id)).union(additionalSubscriptionProductIDs)
    }

    private var hasExternalSubscriptionProvider: Bool {
        #if DEBUG
        return isSubscribedFromElsewhereCallback != nil || lakeKitPretendSubscriptionEnabled
        #else
        return isSubscribedFromElsewhereCallback != nil
        #endif
    }
    
    public init(
        satisfyingPrerequisite: @escaping () async -> Bool = { true },
        products: [StoreProductVersions],
        studentProducts: [StoreProductVersions],
        highlightedProductID: String,
        headline: String,
        subheadline: String,
        purchaseEnvironmentNotice: String? = nil,
        ukSubscriptionTerms: String? = nil,
        productGroupHeading: String,
        productGroupSubtitle: String?,
        freeTierExplanation: String? = nil,
        awardTitle: String?,
        awardImage: Image?,
        awardTestimonial: String,
        awardLink: URL?,
        benefits: [String],
        termsOfService: URL,
        privacyPolicy: URL,
        chatURL: URL? = nil,
        faq: OrderedDictionary<String, String>,
        isSubscribedFromElsewhereCallback: ((StoreViewModel) async throws -> Bool)? = nil,
        reserveReferralCodeForPurchase: @escaping (String, UUID) async throws -> Void = { _, _ in },
        additionalSubscriptionProductIDs: Set<String> = [],
        subscriptionDefaults: UserDefaults = .standard,
        onPaywallPresented: (@MainActor () -> Void)? = nil,
        onSubscriptionPurchaseStarted: (@MainActor () -> SubscriptionPurchaseCompletion?)? = nil
    ) {
        self.satisfyingPrerequisite = satisfyingPrerequisite
        self.onPaywallPresented = onPaywallPresented
        self.onSubscriptionPurchaseStarted = onSubscriptionPurchaseStarted
        self.products = products
        self.studentProducts = studentProducts
        self.highlightedProductID = highlightedProductID
        self.headline = headline
        self.subheadline = subheadline
        self.purchaseEnvironmentNotice = purchaseEnvironmentNotice
        self.ukSubscriptionTerms = ukSubscriptionTerms
        self.productGroupHeading = productGroupHeading
        self.productGroupSubtitle = productGroupSubtitle
        self.freeTierExplanation = freeTierExplanation
        self.awardTitle = awardTitle
        self.awardImage = awardImage
        self.awardTestimonial = awardTestimonial
        self.awardLink = awardLink
        self.benefits = benefits
        self.termsOfService = termsOfService
        self.privacyPolicy = privacyPolicy
        self.chatURL = chatURL
        self.faq = faq
        self.isSubscribedFromElsewhereCallback = isSubscribedFromElsewhereCallback
        self.reserveReferralCodeForPurchase = reserveReferralCodeForPurchase
        self.additionalSubscriptionProductIDs = additionalSubscriptionProductIDs
        self.subscriptionDefaults = subscriptionDefaults
        hadPriorPersistedSubscriptionHint = subscriptionDefaults.bool(forKey: "LakeKit.isSubscribed")
    }
    
    /// Returns the app account token UUID, reading from UserDefaults or generating and storing a new one if not present.
    @MainActor
    static func getOrCreateAppAccountToken() -> UUID {
        let key = "appAccountToken"
        if let existing = UserDefaults.standard.string(forKey: key), let uuid = UUID(uuidString: existing) {
            return uuid
        } else {
            let newUUID = UUID()
            UserDefaults.standard.set(newUUID.uuidString, forKey: key)
            return newUUID
        }
    }
    
    public var productGridColumns: [GridItem] {
        return [GridItem(.adaptive(minimum: 200), spacing: 20)]
    }
    
    public var showAds: Bool {
        return !isSubscribed
    }
    
    @MainActor
    public func productSubscriptionInfo(productID: String, storeHelper: StoreHelper) async -> PrePurchaseSubscriptionInfo? {
        let priceViewModel = PriceViewModel(storeHelper: storeHelper, purchaseState: .constant(.notStarted))
        let prePurchaseSubInfo = await priceViewModel.getPrePurchaseSubscriptionInfo(productId: productID)
        return prePurchaseSubInfo
    }
    
    @MainActor
    public func purchase(
        storeProduct: StoreProduct,
        storeKitProduct: Product,
        priceViewModel: PriceViewModel,
        checkout: SubscriptionCheckout? = nil,
        displayedOffer: Product.SubscriptionOffer? = nil
    ) {
        guard storeProduct.id == storeKitProduct.id, storeProduct.filterPurchase(storeProduct) else { return }
        if storeKitProduct.type == .autoRenewable {
            guard subscriptionProductIDs.contains(storeKitProduct.id) else { return }
            guard let terms = ukSubscriptionTerms else {
                guard subscriptionPurchasePresentation(for: storeKitProduct.id, purchaseState: purchaseState) == .notPurchased else { return }
                startSubscription(storeKitProduct)
                return
            }
            guard let checkout else {
                purchaseError = "Please open the subscription screen and select a plan."
                return
            }
            guard subscriptionPurchaseAllowed else {
                purchaseError = "Check your subscription status before trying again."
                return
            }
            purchaseError = nil
            let refreshCatalog: @MainActor () -> Void = { [storeHelper = priceViewModel.storeHelper] in
                storeHelper.refreshProductsFromAppStore(rebuildCaches: true)
            }
            checkout.begin(product: storeKitProduct, terms: terms, prerequisite: { [weak self] in
                await self?.satisfyingPrerequisite() ?? false
            }, refreshCatalog: refreshCatalog, purchase: { [weak self, weak checkout] product in
                guard let self, let checkout else { return }
                self.startSubscription(
                    product,
                    checkout: checkout,
                    displayedOffer: displayedOffer,
                    refreshCatalog: refreshCatalog
                )
            }, failure: { [weak self] message in
                self?.purchaseError = message
            })
            return
        }
        performPurchase(productID: storeKitProduct.id) {
            let options: Set<Product.PurchaseOption> = [.appAccountToken(Self.getOrCreateAppAccountToken())]
            // StoreHelper still handles consumable delivery and its Keychain inventory.
            await priceViewModel.purchase(product: storeKitProduct, options: options)
            return .result(priceViewModel.purchaseState)
        }
    }

    private func startSubscription(
        _ product: Product,
        checkout: SubscriptionCheckout? = nil,
        displayedOffer: Product.SubscriptionOffer? = nil,
        refreshCatalog: @escaping @MainActor () -> Void = {}
    ) {
        let submission = checkout?.submission
        guard ukSubscriptionTerms == nil || submission != nil else { return }
        let started = performPurchase(
            productID: product.id,
            reportSubscriptionStarted: checkout == nil
        ) {
            defer { if let submission { checkout?.finish(submission) } }
            var paymentProduct = product
            if let submission {
                guard !Task.isCancelled, checkout?.submission?.id == submission.id else { return .aborted }
                let ownershipAllowed = await self.revalidateAppleOwnershipForPurchase()
                guard !Task.isCancelled, checkout?.submission?.id == submission.id else { return .aborted }
                guard ownershipAllowed else {
                    self.purchaseError = "Your subscription status changed. Check your access before trying again."
                    return .aborted
                }
                let refreshed: Product?
                do {
                    refreshed = try await submission.revalidatedProduct(for: product, displayedOffer: displayedOffer)
                } catch {
                    guard !Task.isCancelled, checkout?.submission?.id == submission.id else { return .aborted }
                    self.purchaseError = "Couldn’t confirm the current subscription terms. Please select a plan again."
                    return .aborted
                }
                guard !Task.isCancelled, checkout?.submission?.id == submission.id else { return .aborted }
                guard let refreshed else {
                    refreshCatalog()
                    self.subscriptionOfferRevision += 1
                    self.purchaseError = "Your offer changed. Check the updated price and select a plan again."
                    return .aborted
                }
                paymentProduct = refreshed
                // A storefront update can arrive during eligibility lookup.
                // Sample it last and recheck authority after this final suspension.
                let currentStorefront = await Storefront.current
                guard !Task.isCancelled, checkout?.submission?.id == submission.id else { return .aborted }
                guard self.subscriptionPurchaseAllowed else {
                    self.purchaseError = "Your subscription status changed. Check your access before trying again."
                    return .aborted
                }
                guard submission.matches(productID: product.id, currentRegion: currentStorefront?.countryCode),
                      SubscriptionCheckout.catalogMatchesStorefront(
                        refreshed,
                        region: submission.region,
                        storefront: currentStorefront
                      ),
                      (self.products + self.studentProducts).contains(where: {
                          $0.selectedProduct(pendingReferralCode: self.pendingReferralCode).id == product.id
                      }) else {
                    self.purchaseError = "The App Store or your plan changed. Please select a plan again."
                    return .aborted
                }
                guard AppStore.canMakePayments else {
                    self.purchaseState = .userCannotMakePayments
                    self.recordPurchaseOutcomeError(for: .userCannotMakePayments)
                    return .aborted
                }
                if let review = submission.review {
                    do {
                        try SubscriptionTermsArchive.save(review.fullText)
                    } catch {
                        self.purchaseError = "Couldn’t save your subscription terms. Check your available storage and try again."
                        return .aborted
                    }
                }
            }
            let deferredReport = checkout == nil ? nil : self.onSubscriptionPurchaseStarted?()
            let appAccountToken = Self.getOrCreateAppAccountToken()
            do {
                return try await self.purchaseSubscription(
                    paymentProduct,
                    appAccountToken: appAccountToken,
                    submission: submission,
                    report: deferredReport
                )
            } catch {
                guard !Task.isCancelled else { return .aborted }
                if checkout == nil { throw error }
                if Self.isUserCancelledStoreError(error) {
                    return .result(.cancelled, report: deferredReport)
                }
                self.purchaseState = .failed
                self.recordPurchaseOutcomeError(for: .failed)
                let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                if !message.isEmpty { self.purchaseError = message }
                deferredReport?(.failed)
                await self.reconcileEntitlements(waitForExternal: false)
                return .aborted
            }
        }
        if !started, let submission {
            purchaseError = isPurchasePending(for: product.id)
                ? "This subscription is already awaiting approval."
                : "Another purchase is still being processed. Please try again when it finishes."
            checkout?.finish(submission)
        }
    }

    private func purchaseSubscription(
        _ product: Product,
        appAccountToken: UUID,
        submission: SubscriptionCheckout.Submission?,
        report: SubscriptionPurchaseCompletion?
    ) async throws -> PurchaseOutcome {
        guard AppStore.canMakePayments else {
            return .result(.userCannotMakePayments, report: report)
        }
        var options: Set<Product.PurchaseOption> = [.appAccountToken(appAccountToken)]
        if let expectedRegion = submission?.region {
            options.insert(.onStorefrontChange { $0.countryCode == expectedRegion })
        }
        let result: Product.PurchaseResult?
        if let presenter = submission?.presenter {
            result = try await presenter(product, options)
        } else {
            result = try await purchaseFromActiveWindow(product, options: options)
        }
        guard let result else {
            return .result(.failed, report: report)
        }
        switch result {
        case .success(.verified(let transaction)):
            guard !Task.isCancelled else { return .result(.cancelled, report: report) }
            self.recordVerifiedPurchase(
                productID: transaction.productID,
                transactionID: transaction.id,
                revoked: transaction.revocationDate != nil,
                upgraded: transaction.isUpgraded,
                expirationDate: transaction.expirationDate
            )
            let deliveredOutcome = Self.deliveredSubscriptionOutcome(for: transaction)
            return .verifiedSubscription(
                transactionID: transaction.id,
                outcome: deliveredOutcome,
                report: report
            ) {
                await transaction.finish()
            }
        case .success(.unverified):
            return .result(.failedVerification, report: report)
        case .pending:
            return .result(.pending, report: report)
        case .userCancelled:
            return .result(.cancelled, report: report)
        @unknown default:
            return .result(.unknown, report: report)
        }
    }

    private func purchaseFromActiveWindow(
        _ product: Product,
        options: Set<Product.PurchaseOption>
    ) async throws -> Product.PurchaseResult? {
#if os(iOS)
        if #available(iOS 17.0, *),
           let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            return try await product.purchase(confirmIn: scene, options: options)
        }
#elseif os(macOS)
        if #available(macOS 15.2, *),
           let window = NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow {
            return try await product.purchase(confirmIn: window, options: options)
        }
#elseif os(visionOS)
        guard let scene = UIApplication.shared.connectedScenes.first else { return nil }
        return try await product.purchase(confirmIn: scene, options: options)
#endif
#if !os(visionOS)
        return try await product.purchase(options: options)
#endif
    }

    private static func deliveredSubscriptionOutcome(for transaction: StoreKit.Transaction) -> SubscriptionPurchaseOutcome {
        let isFreeTrial: Bool
        if #available(iOS 17.2, macOS 14.2, *) {
            isFreeTrial = transaction.offer?.paymentMode == .freeTrial
        } else {
            isFreeTrial = transaction.offerPaymentModeStringRepresentation == "FREE_TRIAL"
        }
        return .delivered(isFreeTrial: isFreeTrial, price: transaction.price)
    }

    enum PurchaseOutcome {
        case verifiedSubscription(
            transactionID: UInt64,
            outcome: SubscriptionPurchaseOutcome? = nil,
            report: SubscriptionPurchaseCompletion? = nil,
            finish: @MainActor () async -> Void
        )
        case result(PurchaseState, report: SubscriptionPurchaseCompletion? = nil)
        case aborted
    }

    /// Admit one purchase operation at a time, including taps whose async
    /// prerequisite checks complete while an earlier purchase is still active.
    /// Snapshots `onSubscriptionPurchaseStarted` synchronously before launching the task.
    @discardableResult
    @MainActor
    func performPurchase(
        productID: String? = nil,
        reportSubscriptionStarted: Bool = false,
        _ operation: @escaping @MainActor () async throws -> PurchaseOutcome
    ) -> Bool {
        guard !admittingPurchase, purchaseTask == nil, purchaseState != .inProgress else { return false }
        if let productID {
            guard !isPurchasePending(for: productID) else { return false }
        } else if hasPendingPurchase {
            return false
        }
        // Published properties notify observers synchronously, before the new
        // value is visible. Reserve admission before notifying any observer.
        // The synchronous reporting callback can reenter before the task is stored.
        admittingPurchase = true
        defer { admittingPurchase = false }
        purchaseGeneration &+= 1
        let report = reportSubscriptionStarted ? onSubscriptionPurchaseStarted?() : nil
        purchaseError = nil
        purchaseState = .inProgress
        // An accepted purchase must outlive the sheet that presented it.
        purchaseTask = Task { @MainActor [self] in
            defer {
                if self.purchaseState == .inProgress { self.purchaseState = .unknown }
                self.purchaseTask = nil
            }
            let outcome: PurchaseOutcome
            do {
                outcome = try await operation()
            } catch {
                guard !Task.isCancelled else { return }
                if Self.isUserCancelledStoreError(error) {
                    outcome = .result(.cancelled)
                } else {
                    self.purchaseState = .failed
                    let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.recordPurchaseOutcomeError(for: .failed)
                    if !message.isEmpty { self.purchaseError = message }
                    report?(.failed)
                    await self.reconcileEntitlements(waitForExternal: false)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .aborted:
                return
            case .verifiedSubscription(let transactionID, let deliveredOutcome, let reportOverride, let finish):
                let completion = reportOverride ?? report
                // Deliver only after a fresh Apple snapshot confirms this transaction.
                await self.reconcileAppleDelivery(transactionID: transactionID)
                guard !Task.isCancelled else { return }
                guard self.hasDeliveredAppleTransaction(transactionID) || self.hasActiveVerifiedPurchaseGrace(for: transactionID) else {
                    self.purchaseState = .failedVerification
                    self.recordPurchaseOutcomeError(for: .failedVerification)
                    completion?(.failed)
                    return
                }
                self.purchaseError = nil
                self.purchaseState = .purchased
                await finish()
                completion?(deliveredOutcome ?? .verifiedUnknown)
            case .result(let state, let reportOverride):
                let completion = reportOverride ?? report
                if state == .pending, let productID {
                    self.pendingPurchaseProductIDs.insert(productID)
                }
                self.purchaseState = state
                self.recordPurchaseOutcomeError(for: state)
                if let mapped = Self.subscriptionOutcome(for: state) {
                    completion?(mapped)
                }
                await self.reconcileEntitlements(waitForExternal: false)
            }
        }
        return true
    }

    private static func subscriptionOutcome(for state: PurchaseState) -> SubscriptionPurchaseOutcome? {
        switch state {
        case .pending: return .pending
        case .cancelled: return .cancelled
        case .failed, .failedVerification, .userCannotMakePayments, .unknown: return .failed
        case .purchased: return .verifiedUnknown
        case .notStarted, .inProgress, .notPurchased: return nil
        }
    }

    /// Immediately apply a StoreKit-verified subscription transaction returned directly by `purchase()`
    /// so a brief `Transaction.currentEntitlements` propagation lag cannot leave the user locked out.
    @discardableResult
    func recordVerifiedPurchase(
        productID: String,
        transactionID: UInt64,
        revoked: Bool = false,
        upgraded: Bool = false,
        expirationDate: Date? = nil
    ) -> Bool {
        let currentDate = now()
        guard subscriptionProductIDs.contains(productID),
              !revoked,
              !upgraded,
              expirationDate.map({ $0 > currentDate }) ?? true else {
            return false
        }
        recentVerifiedPurchase = RecentVerifiedPurchase(
            transactionID: transactionID,
            expirationDate: expirationDate,
            graceDeadline: currentDate.addingTimeInterval(verifiedPurchaseGraceInterval),
            supersededGeneration: appleRefreshPending ? subscriptionRefreshGeneration : nil
        )
        if pendingPurchaseProductIDs.remove(productID) != nil,
           purchaseState == .pending,
           pendingPurchaseProductIDs.isEmpty {
            purchaseState = .purchased
        }
        appleEntitlementState = .active
        publishCombinedEntitlementState()
        return true
    }

    var hasPendingPurchase: Bool {
        purchaseState == .pending || !pendingPurchaseProductIDs.isEmpty
    }

    func isPurchasePending(for productID: String) -> Bool {
        pendingPurchaseProductIDs.contains(productID)
            || (purchaseState == .pending && pendingPurchaseProductIDs.isEmpty)
    }

    func subscriptionPurchasePresentation(for productID: String, purchaseState: PurchaseState) -> PurchaseState {
        SubscriptionPurchasePolicy.presentationState(
            entitlementState: entitlementState,
            appleEntitlementState: effectiveAppleEntitlementState,
            externalEntitlementState: effectiveExternalEntitlementState,
            purchaseState: purchaseState,
            isPendingForProduct: isPurchasePending(for: productID)
        )
    }

    /// A declined or expired Ask to Buy request may produce no transaction.
    /// Clear it only after the user requests a fresh negative Apple check.
    func checkPendingPurchase() async {
        guard purchaseTask == nil, hasPendingPurchase, !isSubscribed else { return }
        let generation = purchaseGeneration
        await reconcileEntitlements(waitForExternal: false, includeExternal: false)
        guard !Task.isCancelled, generation == purchaseGeneration, purchaseTask == nil,
              hasPendingPurchase, !isSubscribed, effectiveAppleEntitlementState == .inactive else { return }
        pendingPurchaseProductIDs.removeAll()
        purchaseState = .notPurchased
    }

    func recordPurchaseOutcomeError(for state: PurchaseState) {
        switch state {
        case .userCannotMakePayments:
            purchaseError = "In-app purchases are disabled on this device. Check Screen Time or App Store restrictions and try again."
        case .failedVerification:
            purchaseError = "Your purchase could not be verified with the App Store. Try restoring purchases or try again later."
        case .failed:
            purchaseError = "Your purchase could not be completed. Please try again."
        case .purchased, .pending, .cancelled, .notStarted, .inProgress, .unknown, .notPurchased:
            purchaseError = nil
        }
    }

    deinit {
        subscriptionRefreshTask?.cancel()
        externalSubscriptionTask?.cancel()
        externalSubscriptionTimeoutTask?.cancel()
        subscriptionBoundaryTask?.cancel()
        subscriptionMonitorTask?.cancel()
        restorePurchasesTask?.cancel()
        purchaseTask?.cancel()
    }

    /// App-owned listeners remain live after unverified, expired, upgraded or revoked events.
    public func startMonitoringEntitlements() {
        guard subscriptionMonitorTask == nil else { return }
        let updates = entitlementClient.updates(subscriptionProductIDs)
        subscriptionMonitorTask = Task { @MainActor [weak self] in
            for await update in updates {
                guard !Task.isCancelled, self != nil else { break }
#if DEBUG
                SubscriptionEntitlementDiagnostics.record("monitor dequeue")
#endif
                if update.isTerminal, let transactionID = update.transactionID,
                   self?.recentVerifiedPurchase?.transactionID == transactionID {
                    self?.recentVerifiedPurchase = nil
                }
                if let transactionID = update.transactionID, !update.isTerminal {
                    await self?.reconcileAppleDelivery(transactionID: transactionID)
                } else {
                    await self?.reconcileEntitlements(waitForExternal: false)
                }
                guard let self, !Task.isCancelled else { break }
                let delivered = update.transactionID.map { self.hasDeliveredAppleTransaction($0) } ?? false
                if update.isTerminal || delivered {
                    await update.finish?()
                }
                await self.finishUnfinishedAppleTransactions(excluding: update.transactionID)
            }
            self?.subscriptionMonitorTask = nil
        }
    }

    /// Keep account ownership current even when no reader window is mounted.
    /// Session publishes its causal snapshot before its separate UI properties.
    public func observeExternalSubscriptionAccount(_ session: Session) {
        guard externalAccountObservation == nil else { return }
        externalAccountObservation = session.$observedAccountSessionSnapshot
            .removeDuplicates()
            .sink { [weak self, weak session] snapshot in
                guard let self, let session,
                      snapshot == session.accountSessionSnapshot else { return }
                invalidateExternalSubscription()
                guard snapshot.identity != .transitioning else {
                    if appleEntitlementState == .checking && !appleRefreshPending {
                        Task { @MainActor [weak self, weak session] in
                            guard let self, let session,
                                  snapshot == session.accountSessionSnapshot,
                                  appleEntitlementState == .checking,
                                  !appleRefreshPending else { return }
                            await reconcileEntitlements(waitForExternal: false, includeExternal: false)
                        }
                    }
                    return
                }
                resumeExternalSubscription()
                Task { @MainActor [weak self, weak session] in
                    guard let self, let session,
                          snapshot == session.accountSessionSnapshot else { return }
                    await reconcileEntitlements()
                }
            }
    }

    /// Retire every result captured under the previous Manabi account immediately.
    /// Apple ownership is independent of the Manabi account and is rechecked normally.
    public func invalidateExternalSubscription() {
        externalSubscriptionGeneration &+= 1
        externalSubscriptionTask?.cancel()
        externalSubscriptionTimeoutTask?.cancel()
        externalRefreshPending = false
        externalSubscriptionEnabled = false
        externalEntitlementState = hasExternalSubscriptionProvider ? .checking : .inactive
        // Changing the Manabi account neither invalidates a verified Apple grant
        // nor retires the Apple read already in flight.
        publishCombinedEntitlementState()
        notifyReconciliationWaiters()
    }

    /// Call once the account transition has settled; observation during a transition
    /// must not query the credentials belonging to the departing account.
    public func resumeExternalSubscription() {
        externalSubscriptionEnabled = true
    }

    /// Compatibility for existing onboarding clients. Product metadata is deliberately unused.
    public func refreshIsSubscribed(storeHelper: StoreHelper) {
        Task { @MainActor [weak self] in await self?.reconcileEntitlements() }
    }

    public func reconcileEntitlements() async {
        await reconcileEntitlements(waitForExternal: true, recoverUnfinished: true)
        if !appleRefreshPending {
            await subscriptionRefreshTask?.value
        }
    }

    /// Sample the current StoreKit entitlement through the shared generation fence.
    /// Checkout does not prompt for App Store sync or restart the external account lookup.
    func revalidateAppleOwnershipForPurchase() async -> Bool {
        await reconcileEntitlements(waitForExternal: false, includeExternal: false)
        return !Task.isCancelled && subscriptionPurchaseAllowed
    }

    // Another subscription, even for the same product, does not confirm delivery.
    private func hasDeliveredAppleTransaction(_ transactionID: UInt64) -> Bool {
        !appleRefreshPending && verifiedAppleTransactionIDs.contains(transactionID)
    }

    private func hasActiveVerifiedPurchaseGrace(for transactionID: UInt64) -> Bool {
        recentVerifiedPurchase?.transactionID == transactionID && appleEntitlementState == .active
    }

    private func reconcileAppleDelivery(transactionID: UInt64) async {
        await reconcileEntitlements(waitForExternal: false)
        for delay in deliveryRetryDelaysNanoseconds {
            guard !Task.isCancelled, !hasDeliveredAppleTransaction(transactionID) else { return }
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !hasDeliveredAppleTransaction(transactionID) else { return }
            await reconcileEntitlements(waitForExternal: false, includeExternal: false)
        }
    }

    private func finishUnfinishedAppleTransactions(excluding transactionID: UInt64? = nil) async {
        let generation = subscriptionRefreshGeneration
        guard !Task.isCancelled, !appleRefreshPending,
              appleEntitlementState == .active || appleEntitlementState == .inactive,
              let finishUnfinished = entitlementClient.finishUnfinished,
              unfinishedSweepGeneration != generation else { return }
        unfinishedSweepGeneration = generation
        await finishUnfinished(subscriptionProductIDs) { id, isTerminal in
            guard !Task.isCancelled, !self.appleRefreshPending,
                  self.subscriptionRefreshGeneration == generation, id != transactionID else { return false }
            return isTerminal || self.hasDeliveredAppleTransaction(id)
        }
    }

    private func reconcileEntitlements(
        waitForExternal: Bool,
        includeExternal: Bool = true,
        recoverUnfinished: Bool = false
    ) async {
        guard !Task.isCancelled else { return }
        subscriptionRefreshGeneration &+= 1
        let generation = subscriptionRefreshGeneration
#if DEBUG
        SubscriptionEntitlementDiagnostics.record("reconcile start generation=\(generation)")
#endif
        subscriptionRefreshTask?.cancel()
        // The last verified result stays visible until a fresh result replaces it.
        var externalGeneration: UInt64?
        if includeExternal {
            externalSubscriptionGeneration &+= 1
            externalSubscriptionTask?.cancel()
            externalSubscriptionTimeoutTask?.cancel()
            if !hasExternalSubscriptionProvider {
                externalEntitlementState = .inactive
            }
            externalRefreshPending = externalSubscriptionEnabled && hasExternalSubscriptionProvider
            externalGeneration = externalRefreshPending ? externalSubscriptionGeneration : nil
        }
        appleRefreshPending = true
        publishCombinedEntitlementState()
        notifyReconciliationWaiters()
        let appleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.readAppleEntitlements(generation: generation)
            if recoverUnfinished, generation == self.subscriptionRefreshGeneration {
                await self.finishUnfinishedAppleTransactions()
            }
        }
        // Keep the Apple observer independent of a slow Manabi backend. Both
        // completions are fenced, including callbacks that ignore cancellation.
        subscriptionRefreshTask = appleTask
        if let externalGeneration {
            externalSubscriptionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.readExternalEntitlement(generation: externalGeneration)
            }
            // A provider can ignore cancellation. Retire its generation independently
            // so a stalled request cannot keep Restore or the paywall busy forever.
            externalSubscriptionTimeoutTask = Task { @MainActor [weak self, waitForExternalSubscriptionTimeout] in
                do {
                    try await waitForExternalSubscriptionTimeout()
                } catch { return }
                guard let self, !Task.isCancelled,
                      externalGeneration == externalSubscriptionGeneration, externalRefreshPending else { return }
                externalSubscriptionGeneration &+= 1
                externalSubscriptionTask?.cancel()
                completeExternalEntitlement(.unavailable)
            }
        } else if includeExternal {
            externalSubscriptionTask = nil
        }
        // Wait on state transitions rather than Task.value: cancellation does not
        // unblock a provider that ignores it. A newer reconciliation must be able
        // to release Restore immediately even while an obsolete request is stuck.
        while !Task.isCancelled && isReconciliationPending(waitForExternal: waitForExternal) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                    } else {
                        reconciliationWaiters[waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.reconciliationWaiters.removeValue(forKey: waiterID)?.resume()
                }
            }
        }
    }

    private func isReconciliationPending(waitForExternal: Bool) -> Bool {
        // Transaction acknowledgement waits for Apple specifically. UI callers
        // can finish as soon as either freshly checked source confirms access.
        guard waitForExternal else { return appleRefreshPending }
        if !appleRefreshPending && appleEntitlementState == .active { return false }
        if !externalRefreshPending && externalEntitlementState == .active { return false }
        return appleRefreshPending || externalRefreshPending
    }

    private func notifyReconciliationWaiters() {
        let waiters = reconciliationWaiters.values
        reconciliationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func scheduleSubscriptionRefresh(for entitlements: [SubscriptionEntitlement]) {
        subscriptionBoundaryTask?.cancel()
        subscriptionBoundaryTask = nil
        let current = now()
        guard let deadline = SubscriptionEntitlement.nextRefresh(
            in: entitlements, recognizing: subscriptionProductIDs, after: current
        ) else { return }

        subscriptionBoundaryTask = Task { @MainActor [weak self] in
            // Recompute wall time after sleep and avoid overflowing UInt64 on distant dates.
            while let remaining = self.map({ deadline.timeIntervalSince($0.now()) }), remaining > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(min(remaining, 86_400) * 1_000_000_000))
                } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.subscriptionBoundaryTask = nil
            guard !self.appleRefreshPending else { return }
            await self.reconcileEntitlements(waitForExternal: false, includeExternal: false)
        }
    }

    private func readAppleEntitlements(generation: UInt64) async {
        var entitlements: [SubscriptionEntitlement]?
        var state: SubscriptionEntitlementState
        do {
            let fetched = try await entitlementClient.current()
            entitlements = fetched
            state = SubscriptionEntitlement.state(for: fetched, recognizing: subscriptionProductIDs)
        } catch {
            entitlements = nil
            state = .unavailable
        }
        if generation == subscriptionRefreshGeneration,
           !Task.isCancelled,
           appleEntitlementState == .checking,
           state == .inactive,
           hadPriorPersistedSubscriptionHint,
           !coldLaunchRetryDelaysNanoseconds.isEmpty {
            for delay in coldLaunchRetryDelaysNanoseconds {
                guard generation == subscriptionRefreshGeneration, !Task.isCancelled else { return }
                if delay > 0 {
                    do {
                        try await Task.sleep(nanoseconds: delay)
                    } catch {
                        break
                    }
                }
                guard generation == subscriptionRefreshGeneration, !Task.isCancelled else { return }
                do {
                    let fetched = try await entitlementClient.current()
                    entitlements = fetched
                    state = SubscriptionEntitlement.state(for: fetched, recognizing: subscriptionProductIDs)
                } catch {
                    entitlements = nil
                    state = .unavailable
                }
                if state != .inactive { break }
            }
        }
#if DEBUG
        SubscriptionEntitlementDiagnostics.record("snapshot generation=\(generation) state=\(state) "
            + "applied=\(generation == subscriptionRefreshGeneration && !Task.isCancelled)")
#endif
        guard generation == subscriptionRefreshGeneration, !Task.isCancelled else { return }
        hadPriorPersistedSubscriptionHint = false
        if let entitlements { scheduleSubscriptionRefresh(for: entitlements) }
        let productIDs = subscriptionProductIDs
        let recognizedEntitlements = (entitlements ?? []).filter { productIDs.contains($0.productID) }
        verifiedAppleTransactionIDs = Set(recognizedEntitlements.compactMap(\.verifiedTransactionID))
        if let recent = recentVerifiedPurchase {
            if recent.supersededGeneration == generation {
                state = .active
            } else {
                let currentDate = now()
                let matchingSeen = entitlements?.contains { $0.transactionID == recent.transactionID } ?? false
                if matchingSeen {
                    recentVerifiedPurchase = nil
                } else if entitlements != nil,
                          currentDate < recent.graceDeadline,
                          recent.expirationDate.map({ $0 > currentDate }) ?? true {
                    state = .active
                } else {
                    recentVerifiedPurchase = nil
                }
            }
        }
        appleEntitlementState = state
        appleRefreshPending = false
        // A confirmed Apple product resolves its own pending purchase. Manabi
        // account access can unlock Premium independently of Ask to Buy.
        let verifiedProductIDs = recognizedEntitlements.compactMap(\.verifiedProductID)
        if state == .active {
            purchaseError = nil
            pendingPurchaseProductIDs.subtract(verifiedProductIDs)
            if purchaseState == .pending, pendingPurchaseProductIDs.isEmpty {
                purchaseState = .purchased
            }
        }
        publishCombinedEntitlementState()
        notifyReconciliationWaiters()
    }

    private func readExternalEntitlement(generation: UInt64) async {
        let state: SubscriptionEntitlementState
        do {
            var external = false
            if externalSubscriptionEnabled {
                #if DEBUG
                if lakeKitPretendSubscriptionEnabled {
                    external = true
                } else {
                    external = try await isSubscribedFromElsewhereCallback?(self) ?? false
                }
                #else
                external = try await isSubscribedFromElsewhereCallback?(self) ?? false
                #endif
            }
            state = external ? .active : .inactive
        } catch {
            state = .unavailable
        }
        guard generation == externalSubscriptionGeneration, !Task.isCancelled else { return }
        externalSubscriptionTimeoutTask?.cancel()
        completeExternalEntitlement(state)
    }

    private func completeExternalEntitlement(_ state: SubscriptionEntitlementState) {
        externalEntitlementState = state
        externalRefreshPending = false
        publishCombinedEntitlementState()
        notifyReconciliationWaiters()
    }

    private func publishCombinedEntitlementState() {
        isSubscribedFromElsewhere = externalEntitlementState == .active
        let states = [appleEntitlementState, externalEntitlementState]
        if states.contains(.active) {
            publishEntitlementState(.active)
        } else if appleRefreshPending || externalRefreshPending || states.contains(.checking) {
            publishEntitlementState(.checking)
        } else if states.contains(.unavailable) {
            publishEntitlementState(.unavailable)
        } else {
            publishEntitlementState(.inactive)
        }
    }

    private func publishEntitlementState(_ state: SubscriptionEntitlementState) {
        if state == .active {
            restorePurchasesError = nil
            purchaseError = nil
        }
#if DEBUG
        SubscriptionEntitlementDiagnostics.record("publish generation=\(subscriptionRefreshGeneration) state=\(state)")
#endif
        if !hadPriorPersistedSubscriptionHint || state == .active {
            subscriptionDefaults.set(state == .active, forKey: "LakeKit.isSubscribed")
        }
        subscriptionDefaults.set(isSubscribedFromElsewhere, forKey: "LakeKit.isSubscribedFromElsewhere")
        entitlementState = state
        AdsViewModel.shared.showAds = showAds
        AdsViewModel.shared.isInitialized = isInitialized
    }

    /// All callers join one synchronization and receive its completed error,
    /// independent of any subsequent restore changing the published UI state.
    @discardableResult
    public func restorePurchases() async -> String? {
        if let restorePurchasesTask { return await restorePurchasesTask.value }
        isRestoringPurchases = true
        restorePurchasesError = nil
        let task = Task { @MainActor [weak self] () -> String? in
            guard let self else { return nil }
            let error = await synchronizePurchases()
            restorePurchasesError = error
            isRestoringPurchases = false
            restorePurchasesTask = nil
            return error
        }
        restorePurchasesTask = task
        return await task.value
    }

    private func synchronizePurchases() async -> String? {
        do {
            try await entitlementClient.sync()
            recentVerifiedPurchase = nil
            await reconcileEntitlements(waitForExternal: true)
            if entitlementState != .active && entitlementState != .checking && appleEntitlementState == .inactive {
                for delay in restoreRetryDelaysNanoseconds {
                    guard !Task.isCancelled else { break }
                    if delay > 0 {
                        do {
                            try await Task.sleep(nanoseconds: delay)
                        } catch {
                            break
                        }
                    }
                    guard !Task.isCancelled,
                          entitlementState != .active,
                          entitlementState != .checking,
                          appleEntitlementState == .inactive else { break }
                    await reconcileEntitlements(waitForExternal: false, includeExternal: false)
                }
            }
            await finishUnfinishedAppleTransactions()
            switch entitlementState {
            case .active:
                return nil
            case .inactive:
                return "No active Premium subscription was found. Check that you’re using the App Store account that made the purchase, then try again."
            case .unavailable:
                return "Your purchases were synchronized, but Premium access could not be verified. Please try again."
            case .checking:
                return "Your purchases were synchronized, but Premium verification was interrupted by an account change. Please wait for your account to finish updating, then try again."
            }
        } catch {
            // StoreKit 2 syncs entitlements in the background; if sync() fails or is
            // cancelled while not yet subscribed, still check local currentEntitlements.
            if !isSubscribed {
                await reconcileEntitlements(waitForExternal: true)
                if entitlementState == .active {
                    await finishUnfinishedAppleTransactions()
                    return nil
                }
            }
            if Self.isUserCancelledStoreError(error) {
                return "Restore was cancelled. Please try again to restore your purchases."
            }
            return error.localizedDescription
        }
    }

    private static func isUserCancelledStoreError(_ error: Error) -> Bool {
        if case StoreKitError.userCancelled = error { return true }
        if let skError = error as? SKError, skError.code == .paymentCancelled { return true }
        return false
    }

}

public struct StoreProduct: Identifiable {
    public let id: String
    
    public let isSubscription: Bool
    public let unitsRemaining: Int?
    public let unitsPurchased: Int?
    public let unitsName: String?
    
    public let iconSymbolName: String
    public let buyButtonTitle: String?
    public let badgeText: String?
    
    public let filterPurchase: ((StoreProduct) -> Bool)
    
    public init(
        id: String,
        isSubscription: Bool,
        unitsRemaining: Int? = nil,
        unitsPurchased: Int? = nil,
        unitsName: String? = nil,
        iconSymbolName: String,
        buyButtonTitle: String? = nil,
        badgeText: String? = nil,
        filterPurchase: @escaping ((StoreProduct) -> Bool) = { _ in return true }
    ) {
        self.id = id
        self.isSubscription = isSubscription
        self.unitsRemaining = unitsRemaining
        self.unitsPurchased = unitsPurchased
        self.unitsName = unitsName
        self.iconSymbolName = iconSymbolName
        self.buyButtonTitle = buyButtonTitle
        self.badgeText = badgeText
        self.filterPurchase = filterPurchase
    }
    
    func product(storeHelper: StoreHelper) -> Product? {
        return storeHelper.product(from: id)
    }
}

public struct StoreProductVersions: Identifiable {
    public let product: StoreProduct
    public let referralProduct: StoreProduct
    
    public var id: String {
        return product.id
    }
    
    public enum StoreProductVersion {
        case product
        case referralProduct
    }
    
    public init(
        product: StoreProduct,
        referralProduct: StoreProduct
    ) {
        self.product = product
        self.referralProduct = referralProduct
    }
    
    func selectedProduct(pendingReferralCode: String?) -> StoreProduct {
#if DEBUG
        if let pendingReferralCode, !pendingReferralCode.isEmpty {
            return referralProduct
        }
#endif
        return product
    }
}
