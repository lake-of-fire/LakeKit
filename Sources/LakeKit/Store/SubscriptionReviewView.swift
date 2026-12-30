import SwiftUI
import StoreHelper

struct SubscriptionReviewView: View {
    @ObservedObject var checkout: SubscriptionCheckout
    @ObservedObject var store: StoreViewModel
    @State private var showingTerms = false

    private var busy: Bool { checkout.checking || store.purchaseState == .inProgress }

    var body: some View {
        if let review = checkout.review {
            let info = review.disclosure
            VStack(spacing: 0) {
                HStack {
                    Text("Review subscription").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Cancel", role: .cancel) { checkout.cancel() }
                        .disabled(store.purchaseState == .inProgress)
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
                        Link("Privacy policy", destination: store.privacyPolicy)
                        Text("A copy of these terms will be saved on this device in Account settings when you continue to Apple. The copy doesn’t confirm a purchase.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button {
                            checkout.confirm(review.id)
                        } label: {
                            HStack {
                                if busy { ProgressView() }
                                Text(info.subscribeTitle).bold().fixedSize(horizontal: false, vertical: true)
                            }.frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                        .accessibilityIdentifier("SubscriptionReview.Subscribe")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }.id(review.id)
            }
            .interactiveDismissDisabled(store.purchaseState == .inProgress)
            .sheet(isPresented: $showingTerms) {
                SubscriptionTermsView(text: review.fullText)
            }
#if os(macOS)
            .frame(minWidth: 420, idealWidth: 500, minHeight: 400, idealHeight: 640)
#endif
        }
    }
}
