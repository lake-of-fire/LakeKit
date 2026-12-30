import SwiftUI
import StoreHelper
import StoreKit
import CloudKit
import CloudKitSyncMonitor
import SwiftUtilities

public struct PurchaseOptionView: View {
    @ObservedObject public var storeViewModel: StoreViewModel
    public let storeProductVersions: StoreProductVersions
    @Binding public var purchaseState: PurchaseState
    public let maxWidth: CGFloat
    let select: (StoreProduct, Product, Product.SubscriptionOffer?) -> Void

    /// An invocation outside the card has no displayed introductory price.
    public var action: (StoreProduct, Product) -> Void {
        { storeProduct, product in select(storeProduct, product, nil) }
    }
    
    @AppStorage("pendingReferralCode") private var pendingReferralCode: String?
    
    @EnvironmentObject private var storeHelper: StoreHelper
    
    var storeProduct: StoreProduct {
        storeProductVersions.selectedProduct(pendingReferralCode: pendingReferralCode)
    }

    public var body: some View {
        if let product = storeProduct.product(storeHelper: storeHelper) {
            PurchaseOptionVersionView(
                storeViewModel: storeViewModel,
                product: product,
                storeProduct: storeProduct,
                purchaseState: $purchaseState,
                unitsRemaining: storeProduct.unitsRemaining,
                unitsPurchased: storeProduct.unitsPurchased,
                unitsName: storeProduct.unitsName,
                symbolName: storeProduct.iconSymbolName,
                buyTitle: storeProduct.buyButtonTitle,
                maxWidth: maxWidth,
                action: select
            )
            .id(product)
        }
    }
}

/// Ownership comes from the app's reconciled entitlement, while purchase activity
/// continues to come from StoreHelper's purchase result.
enum SubscriptionPurchasePolicy {
    static func presentationState(
        entitlementState: SubscriptionEntitlementState,
        purchaseState: PurchaseState
    ) -> PurchaseState {
        presentationState(
            entitlementState: entitlementState,
            appleEntitlementState: entitlementState,
            externalEntitlementState: .inactive,
            purchaseState: purchaseState,
            isPendingForProduct: true
        )
    }

    static func presentationState(
        entitlementState: SubscriptionEntitlementState,
        appleEntitlementState: SubscriptionEntitlementState,
        externalEntitlementState: SubscriptionEntitlementState,
        purchaseState: PurchaseState,
        isPendingForProduct: Bool = true
    ) -> PurchaseState {
        if purchaseState == .inProgress { return .inProgress }
        if entitlementState == .active
            || appleEntitlementState == .active
            || externalEntitlementState == .active {
            return .purchased
        }
        if purchaseState == .pending && isPendingForProduct { return .pending }
        switch appleEntitlementState {
        case .active:
            return .purchased
        case .inactive:
            switch externalEntitlementState {
            case .active:
                return .purchased
            case .inactive, .unavailable:
                return .notPurchased
            case .checking:
                return .unknown
            }
        case .checking, .unavailable:
            return .unknown
        }
    }
}

