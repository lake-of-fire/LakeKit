import SwiftUI
import SwiftUtilities
import StoreHelper
import StoreKit
//import Collections
import Pow

// MARK: - Equalizing purchase option heights
private struct PurchaseOptionsHeightKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct UniformHeightHStack<Content: View>: View {
    @Binding var maxHeight: CGFloat
    let content: () -> Content
    
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            content()
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: PurchaseOptionsHeightKey.self, value: proxy.size.height)
        })
        .onPreferenceChange(PurchaseOptionsHeightKey.self) { height in
            if height > maxHeight { maxHeight = height }
        }
        .frame(height: maxHeight)
    }
}


public extension View {
    func storeSheet(isPresented: Binding<Bool>) -> some View {
        self.modifier(StoreSheetModifier(isPresented: isPresented))
    }
}

fileprivate struct StoreViewForSheet: View {
    @Binding var isPresented: Bool
    @EnvironmentObject private var storeViewModel: StoreViewModel
    @Environment(\.dismiss) var dismiss
    
    @State private var isRestoringPurchases = false
    
    var body: some View {
#if os(iOS)
        StoreView(isPresented: $isPresented, storeViewModel: storeViewModel)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DismissButton {
                        dismiss()
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: storeViewModel.isSubscribed) { isSubscribed in
                if isSubscribed {
                    dismiss()
                    Task { @MainActor in
                        if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene {
                            if #available(iOS 18, *) {
                                AppStore.requestReview(in: scene)
                            } else {
                                SKStoreReviewController.requestReview(in: scene)
                            }
                        }
                    }
                }
            }
#elseif os(macOS)
        StoreView(isPresented: $isPresented, storeViewModel: storeViewModel)
            .padding(.top, 10)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .frame(minWidth: 500, idealWidth: 600, minHeight: 400, idealHeight: 760)
            .onChange(of: storeViewModel.isSubscribed) { isSubscribed in
                if isSubscribed {
                    dismiss()
                }
            }
#endif
    }
}

public struct StoreSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    
    public func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented) {
#if os(iOS)
                NavigationView {
                    StoreViewForSheet(isPresented: $isPresented)
                }
                .navigationViewStyle(.stack)
#else
                if #available(macOS 13, *) {
                    NavigationStack {
                        StoreViewForSheet(isPresented: $isPresented)
                    }
                } else {
                    NavigationView {
                        StoreViewForSheet(isPresented: $isPresented)
                    }
                }
#endif
            }
    }
}

struct FAQDisclosureGroup: View {
    let question: String
    let answer: String
    
    @State private var isExpanded = false
    
    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack {
                Text(answer)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text("\(question)")
                .font(.headline)
                .bold()
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onTapGesture(count: 1) {
            withAnimation { isExpanded.toggle() }
        }
    }
}

struct StudentDiscountDisclosureGroup<Content: View>: View {
    @Binding var isExpanded: Bool
    let discountView: Content
    
    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            discountView
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Subsidized pricing for equal access", systemImage: "info.circle.fill")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("Student & Low-Income Discounts") // \(Image(systemName: "chevron.right"))")
                        .font(.headline)
                        .bold()
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundColor(.accentColor)
            .background(.secondary.opacity(0.0000000001))
        }
        .onTapGesture(count: 1) {
            withAnimation { isExpanded.toggle() }
        }
    }
    
    public init(isExpanded: Binding<Bool>, discountView contentBuilder: () -> Content) {
        _isExpanded = isExpanded
        discountView = contentBuilder()
    }
}

fileprivate struct ViewStudentDiscountButton: View {
    @Binding var isStudentDiscountExpanded: Bool
    let scrollValue: ScrollViewProxy
    
    var body: some View {
        Button {
            isStudentDiscountExpanded = true
            withAnimation {
                scrollValue.scrollTo("education-discount", anchor: .top)
            }
        } label: {
            (Text("Student & low-income discounts") + Text("  \(Image(systemName: "chevron.right.circle.fill"))"))
            //                .font(.callout)
                .bold()
                .lineLimit(9001)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            //                .padding(5)
        }
        //        .buttonStyle(.bordered)
        .buttonStyle(.borderless)
#if os(iOS)
        .modifier {
            if #available(iOS 15, macOS 14, *) {
                $0.buttonBorderShape(.capsule)
            } else { $0 }
        }
#endif
    }
}

