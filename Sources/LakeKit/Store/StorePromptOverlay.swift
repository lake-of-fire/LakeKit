import SwiftUI
import StoreHelper
import SwiftUtilities

public extension View {
    /// Inline prompts take their natural height inside lists or safe area insets.
    /// Other callers keep the original overlay presentation.
    func storePromptOverlay(
        isPresented: Binding<Bool>, isStoreSheetPresented: Binding<Bool>,
        headlineText: String, bodyText: String, storeButtonText: String,
        alternativeButtonText: String? = nil, alternativeButtonAction: (() -> Void)? = nil,
        toDismissFirst: Binding<Bool>? = nil, inline: Bool = false
    ) -> some View {
        modifier(StorePromptOverlayModifier(
            isPresented: isPresented, isStoreSheetPresented: isStoreSheetPresented,
            headlineText: headlineText, bodyText: bodyText, storeButtonText: storeButtonText,
            alternativeButtonText: alternativeButtonText, alternativeButtonAction: alternativeButtonAction,
            toDismissFirst: toDismissFirst, inline: inline
        ))
    }
}

public struct StorePrompt: View {
    @Binding public var isPresented: Bool
    public let headlineText: String
    public let bodyText: String
    public let storeButtonText: String
    public let alternativeButtonText: String?
    public let alternativeButtonAction: (() -> Void)?
    @Binding public var toDismissFirst: Bool
    var inline = false
    
    @ScaledMetric(relativeTo: .body) private var maxWidth = 340
    
    @ViewBuilder
    private var actions: some View {
        Button {
            if !toDismissFirst {
                isPresented = true
            } else {
                toDismissFirst = false
                Task.detached {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(round(0.1 * 1_000_000_000)))
                        Task { @MainActor in
                            isPresented = true
                        }
                    }
                }
            }
        } label: {
            Text(storeButtonText)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)

        if let alternativeButtonText = alternativeButtonText, let alternativeButtonAction = alternativeButtonAction {
            Button(action: alternativeButtonAction, label: {
                Text(alternativeButtonText)
                    .frame(maxWidth: .infinity)
            })
            .buttonStyle(.bordered)
            .tint(.primary)
        }
    }

    public var body: some View {
        if inline {
            VStack(spacing: 12) {
                VStack(spacing: 4) {
                    Text(headlineText).font(.headline)
                    Text(bodyText).font(.subheadline).foregroundStyle(.secondary)
                }
                actions.controlSize(.large)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
        } else {
            overlayPrompt
        }
    }

    private var promptContent: some View {
        VStack(alignment: .center, spacing: 12) {
            VStack(alignment: .center, spacing: 5) {
                Text("Preview".uppercased())
                    .font(.caption)
                    .bold()
                    .foregroundColor(.secondary)
                Text(headlineText)
                    .font(.headline)
                    .bold()
                    .multilineTextAlignment(.center)
                    .lineLimit(9001)
                    .fixedSize(horizontal: false, vertical: true)
            }

            actions

            Text(bodyText)
                .font(.footnote)
        }
        .multilineTextAlignment(.center)
#if os(iOS)
        .buttonBorderShape(.capsule)
#endif
        .frame(maxWidth: maxWidth)
        .padding(8)
    }

    private var overlayPrompt: some View {
        Group {
            if #available(iOS 16, macOS 13, *) {
                ViewThatFits(in: .vertical) {
                    promptContent.fixedSize(horizontal: false, vertical: true)
                    ScrollView { promptContent }
                }
            } else {
                ScrollView { promptContent }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(.ultraThinMaterial)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .circular)
                .stroke(Color.gray.opacity(0.8), lineWidth: 1)
        )
    }
}

public struct StorePromptOverlayModifier: ViewModifier {
    @Binding public var isPresented: Bool
    @Binding public var isStoreSheetPresented: Bool
    public let headlineText: String
    public let bodyText: String
    public let storeButtonText: String
    public let alternativeButtonText: String?
    public let alternativeButtonAction: (() -> Void)?
    public let toDismissFirst: Binding<Bool>?
    public let presentsStoreSheet: Bool = true
    var inline = false
    
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var adsViewModel = AdsViewModel.shared
    @EnvironmentObject private var storeHelper: StoreHelper
    
    @State private var hasOverlayAppeared = false
 
    private var isOverlayPresented: Bool {
        return adsViewModel.showAds && isPresented
    }
    
    private var prompt: some View {
        StorePrompt(isPresented: $isStoreSheetPresented, headlineText: headlineText,
                    bodyText: bodyText, storeButtonText: storeButtonText,
                    alternativeButtonText: alternativeButtonText, alternativeButtonAction: alternativeButtonAction,
                    toDismissFirst: toDismissFirst ?? .constant(false), inline: inline)
    }

    public func body(content: Content) -> some View {
        if inline {
            content
            if isOverlayPresented { prompt }
        } else {
            overlay(on: content)
        }
    }

    private func overlay(on content: Content) -> some View {
        content
            .overlay {
                if isOverlayPresented {
                    LinearGradient(
                        stops: [
                            Gradient.Stop(color: .clear, location: .zero),
                            Gradient.Stop(color: .clear, location: 0.1),
                            Gradient.Stop(color: (colorScheme == .dark ? Color.black : .white).opacity(0.5), location: 0.6),
                            //                            Gradient.Stop(color: (colorScheme == .dark ? Color.black : .white).opacity(0.9), location: 0.7),
                            Gradient.Stop(color: (colorScheme == .dark ? Color.black : .white).opacity(0.44), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                    //                .padding(.top, 150)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .fixedSize(horizontal: false, vertical: false)
                    .ignoresSafeArea()
                    .overlay {
                        if !hasOverlayAppeared {
                            Color.white.opacity(0.0000000001)
                                .onAppear {
                                    Task { @MainActor in
#if os(iOS)
                                        try?  await Task.sleep(nanoseconds: 500_000_000)
#endif
                                        withAnimation {
                                            hasOverlayAppeared = true
                                        }
                                    }
                                }
                        }
                    }
                    .overlay(alignment: .center) {
                        prompt
                            .groupBoxShadow(cornerRadius: 12)
                            .padding([.leading, .trailing], 20)
                            .opacity(hasOverlayAppeared ? 1 : 0)
                            .allowsHitTesting(hasOverlayAppeared)
                    }
                }
            }
    }
}