fileprivate struct PurchaseOptionVersionView: View {
    @ObservedObject public var storeViewModel: StoreViewModel
    public let product: Product
    public let storeProduct: StoreProduct
    @Binding public var purchaseState: PurchaseState
    public let unitsRemaining: Int?
    public let unitsPurchased: Int?
    public let unitsName: String?
    public let symbolName: String
    public let buyTitle: String?
    public let maxWidth: CGFloat
    let action: (StoreProduct, Product, Product.SubscriptionOffer?) -> Void
    
    @AppStorage("pendingReferralCode") private var pendingReferralCode: String?
    
    //    @ScaledMetric(relativeTo: .caption) private var subtitleWidth = 50
    //    @ScaledMetric(relativeTo: .caption) private var subtitleHeight = 40
    @ScaledMetric(relativeTo: .body) private var buttonIdealWidth = 145
    @ScaledMetric(relativeTo: .body) private var buttonHorizontalPadding = 28
    #if os(iOS)
    @ScaledMetric(relativeTo: .caption2) private var popularBadgeHeight: CGFloat = 20
    #elseif os(macOS)
    @ScaledMetric(relativeTo: .caption2) private var popularBadgeHeight: CGFloat = 18
    #endif

    @Environment(\.isICloudSyncActive) private var isICloudSyncActive: Bool
    @Environment(\.iCloudSyncStateSummary) private var iCloudSyncStateSummary: SyncMonitor.SyncSummaryStatus
    @Environment(\.iCloudSyncError) private var iCloudSyncError: Error?
    @Environment(\.colorScheme) private var colorScheme
    @State private var isPresentingICloudIssue = false
    
    @EnvironmentObject private var storeHelper: StoreHelper
    @State private var availableOffer: Product.SubscriptionOffer?
    @State private var canMakePayments: Bool = false
    @State private var selectionTask: Task<Void, Never>?

    init(
        storeViewModel: StoreViewModel,
        product: Product,
        storeProduct: StoreProduct,
        purchaseState: Binding<PurchaseState>,
        unitsRemaining: Int? = nil,
        unitsPurchased: Int? = nil,
        unitsName: String? = nil,
        symbolName: String,
        buyTitle: String?,
        maxWidth: CGFloat,
        action: @escaping (StoreProduct, Product, Product.SubscriptionOffer?) -> Void
    ) {
        self.storeViewModel = storeViewModel
        self.product = product
        self.storeProduct = storeProduct
        self._purchaseState = purchaseState
        self.unitsRemaining = unitsRemaining
        self.unitsPurchased = unitsPurchased
        self.unitsName = unitsName
        self.symbolName = symbolName
        self.buyTitle = buyTitle
        self.maxWidth = maxWidth
        self.action = action
    }
    
    /// `true` when the current offer represents an actual price discount
    /// (i.e. it is *not* just a free‑trial period).
    private var hasDiscountedPrice: Bool {
        guard let mode = availableOffer?.paymentMode else { return false }
        return mode != .freeTrial
    }
    
    /// Price string shown most prominently (discounted price if applicable).
    private var displayPrice: String {
        if hasDiscountedPrice, let offerPrice = availableOffer?.displayPrice {
            return offerPrice
        }
        return product.displayPrice
    }
    
    private var displayPriceType: String {
        if product.type == .autoRenewable {
            guard let renewalPeriod = product.subscription?.subscriptionPeriod else { return "" }
            if hasDiscountedPrice, let offer = availableOffer,
               offer.paymentMode == .payUpFront || offer.period != renewalPeriod {
                return "for \(periodText(offer.period, product: product))"
            }
            var renewalString = "per "
            if renewalPeriod.value > 1 {
                renewalString += renewalPeriod.value.formatted() + " "
            }
            if #available(iOS 16, macOS 13, *) {
                renewalString += renewalPeriod.unit.formatted(product.subscriptionPeriodUnitFormatStyle)
            } else {
                switch renewalPeriod.unit {
                case .day: renewalString += "day"
                case .week: renewalString += "week"
                case .month: renewalString += "month"
                case .year: renewalString += "year"
                @unknown default: renewalString += "period"
                }
                if renewalPeriod.value > 1 {
                    renewalString += "s"
                }
            }
            return renewalString
        }
        return "one time"
    }
    
    private var displayICloudMessage: String {
        var result = iCloudSyncStateSummary.description
        if let error = iCloudSyncError {
            if let ckError = error as? CKError {
                result += "\n\n\(ckError.localizedDescription) (Error Code \(ckError.errorCode))"
            } else {
                result += "\n\n\(error.localizedDescription)"
            }
        }
        return result
    }
    
    private var unitsLabel: String {
        if product.type == .consumable, let unitsRemaining = unitsRemaining, let unitsPurchased = unitsPurchased, let unitsName = unitsName {
            return "\(unitsRemaining) remaining of \(unitsPurchased) \(unitsName) purchased."
        }
        return ""
    }
    
    private var isUnitsLabelVisible: Bool {
        return storeViewModel.products.contains(where: { !$0.product.isSubscription || !$0.referralProduct.isSubscription })
    }
    
    var body: some View {
        let presentationState = product.type == .autoRenewable
            ? SubscriptionPurchasePolicy.presentationState(
                entitlementState: storeViewModel.entitlementState,
                appleEntitlementState: storeViewModel.effectiveAppleEntitlementState,
                externalEntitlementState: storeViewModel.effectiveExternalEntitlementState,
                purchaseState: purchaseState,
                isPendingForProduct: storeViewModel.isPurchasePending(for: product.id)
            )
            : purchaseState
        let isPurchaseActive = product.type == .autoRenewable
            && (presentationState == .inProgress || presentationState == .pending)

        Button {
            submitAction()
        } label: {
            GroupBox {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Circle()
                            .modifier {
                                if #available(iOS 16, macOS 13, *) {
//                                    $0.fill(Color.accentColor.gradient)
                                    $0.strokeBorder(Color.accentColor.gradient, lineWidth: 2)
                                } else {
//                                    $0.foregroundColor(Color.accentColor)
                                    $0.strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                            .frame(width: 40, height: 40)
                            .overlay {
                                Image(systemName: symbolName)
                                    .font(.system(size: 17))
//                                    .foregroundColor(.white)
                                    .modifier {
                                        if #available(iOS 16, macOS 13, *) {
                                            $0
                                                .foregroundStyle(Color.accentColor.gradient)
                                                .fontWeight(.semibold)
                                        } else {
                                            $0.foregroundColor(Color.accentColor)
                                        }
                                    }
                                    .fixedSize()
                            }
                            .clipShape(Circle())
                            .fixedSize()
                        Spacer()
                            .frame(minWidth: 4, idealWidth: 10)
                        
                        VStack(spacing: 0) {
                            // Original price with strikethrough when a discounted offer exists
                            if hasDiscountedPrice {
                                Text(product.displayPrice)
                                    .font(.caption2)
                                    .strikethrough()
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            
                            // Main (possibly discounted) price
                            Text(displayPrice)
                                .font(.headline)
                                .bold()
                                .fixedSize(horizontal: false, vertical: true)
                            
                            // Renewal / one‑time descriptor
                            Text(displayPriceType)
                                .multilineTextAlignment(.center)
//                                .foregroundColor(.secondary)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                    
                    if let subtitle = offerSubtitle {
                        Text(subtitle)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.secondary)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 4)
                    }
                    
                    if buyTitle != nil {
                        Text(product.displayName)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .lineLimit(9001)
                            .padding(.horizontal, 5)
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    
                    //                        Text(product.description)
                    //                            .font(.caption)
                    //                            .multilineTextAlignment(.center)
                    //                            .lineLimit(9001)
                    //                            .foregroundColor(.secondary)
                    //                            .fixedSize(horizontal: false, vertical: true)
                    //                            .padding(.vertical, 12)
                    
                    if product.type == .autoRenewable, [PurchaseState.purchased, .pending, .inProgress].contains(presentationState) {
                        if presentationState == .inProgress {
                            ProgressView()
                            //                                    .padding()
                        } else {
                            Text(presentationState.shortDescription())
                                .bold()
                                .italic()
                                .foregroundColor(.primary)
                                .padding()
                        }
                    } else {
                        VStack(spacing: 5) {
                            Group {
#if os(iOS)
                                //                            Text(buyTitle ?? product.displayName)
                                Text("Unlock")
                                    .font(.headline)
                                    .multilineTextAlignment(.center)
                                    .foregroundColor(.white)
//                                    .padding(.horizontal, buttonHorizontalPadding)
                                    .padding(.vertical, 12)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity)
                                    .background(
                                        Capsule()
                                            .foregroundColor(Color.accentColor)
                                    )
                                    .conditionalEffect(
                                        .repeat(
                                            .shine.delay(0.75),
                                            every: 4
                                        ),
                                        condition: true
                                    )
#else
                                Button {
                                    submitAction()
                                } label: {
                                    //                                Text(buyTitle ?? product.displayName)
                                    Text("Unlock")
                                        .fontWeight(.semibold)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!canMakePayments)
                                .padding(.bottom, unitsLabel.isEmpty ? 4 : 0)
#endif
                            }
                            .padding(.top, 10)

                            if isUnitsLabelVisible {
                                Text(unitsLabel)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .frame(minHeight: 24)
                                    .padding(.bottom, unitsLabel.isEmpty ? 4 : 6)
                            } else {
                                Text("Unlocks all features")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
#if os(macOS)
                .padding(6)
#endif
            }
            .frame(idealWidth: buttonIdealWidth)
            .fixedSize()
            .overlay(alignment: .top) {
                if let badgeText = storeProduct.badgeText {
                    ZStack {
                        Text(badgeText)
                            .font(.caption2)
                            .fontWeight(.heavy)
                            .textCase(.uppercase)
                            .foregroundColor(.white)
                            .shadow(radius: 3)
                            .padding(.horizontal, 10)
                            .frame(minHeight: popularBadgeHeight)
                    }
                    .background(
                        Capsule()
                            .modifier {
                                if #available(iOS 16, macOS 13, *) {
                                    $0.fill(Color.green.gradient)
                                } else {
                                    $0.foregroundColor(Color.green)
                                }
                            }
                    )
                    .offset(y: -popularBadgeHeight / 2)
                }
            }
            .padding(.top, popularBadgeHeight / 2) // So badge doesn’t get clipped
#if os(iOS)
            .modifier {
                if #available(iOS 16, macOS 13, *), colorScheme == .light {
                    $0.backgroundStyle(Color.systemBackground)
                } else { $0 }
            }
#endif
        }
        .buttonStyle(.plain)
        //            .backgroundStyle(.secondary)
        //            .foregroundStyle(.primary)
        //            .frame(idealWidth: buttonIdealWidth)
        //        }
        //        .frame(maxWidth: maxWidth)
        //        .buttonBorderShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        //        .buttonStyle(.borderless)
        .disabled(!canMakePayments || selectionTask != nil || presentationState == .purchased || presentationState == .unknown || isPurchaseActive)
        //        .overlay(
        //            RoundedRectangle(cornerRadius: 12)
        //                .inset(by: 5) // inset value should be same as lineWidth in .stroke
        //                .stroke(Color.accentColor, lineWidth: 2)
        //        )
        //        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        //        .clipped()
        //        .buttonBorderShape(.roundedRectangle)
        //        .border(Color.accentColor, width: 2)
        .task(id: storeViewModel.subscriptionOfferRevision) { @MainActor in
            canMakePayments = false
            let offer = await product.subscription?.automaticIntroductoryOffer
            guard !Task.isCancelled else { return }
            availableOffer = offer
            canMakePayments = AppStore.canMakePayments
            await refreshNonSubscriptionPurchaseState()
        }
        .onDisappear {
            selectionTask?.cancel()
            selectionTask = nil
        }
        .onChange(of: storeHelper.purchasedProducts) { _ in
            Task { @MainActor in
                await refreshNonSubscriptionPurchaseState()
            }
        }
        .alert("iCloud Sign-in Required for Pay As You Go", isPresented: $isPresentingICloudIssue, actions: {
            Button("I'll Verify iCloud Sign-in") { }
            Button("I'll Wait for iCloud Sync") { }
        }, message: {
            if iCloudSyncStateSummary == .notStarted {
                Text("You may be signed into iCloud, but iCloud synchronization has not started yet. Please verify that you are signed into iCloud, otherwise your Pay As You Go tokens purchase may be lost in the event of a device issue without a backup.\n\nIf you do not want to use iCloud, you may instead purchase a subscription which does not require iCloud.")
            } else {
                Text("Please sign into iCloud, or try a Monthly Savings subscription to get tokens without needing iCloud.\n\n(iCloud issue description: \(iCloudSyncStateSummary.description). \(displayICloudMessage))")
            }
        })
    }

    @MainActor
    private func refreshNonSubscriptionPurchaseState() async {
        // StoreHelper 2.x may fall back to a stale StoreKit 1 subscription receipt.
        // Subscription cards observe the canonical entitlement instead.
        guard product.type != .autoRenewable else { return }
        let initialState = purchaseState
        guard initialState != .inProgress, initialState != .pending else { return }
        let isPurchased = (try? await storeHelper.isPurchased(product: product)) ?? false
        guard !Task.isCancelled, purchaseState == initialState else { return }
        purchaseState = isPurchased ? .purchased : .notPurchased
    }
    
    private var offerSubtitle: String? {
        guard let offer = availableOffer, let subscription = product.subscription else { return nil }
        let renewal = "\(product.displayPrice) every \(periodText(subscription.subscriptionPeriod, product: product))"
        switch offer.paymentMode {
        case .payAsYouGo:
            let payments = offer.periodCount == 1 ? "First payment" : "First \(offer.periodCount) payments"
            return "\(payments), then \(renewal)"
        case .payUpFront:
            return "Paid up front, then \(renewal)"
        case .freeTrial:
            return "Free for \(periodText(offer.period, product: product)), then \(renewal)"
        default:
            return nil
        }
    }

    private func periodText(_ period: Product.SubscriptionPeriod, product: Product) -> String {
        var format = product.subscriptionPeriodFormatStyle
        format.style = .wide
        format.locale = .current
        return period.formatted(format)
    }
    
    func submitAction() {
        guard selectionTask == nil, canMakePayments else { return }
        let displayed = availableOffer
        if product.type == .autoRenewable, storeViewModel.ukSubscriptionTerms != nil {
            // Reserve the paywall synchronously. The checkout owns the prerequisite
            // and revalidation so another card cannot win a race between taps.
            action(storeProduct, product, displayed)
            return
        }
        selectionTask = Task { @MainActor in
            defer { if !Task.isCancelled { selectionTask = nil } }
            guard await storeViewModel.satisfyingPrerequisite(), !Task.isCancelled else { return }
            if let subscription = product.subscription {
                let current = await subscription.automaticIntroductoryOffer
                guard !Task.isCancelled else { return }
                guard current == displayed else {
                    availableOffer = current
                    storeViewModel.purchaseError = "Your offer changed. Check the updated price and select a plan again."
                    return
                }
            }
            isPresentingICloudIssue = (product.type == .consumable) && !isICloudSyncActive && iCloudSyncStateSummary != .notStarted && iCloudSyncStateSummary != .succeeded
            if (product.type == .autoRenewable) || isICloudSyncActive {
                action(storeProduct, product, displayed)
            }
        }
    }
}

fileprivate extension Color {
    static var gold: Color {
        //        get { return UIColor(red: 255/255, green: 243/255, blue: 117/255, alpha: 1) }
        Color(red: 254.0/255, green: 180.0/255, blue: 0.0/255)
        //        get { return UIColor(red: 236/255, green: 180/255, blue: 71/255, alpha: 1) }
        //        get { return UIColor(red: 175/255, green: 153/255, blue: 91/255, alpha: 1) }
    }
}