fileprivate struct AddReferralCodeButton: View {
    @AppStorage("pendingReferralCode") private var pendingReferralCode: String?
    @EnvironmentObject private var storeViewModel: StoreViewModel
    
    @State private var referralCodeInput: String = ""
    @State private var showingReferralAlert: Bool = false
    @State private var referralStatusMessage: String?
    @State private var referralStatusErrorMessage: String?
    @State private var referralCodeToValidate: String?
    
    var body: some View {
        VStack {
            Button {
                showingReferralAlert = true
            } label: {
                (Text("Have a referral code?") + Text("  \(Image(systemName: "chevron.right.circle.fill"))"))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .controlSize(.small)
            .alert("Enter Referral Code", isPresented: $showingReferralAlert) {
                TextField("Referral Code", text: $referralCodeInput)
#if os(iOS)
                    .textInputAutocapitalization(.characters)
#endif
                    .autocorrectionDisabled(true)
                Button("OK") {
                    referralCodeToValidate = referralCodeInput.lowercased()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Enter your referral code to apply it to your purchase.")
            }
            .onChange(of: referralCodeToValidate) { newValue in
                guard let code = newValue?.lowercased(), !code.isEmpty else {
                    referralStatusErrorMessage = nil
                    return
                }
                Task { @MainActor in
                    do {
                        try await storeViewModel.reserveReferralCodeForPurchase(code, StoreViewModel.getOrCreateAppAccountToken())
                        pendingReferralCode = code
                        referralStatusErrorMessage = nil
                    } catch {
                        referralStatusErrorMessage = "Cannot use referral code \"\(code.uppercased())\"."
                    }
                }
            }
            .task(id: pendingReferralCode) { @MainActor in
                refreshMessage()
            }
            
            Group {
                if let message = referralStatusMessage {
                    Text(message)
                        .foregroundColor(.primary)
                    //                    .padding(.top, 4)
                }
                if let errorMessage = referralStatusErrorMessage {
                    Text(errorMessage)
                        .foregroundColor(.red)
                    //                    .padding(.top, 4)
                }
            }
            .font(.footnote)
            .modifier {
                if #available(iOS 16, macOS 14, *) {
                    $0.fontWeight(.semibold)
                } else { $0 }
            }
            .multilineTextAlignment(.center)
        }
    }
    
    @MainActor
    private func refreshMessage() {
        if let code = pendingReferralCode, !code.isEmpty {
            referralStatusMessage = "✔️ Referral code \"\(code.uppercased())\" is active!"
        } else {
            referralStatusMessage = nil
        }
    }
}

fileprivate struct PrimaryTestimonialView: View {
    @ObservedObject var storeViewModel: StoreViewModel
    
    @ScaledMetric private var laurelHeight: CGFloat = 75
    @ScaledMetric private var awardImageHeight: CGFloat = 36
    enum LaurelSide {
        case left
        case right
        
        var imageSuffix: String {
            switch self {
            case .left: return "Left"
            case .right: return "Right"
            }
        }
    }
    
    @ViewBuilder
    func laurelImage(side: LaurelSide) -> some View {
        Image("Laurel \(side.imageSuffix)", bundle: Bundle.module)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
        //            .frame(height: height)
            .foregroundStyle(.secondary)
            .frame(height: laurelHeight)
    }
    
    var body: some View {
        if let awardTestimonial = storeViewModel.awardTestimonial {
            VStack(alignment: .center) {
                if let awardTitle = storeViewModel.awardTitle, let awardImage = storeViewModel.awardImage {
                    HStack(alignment: .center, spacing: 0) {
                        Spacer(minLength: 0)
                        laurelImage(side: .left)
                            .padding(.trailing, 2)
                        
                        VStack(alignment: .center) {
                            Text(awardTitle)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            
                            if let awardLink = storeViewModel.awardLink {
                                Link(destination: awardLink) {
                                    awardImage
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(maxHeight: awardImageHeight)
                                }
                            } else {
                                awardImage
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(maxHeight: awardImageHeight)
                            }
                        }
                        .foregroundStyle(.primary)
                        
                        laurelImage(side: .right)
                            .padding(.leading, 2)
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 8)
                }
                if let awardLink = storeViewModel.awardLink {
                    Link(destination: awardLink) {
                        Text("“\(awardTestimonial)”") + Text("  \(Image(systemName: "chevron.right"))")
                    }
                    .modifier {
                        if #available(iOS 16, macOS 13, *) {
                            $0.italic()
                        } else { $0 }
                    }
                    .font(.footnote)
                    .foregroundStyle(.primary)
                } else {
                    Text("“\(awardTestimonial)”")
                        .italic()
                        .font(.subheadline)
                }
            }
        }
    }
}

