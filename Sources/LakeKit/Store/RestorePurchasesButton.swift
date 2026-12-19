import SwiftUI

public struct RestorePurchasesButton: View {
    @EnvironmentObject private var storeViewModel: StoreViewModel
    @State private var restoreError: String?
    @State private var alertPresentationTask: Task<Void, Never>?
    
    public init() { }

    private var inlineError: String? {
        guard !storeViewModel.isRestoringPurchases, !storeViewModel.isSubscribed else { return nil }
        return restoreError ?? storeViewModel.restorePurchasesError
    }

    private func dismissRestoreError(_ dismissedError: String? = nil) {
        let errorToClear = dismissedError ?? restoreError
        restoreError = nil
        if let errorToClear, storeViewModel.restorePurchasesError == errorToClear {
            storeViewModel.restorePurchasesError = nil
        }
    }

    public var body: some View {
        Group {
            Button {
                // Ignore taps queued before another restore button became disabled.
                guard !storeViewModel.isRestoringPurchases else { return }
                alertPresentationTask?.cancel()
                restoreError = nil
                alertPresentationTask = Task { @MainActor in
                    let error = await storeViewModel.restorePurchases()
                    guard let error, !Task.isCancelled else { return }
                    // Allow AppStore.sync()'s system authentication prompt to finish
                    // dismissing so UIKit does not silently drop the alert; the inline
                    // message updates immediately via storeViewModel.restorePurchasesError.
                    do {
                        try await Task.sleep(nanoseconds: 350_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled,
                          !storeViewModel.isSubscribed,
                          !storeViewModel.isRestoringPurchases,
                          storeViewModel.restorePurchasesError == error else { return }
                    restoreError = error
                }
            } label: {
                if storeViewModel.isRestoringPurchases {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Restoring…")
                    }
                } else {
                    Text("Restore Purchases")
                }
            }
            .disabled(storeViewModel.isRestoringPurchases)
            .alert(
                "Unable to Restore Purchases",
                isPresented: Binding(
                    get: { restoreError != nil },
                    set: { isPresented in
                        if !isPresented {
                            dismissRestoreError()
                        }
                    }
                ),
                presenting: restoreError
            ) { error in
                Button("OK", role: .cancel) {
                    dismissRestoreError(error)
                }
            } message: { error in
                Text(error)
            }
            .onDisappear {
                alertPresentationTask?.cancel()
                alertPresentationTask = nil
            }

            if let inlineError {
                Text(inlineError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
