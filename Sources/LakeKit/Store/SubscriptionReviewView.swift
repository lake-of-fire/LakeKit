import SwiftUI
import StoreHelper
import StoreKit

struct SubscriptionReviewView: View {
    @ObservedObject var checkout: SubscriptionCheckout
    @ObservedObject var store: StoreViewModel
    @State private var showingTerms = false

    // Other windows share the store's purchase lock, but can still close their own review.
    private var submitting: Bool { checkout.submission != nil }
    private var busy: Bool { checkout.checking || submitting || store.purchaseState == .inProgress }

    var body: some View {
        if let review = checkout.review {
            let info = review.disclosure
            let pending = store.isPurchasePending(for: info.productID)
            let allowed = store.subscriptionPurchaseAllowed
            VStack(spacing: 0) {
                HStack {
                    Text("Review subscription").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Cancel", role: .cancel) { checkout.cancel() }
                        .disabled(submitting)
                }.padding()
                Divider()
                ReviewPages {
                    VStack(alignment: .leading, spacing: 12) {
                        if let notice = store.purchaseEnvironmentNotice {
                            Text(notice).font(.callout).bold()
                        }
                        if review.changed {
                            Label("Your offer changed. Check the updated terms before subscribing.",
                                  systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundColor(.orange)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(info.title).font(.headline)
                            Text("\(info.amountDue) \(info.billing)").font(.title2).bold()
                            if let equivalent = info.monthlyEquivalent {
                                Text(equivalent).font(.subheadline).foregroundColor(.secondary)
                            }
                        }.accessibilityElement(children: .combine)
                        ForEach(info.sections, id: \.heading) { section in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(section.heading)
                                    .font(.subheadline).bold()
                                    .accessibilityAddTraits(.isHeader)
                                Text(section.text).font(.callout)
                            }
                        }
                        Divider()
                        Text("Access starts when Apple confirms your purchase. You need a compatible device, an Apple Account and internet access for purchases and syncing.")
                            .font(.callout)
                        Button("Full subscription terms") { showingTerms = true }
                            .disabled(checkout.checking || submitting)
                        Link("Privacy policy", destination: store.privacyPolicy)
                            .disabled(checkout.checking || submitting)
                        Text("When you continue to Apple, we’ll save these terms in Account settings on this device. This copy isn’t a receipt.")
                            .font(.footnote).foregroundColor(.secondary)
                        if !allowed && !submitting && !pending {
                            if store.effectiveAppleEntitlementState == .unavailable {
                                Text("Apple couldn’t verify your subscription status. Close this review and try restoring purchases.")
                                    .font(.callout)
                            } else if !store.isSubscribed {
                                ProgressView("Checking subscription status…")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                } confirmation: {
                    let label = HStack {
                        if checkout.checking || submitting { ProgressView() }
                        Text(pending ? "Awaiting approval" : info.subscribeTitle)
                            .bold().fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6)
                    Group {
                        if #available(iOS 17.0, macOS 14.0, *) {
                            ReviewPurchaseButton(checkout: checkout, reviewID: review.id, label: label)
                        } else {
                            Button { checkout.confirm(review.id) } label: { label }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || pending || !allowed)
                    .accessibilityIdentifier("SubscriptionReview.Subscribe")
                }.id(review.id)
            }
            .interactiveDismissDisabled(submitting)
            .onDisappear {
                // Presenting full terms can temporarily cover the review on iPhone.
                if !showingTerms { checkout.reviewDisappeared(review.id) }
            }
            .sheet(isPresented: $showingTerms) {
                SubscriptionTermsView(text: review.fullText)
            }
#if os(macOS)
            .frame(minWidth: 420, idealWidth: 500, minHeight: 400, idealHeight: 640)
#endif
        }
    }
}

/// Distances are measured inside the scroll view, excluding the fixed header and footer.
struct SubscriptionReviewPage: Equatable {
    let content: CGRect
    let viewportHeight: CGFloat

    var atEnd: Bool {
        viewportHeight > 0 && content.height > 0 && content.maxY <= viewportHeight + 1
    }

    // Aligning the same fractional point in the content and viewport scrolls
    // by that fraction of the available travel. Leave some overlap for context.
    var nextAnchor: CGFloat? {
        let travel = content.height - viewportHeight
        guard viewportHeight > 0, travel > 0, !atEnd else { return nil }
        return min(1, (max(0, -content.minY) + viewportHeight * 0.85) / travel)
    }
}

private struct ReviewPageKey: PreferenceKey {
    static var defaultValue: SubscriptionReviewPage? { nil }
    static func reduce(value: inout SubscriptionReviewPage?, nextValue: () -> SubscriptionReviewPage?) {
        value = nextValue() ?? value
    }
}

private struct ReviewPages<Content: View, Confirmation: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let confirmation: () -> Confirmation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var scrollSpace
    @State private var page: SubscriptionReviewPage?
    @State private var reachedEnd = false

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                GeometryReader { viewport in
                    ScrollView {
                        content()
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: ReviewPageKey.self, value: SubscriptionReviewPage(
                                        content: geometry.frame(in: .named(scrollSpace)),
                                        viewportHeight: viewport.size.height
                                    ))
                                }
                            }
                            .id(scrollSpace)
                    }
                    .coordinateSpace(name: scrollSpace)
                    .onPreferenceChange(ReviewPageKey.self) { measurement in
                        guard let measurement else { return }
                        page = measurement
                        // Reading back or opening full terms should not undo progress.
                        // A new quote replaces this entire view via the review ID.
                        if measurement.atEnd { reachedEnd = true }
                    }
                }
                Divider()
                Group {
                    if reachedEnd {
                        confirmation()
                    } else {
                        Button {
                            guard let anchor = page?.nextAnchor else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                                reader.scrollTo(scrollSpace, anchor: UnitPoint(x: 0.5, y: anchor))
                            }
                        } label: {
                            HStack {
                                Text("Review remaining terms").bold()
                                    .fixedSize(horizontal: false, vertical: true)
                                Image(systemName: "arrow.down").accessibilityHidden(true)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .foregroundStyle(.primary)
                        .disabled(page?.nextAnchor == nil)
                        .accessibilityIdentifier("SubscriptionReview.Next")
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
            }
        }
    }
}

/// Capture the action from this sheet so switching windows during validation
/// cannot redirect Apple's purchase confirmation to a different paywall.
@available(iOS 17.0, macOS 14.0, *)
private struct ReviewPurchaseButton<Label: View>: View {
    @Environment(\.purchase) private var purchase
    let checkout: SubscriptionCheckout
    let reviewID: UUID
    let label: Label

    var body: some View {
        Button {
            checkout.confirm(reviewID) { [purchase] product, options in
                try await purchase(product, options: options)
            }
        } label: { label }
    }
}