fileprivate struct QuestionsAndAnswersView: View {
    @ObservedObject var storeViewModel: StoreViewModel
    
    var body: some View {
        GroupBox {
            VStack(spacing: 12) {
                HStack {
                    Text("Q&A")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                ForEach(storeViewModel.faq.elements, id: \.key) { q, a in
                    FAQDisclosureGroup(question: q, answer: a)
                }
            }
            .padding(10)
        }
    }
}

fileprivate struct StoreFooterView: View {
    @ObservedObject var storeViewModel: StoreViewModel
    
    var body: some View {
        if let chatURL = storeViewModel.chatURL {
            GroupBox {
                Text("Got a question? Need help?")
                    .font(.headline)
                Link(destination: chatURL) { Label("Chat With Team", systemImage: "message.circle") }
                    .font(.subheadline)
                    .padding(.top, 8)
            }
            .padding(.top, 8)
        }
        
        RestorePurchasesButton()
            .buttonStyle(.clearBordered)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

        HStack(spacing: 20) {
            Link("Terms of Service", destination: storeViewModel.termsOfService)
            //                        .frame(maxWidth: .infinity)
            Divider()
            Link("Privacy Policy", destination: storeViewModel.privacyPolicy)
            //                        .frame(maxWidth: .infinity)
        }
        .tint(.secondary)
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 10)
    }
}

struct FreeTierDisclosureGroup<Content: View>: View {
    let content: Content
    
    @State private var isExpanded = false
    
    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            content
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Use without payment", systemImage: "info.circle.fill")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("Free Tier") // \(Image(systemName: "chevron.right"))")
                        .font(.headline)
                        .bold()
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundColor(.accentColor)
            .background(.secondary.opacity(0.0000000001))
        }
        .onTapGesture(count: 1) {
            withAnimation { isExpanded.toggle() }
        }
    }
    
    public init(content contentBuilder: () -> Content) {
        content = contentBuilder()
    }
}

/// A pending entitlement can resolve to a subscriber and dismiss the sheet.
struct PaywallImpression {
    private var reported = false
    private var hasAppeared = false

    /// A full-screen review can make the paywall disappear and reappear.
    /// Only a new paywall presentation should reset errors.
    mutating func beginPresentation() -> Bool {
        guard !hasAppeared else { return false }
        hasAppeared = true
        return true
    }

    mutating func shouldReport(isPresented: Bool, entitlement: SubscriptionEntitlementState) -> Bool {
        guard isPresented, entitlement == .inactive, !reported else { return false }
        reported = true
        return true
    }
}

public struct StoreView: View {
    @Binding public var isPresented: Bool
    @ObservedObject public var storeViewModel: StoreViewModel
    
    @AppStorage("pendingReferralCode") private var pendingReferralCode: String?
    
    @ScaledMetric(relativeTo: .title2) private var storeWidth = 666
    @ScaledMetric(relativeTo: .title2) private var storeHeight = 590
    
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif
    
    @EnvironmentObject private var storeHelper: StoreHelper
    
