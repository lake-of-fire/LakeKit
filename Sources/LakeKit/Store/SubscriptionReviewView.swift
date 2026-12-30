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
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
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
                                Text(section.heading).font(.subheadline).bold()
                                Text(section.text).font(.callout)
                            }.accessibilityElement(children: .combine)
                        }
                        Divider()
                        Text("Access starts after Apple confirms your purchase. Requires a compatible device and an Apple Account. Internet access is needed for purchases and syncing.")
                            .font(.callout)
                        Button("Full subscription terms") { showingTerms = true }
                            .disabled(checkout.checking || submitting)
                        Link("Privacy policy", destination: store.privacyPolicy)
                            .disabled(checkout.checking || submitting)
                        Text("A copy of these terms will be saved on this device in Account settings when you continue to Apple. The copy doesn’t confirm a purchase.")
                            .font(.footnote).foregroundColor(.secondary)
                        if !allowed && !submitting && !pending {
                            if store.effectiveAppleEntitlementState == .unavailable {
                                Text("Apple couldn’t verify your subscription status. Close this review and try restoring purchases.")
                                    .font(.callout)
                            } else if !store.isSubscribed {
                                ProgressView("Checking subscription status…")
                            }
                        }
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
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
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