    @State private var isPresentingTokenLimitError = false
    @State private var isStudentDiscountExpanded = false
    @State private var purchaseOptionsMaxHeight: CGFloat = 0
    @State private var isRetryingProducts = false
    @State private var impression = PaywallImpression()
    @StateObject private var checkout = SubscriptionCheckout()
    
    public var productGridColumns: [GridItem] {
#if os(iOS)
        if horizontalSizeClass == .compact {
            return [GridItem(.adaptive(minimum: 150), spacing: 10)]
        }
#endif
        return [GridItem(.adaptive(minimum: 180), spacing: 5), GridItem(.adaptive(minimum: 180), spacing: 5)]
    }
    
    var secondaryHorizontalPadding: CGFloat {
#if os(iOS)
        return horizontalSizeClass == .compact ? 4 : 40
#else
        return 40
#endif
    }
    
    private func storeOptionsMaxWidth(geometrySize: CGSize) -> CGFloat {
        return max(0, geometrySize.width - 10)
    }
    
    private func componentMaxWidth(geometrySize: CGSize) -> CGFloat {
        return geometrySize.width
    }
    
    @ViewBuilder private var headlineView: some View {
        Group {
            Text(storeViewModel.headline)
                .font(.title)
                .bold()
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = storeViewModel.purchaseEnvironmentNotice, !notice.isEmpty {
                Text(notice)
                    .foregroundColor(.red)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, secondaryHorizontalPadding)
                    .accessibilityIdentifier("purchase-environment-notice")
            }
            Text(storeViewModel.subheadline)
                .foregroundColor(.secondary)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, secondaryHorizontalPadding)
        }
        .padding(.horizontal)
    }
    
    @ViewBuilder private var entitlementUnavailableBanner: some View {
        if storeViewModel.entitlementState != .active,
           storeViewModel.appleEntitlementState == .unavailable
            || storeViewModel.externalEntitlementState == .unavailable
            || storeViewModel.entitlementState == .unavailable {
            let message: String = {
                if storeViewModel.appleEntitlementState == .unavailable,
                   storeViewModel.externalEntitlementState == .unavailable {
                    return "Unable to verify your App Store and Manabi account subscriptions right now. Please check your connection and retry."
                }
                if storeViewModel.appleEntitlementState == .unavailable {
                    return "Unable to verify your App Store subscription right now. Please check your connection and retry."
                }
                if storeViewModel.externalEntitlementState == .unavailable,
                   storeViewModel.effectiveAppleEntitlementState == .inactive {
                    return "Unable to verify your Manabi account subscription right now. You can still subscribe with Apple below, or retry verification."
                }
                return "Unable to verify your subscription status right now. Please retry."
            }()
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Retry") {
                    Task { @MainActor in
                        await storeViewModel.reconcileEntitlements()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(storeViewModel.entitlementState == .checking)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder private var purchaseErrorBanner: some View {
        if !storeViewModel.isSubscribed, let message = storeViewModel.purchaseError {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    storeViewModel.purchaseError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .accessibilityLabel("Dismiss error")
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.red.opacity(0.12))
            )
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
        }
    }

    private func hasLoadedProducts(for storeProductVersions: [StoreProductVersions]) -> Bool {
        storeProductVersions.contains { versions in
            versions.selectedProduct(pendingReferralCode: pendingReferralCode).product(storeHelper: storeHelper) != nil
        }
    }

    private func retryLoadingProducts(rebuildCaches: Bool) {
        guard let productIds = storeHelper.productIds, !productIds.isEmpty else {
            isRetryingProducts = false
            return
        }
        isRetryingProducts = true
        storeHelper.refreshProductsFromAppStore(rebuildCaches: rebuildCaches)
    }

    @ViewBuilder private func purchaseOptionsOrFallback(
        storeProductVersions: [StoreProductVersions],
        maxWidth: CGFloat
    ) -> some View {
        if hasLoadedProducts(for: storeProductVersions) {
            purchaseOptionsGrid(
                storeProductVersions: storeProductVersions,
                maxWidth: maxWidth
            )
            .frame(maxWidth: maxWidth)
        } else if isRetryingProducts || storeHelper.isRefreshingProducts {
            ProgressView("Loading subscription options…")
                .padding(.vertical, 16)
        } else {
            VStack(spacing: 8) {
                Text("Unable to load subscription options from the App Store.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry") {
                    retryLoadingProducts(rebuildCaches: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder private func primaryPurchasingView(geometry: GeometryProxy, scrollValue: ScrollViewProxy) -> some View {
        VStack {
            VStack {
                Text(storeViewModel.productGroupHeading)
                    .font(.callout)
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
                
                entitlementUnavailableBanner
                purchaseErrorBanner
                    .id("purchase-error")
                    .onChange(of: checkout.review == nil ? storeViewModel.purchaseError : nil) { message in
                        // Student plans are below the main error banner. Wait
                        // until the review releases the paywall before scrolling.
                        guard message != nil, !storeViewModel.isSubscribed else { return }
                        scrollValue.scrollTo("purchase-error", anchor: .top)
                    }

                purchaseOptionsOrFallback(
                    storeProductVersions: storeViewModel.products,
                    maxWidth: storeOptionsMaxWidth(geometrySize: geometry.size)
                )
                .padding(.bottom, 10)

                if storeViewModel.hasPendingPurchase, !storeViewModel.isSubscribed {
                    VStack(spacing: 6) {
                        if storeViewModel.effectiveAppleEntitlementState == .checking {
                            ProgressView("Checking purchase status…")
                        } else {
                            if storeViewModel.effectiveAppleEntitlementState == .unavailable {
                                Text("Your purchase could not be verified. Please try again.")
                            } else {
                                Text("If your request was declined or expired, check its status before trying again.")
                            }
                            Button("Check Purchase Status") {
                                Task { @MainActor in await storeViewModel.checkPendingPurchase() }
                            }
                            .disabled(storeViewModel.purchaseState == .inProgress)
                        }
                    }
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }
                
                if let productGroupSubtitle = storeViewModel.productGroupSubtitle, !productGroupSubtitle.isEmpty {
                    Text(productGroupSubtitle)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                
                if storeViewModel.awardTestimonial != nil {
                    ViewStudentDiscountButton(
                        isStudentDiscountExpanded: $isStudentDiscountExpanded,
                        scrollValue: scrollValue
                    )
                }
#if DEBUG
                AddReferralCodeButton()
                    .padding(.top, 3)
#endif
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 16)
        }
        .background {
            //            Color.systemGroupedBackground.opacity(0.8)
            Rectangle()
#if os(iOS)
                .modifier {
                    if #available(iOS 16, macOS 13, *) {
                        $0.fill(Color.systemGroupedBackground.opacity(0.65).gradient)
                    } else {
                        $0.fill(Color.systemGroupedBackground.opacity(0.65))
                    }
                }
#elseif os(macOS)
                .fill(Color.gray.opacity(0.15))
            //            Color.gray.opacity(0.15)
#endif
        }
    }
    
    private func purchaseOptionsGrid(
        storeProductVersions: [StoreProductVersions],
        maxWidth: CGFloat
    ) -> AnyView {
        if #available(iOS 16, macOS 13, *) {
            return AnyView(ViewThatFits {
                ForEach(PurchaseOptionsLayout.allCases, id: \.self) { layout in
                    purchaseOptionsCandidate(
                        layout: layout,
                        storeProductVersions: storeProductVersions,
                        maxWidth: maxWidth
                    )
                }
            }.frame(maxWidth: maxWidth))
        } else {
            return AnyView(UniformHeightHStack(maxHeight: $purchaseOptionsMaxHeight) {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(alignment: .top, spacing: 10) {
                        purchaseOptions(
                            storeProductVersions: storeProductVersions,
                            maxWidth: maxWidth
                        )
                    }
                    Spacer(minLength: 0)
                }
            })
        }
    }

    private enum PurchaseOptionsLayout: CaseIterable {
        case wide
        case compact
        case vertical
    }

    @ViewBuilder private func purchaseOptionsCandidate(
        layout: PurchaseOptionsLayout,
        storeProductVersions: [StoreProductVersions],
        maxWidth: CGFloat
    ) -> some View {
        switch layout {
        case .wide:
            UniformHeightHStack(maxHeight: $purchaseOptionsMaxHeight) {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(alignment: .top, spacing: 20) {
                        purchaseOptions(
                            storeProductVersions: storeProductVersions,
                            maxWidth: maxWidth
                        )
                    }
                    .fixedSize()
                    Spacer(minLength: 0)
                }
            }
        case .compact:
            UniformHeightHStack(maxHeight: $purchaseOptionsMaxHeight) {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(alignment: .top, spacing: 10) {
                        purchaseOptions(
                            storeProductVersions: storeProductVersions,
                            maxWidth: maxWidth
                        )
                    }
                    .fixedSize()
                    Spacer(minLength: 0)
                }
            }
        case .vertical:
            UniformHeightHStack(maxHeight: $purchaseOptionsMaxHeight) {
                VStack(alignment: .center) {
                    purchaseOptions(
                        storeProductVersions: storeProductVersions,
                        maxWidth: maxWidth
                    )
                }
                .fixedSize()
            }
        }
    }
    
    @ViewBuilder private func purchaseOptions(
        storeProductVersions: [StoreProductVersions],
        maxWidth: CGFloat
    ) -> some View {
        ForEach(storeProductVersions) { (storeProductVersions: StoreProductVersions) in
            productOptionView(
                storeProductVersions: storeProductVersions,
                maxWidth: maxWidth
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    
    public var body: some View {
        // FIXME:
        GeometryReader { geometry in
            ScrollViewReader { scrollValue in
                ScrollView {
                    VStack(spacing: 10) {
                        headlineView
                        
                        primaryPurchasingView(geometry: geometry, scrollValue: scrollValue)
                        
                        Group {
                            PrimaryTestimonialView(storeViewModel: storeViewModel)
                                .padding(.horizontal, secondaryHorizontalPadding)
                            
                            Divider()

                            GroupBox {
                                StudentDiscountDisclosureGroup(
                                    isExpanded: $isStudentDiscountExpanded,
                                    discountView: {
                                        VStack {
                                            Text("Students and those who cannot afford the full-price rates are welcome to a special discount. The low-income discount requires that you cannot afford the regular price.\n\nThis discount is subsidized by customers who pay the regular price. It is thanks to our regular customers that this discount is possible.")
                                                .font(.subheadline)
                                                .padding()
                                                .multilineTextAlignment(.leading)
                                                .lineLimit(9001)
                                                .fixedSize(horizontal: false, vertical: true)
                                            
                                            purchaseOptionsOrFallback(
                                                storeProductVersions: storeViewModel.studentProducts,
                                                maxWidth: storeOptionsMaxWidth(geometrySize: geometry.size)
                                            )
                                            
#if DEBUG
                                            AddReferralCodeButton()
                                                .padding(.top, 16)
#endif
                                        }
                                        .padding(.top, 5)
                                    })
                            }
                            .id("education-discount")
                            
                            if let freeTierExplanation = storeViewModel.freeTierExplanation {
                                GroupBox {
                                    FreeTierDisclosureGroup {
                                        VStack {
                                            Text(freeTierExplanation)
                                                .font(.subheadline)
                                                .padding()
                                                .fixedSize(horizontal: false, vertical: true)
                                            // TODO: show links to other apps here too
                                        }
                                    }
                                }
                            }
                            Divider()
                            VStack(alignment: .leading, spacing: 15) {
                                ForEach(storeViewModel.benefits, id: \.self) { benefit in
                                    Text(Image(systemName: "checkmark.circle.fill"))
                                        .bold()
                                        .foregroundColor(.green)
                                    + Text(" ")
                                    + Text(.init(benefit))
                                }
                            }
                            .font(.callout)
                            .padding(.top, 5)
                            .padding(.horizontal, secondaryHorizontalPadding)
                            
                            QuestionsAndAnswersView(storeViewModel: storeViewModel)
                                .padding(.top, 10)
                            
                            StoreFooterView(storeViewModel: storeViewModel)
                        }
                        .padding(.horizontal)
                        Spacer()
                    }
                    .padding(.bottom)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { checkout.review != nil },
            set: { if !$0 { checkout.cancel() } }
        )) {
            SubscriptionReviewView(checkout: checkout, store: storeViewModel)
        }
        .overlay {
            if checkout.checking && checkout.review == nil {
                VStack(spacing: 12) {
                    ProgressView("Checking subscription…")
                    Button("Cancel", role: .cancel) { checkout.cancel() }
                }
                .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .task {
            guard storeViewModel.ukSubscriptionTerms != nil else { return }
            for await _ in Storefront.updates {
                guard !Task.isCancelled else { return }
                checkout.cancel()
                retryLoadingProducts(rebuildCaches: true)
            }
        }
        .onChange(of: pendingReferralCode) { _ in checkout.cancel() }
        .onChange(of: isPresented) { presented in
            if !presented {
                checkout.cancel()
                impression = PaywallImpression()
            }
        }
        .onDisappear {
            // A full-screen presentation can hide its presenting paywall.
            if checkout.review == nil || !isPresented { checkout.cancel() }
        }
        .onReceive(storeHelper.$products.dropFirst()) { _ in
            isRetryingProducts = false
        }
        .onChange(of: storeViewModel.entitlementState) { _ in
            reportPaywallIfEligible()
        }
        .onAppear {
            reportPaywallIfEligible()
            guard impression.beginPresentation() else { return }
            if !storeViewModel.isRestoringPurchases {
                storeViewModel.restorePurchasesError = nil
            }
            if storeViewModel.purchaseState != .inProgress {
                storeViewModel.purchaseError = nil
            }
        }
        .task { @MainActor in
            if !storeHelper.hasProducts && !storeHelper.isRefreshingProducts {
                retryLoadingProducts(rebuildCaches: false)
            }
            guard !storeViewModel.isSubscribed,
                  !storeViewModel.isRestoringPurchases,
                  storeViewModel.purchaseState != .inProgress,
                  !storeViewModel.appleRefreshPending,
                  !storeViewModel.externalRefreshPending else { return }
            await storeViewModel.reconcileEntitlements()
        }
        .task(id: storeViewModel.isSubscribed) { @MainActor in
            if storeViewModel.isSubscribed {
                isPresented = false
            }
        }
    }
    
    //    private var productOptionFrameMaxWidth: CGFloat? {
    //#if os(iOS)
    //        if horizontalSizeClass == .compact {
    //            return nil
    //        } else { }
    //#endif
    //        return .infinity
    //    }
    
    private func reportPaywallIfEligible() {
        if impression.shouldReport(isPresented: isPresented, entitlement: storeViewModel.entitlementState) {
            storeViewModel.onPaywallPresented?()
        }
    }

    public init(isPresented: Binding<Bool>, storeViewModel: StoreViewModel) {
        _isPresented = isPresented
        self.storeViewModel = storeViewModel
    }
    
    @ViewBuilder func productOptionView(
        storeProductVersions: StoreProductVersions,
        maxWidth: CGFloat
    ) -> some View {
        let priceViewModel = PriceViewModel(storeHelper: storeHelper, purchaseState: $storeViewModel.purchaseState)
        PurchaseOptionView(
            storeViewModel: storeViewModel,
            storeProductVersions: storeProductVersions,
            purchaseState: $storeViewModel.purchaseState,
            maxWidth: maxWidth
        ) { storeProduct, product, displayedOffer in
            guard isPresented else { return }
            storeViewModel.purchase(
                storeProduct: storeProduct,
                storeKitProduct: product,
                priceViewModel: priceViewModel,
                checkout: checkout,
                displayedOffer: displayedOffer
            )
        }
        .disabled(checkout.checking)
        //        .frame(maxWidth: productOptionFrameMaxWidth)
        //            .frame(maxHeight: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .changeEffect(
            .shine.delay(2),
            value: isPresented,
            isEnabled: isPresented && [.notPurchased, .notStarted, .unknown].contains(storeViewModel.purchaseState)
        )
        .shadow(radius: 4)
    }
}
