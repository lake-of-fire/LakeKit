import SwiftUI
#if os(macOS)
import AppKit
#endif
//import SwiftBackports

#if os(macOS) || os(iOS)
public extension View {
    @ViewBuilder
    func shareSheet<Data>(item activityItems: Binding<ActivityItem<Data>?>) -> some View where Data: RandomAccessCollection, Data.Element: Shareable {
        background(ShareSheet(item: activityItems))
    }
}
#endif

#if os(macOS)

private struct ShareSheet<Data>: NSViewRepresentable where Data: RandomAccessCollection, Data.Element: Shareable {
    @Binding var item: ActivityItem<Data>?

    public func makeNSView(context: Context) -> SourceView {
        SourceView(item: $item)
    }

    public func updateNSView(_ view: SourceView, context: Context) {
        view.item = $item
    }

    final class SourceView: NSView, @preconcurrency NSSharingServicePickerDelegate, @preconcurrency NSSharingServiceDelegate {
        var picker: NSSharingServicePicker?

        private var previousItem: ActivityItem<Data>?
        var item: Binding<ActivityItem<Data>?> {
            didSet { updateItem() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateItem()
        }

        func updateItem() {
            guard window != nil else { return }
            let oldItem = previousItem
            let newItem = item.wrappedValue
            previousItem = newItem
            updateControllerLifecycle(from: oldItem, to: newItem)
        }

        init(item: Binding<ActivityItem<Data>?>) {
            self.item = item
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func updateControllerLifecycle(from oldValue: ActivityItem<Data>?, to newValue: ActivityItem<Data>?) {
            switch (oldValue, newValue) {
            case (.none, .some):
                presentController()
            case (.some, .none):
                dismissController()
            case (.some, .some), (.none, .none):
                break
            }
        }

        func presentController() {
            picker = NSSharingServicePicker(items: item.wrappedValue?.data.map(\.sharingItem) ?? [])
            picker?.delegate = self
            DispatchQueue.main.async {
                guard self.window != nil else { return }
                self.picker?.show(relativeTo: self.bounds, of: self, preferredEdge: .minY)
            }
        }

        func dismissController() {
            item.wrappedValue = nil
        }

        func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? {
            self
        }

        public func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            sharingServicePicker.delegate = nil
            dismissController()
        }

        func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, sharingServicesForItems items: [Any], proposedSharingServices proposedServices: [NSSharingService]) -> [NSSharingService] {
            proposedServices
        }
    }
}

#elseif os(iOS)

private struct ShareSheet<Data>: UIViewControllerRepresentable where Data: RandomAccessCollection, Data.Element: Shareable {
    @Binding var item: ActivityItem<Data>?

    init(item: Binding<ActivityItem<Data>?>) {
        _item = item
    }

    func makeUIViewController(context: Context) -> Representable {
        Representable(item: $item)
    }

    func updateUIViewController(_ controller: Representable, context: Context) {
        controller.item = $item
    }
}

private extension ShareSheet {
    final class Representable: UIViewController, UIAdaptivePresentationControllerDelegate, UISheetPresentationControllerDelegate {
        private weak var controller: UIActivityViewController?

        private var previousItem: ActivityItem<Data>?
        var item: Binding<ActivityItem<Data>?> {
            didSet { updateItem() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updateItem()
        }

        func updateItem() {
            guard isViewLoaded, view.window != nil else { return }
            let oldItem = previousItem
            let newItem = item.wrappedValue
            previousItem = newItem
            updateControllerLifecycle(from: oldItem, to: newItem)
        }

        init(item: Binding<ActivityItem<Data>?>) {
            self.item = item
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func updateControllerLifecycle(from oldValue: ActivityItem<Data>?, to newValue: ActivityItem<Data>?) {
            switch (oldValue, newValue) {
            case (.none, .some):
                presentController()
            case (.some, .none):
                dismissController()
            case (.some, .some), (.none, .none):
                break
            }
        }

        private func presentController() {
            let controller = UIActivityViewController(activityItems: item.wrappedValue?.data.map(\.sharingItem) ?? [], applicationActivities: nil)
            controller.presentationController?.delegate = self
//            controller.popoverPresentationController?.permittedArrowDirections = .any
            controller.popoverPresentationController?.permittedArrowDirections = []
//            controller.popoverPresentationController?.sourceRect = view.bounds
            // See: https://stackoverflow.com/a/78456715/89373
            controller.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            controller.popoverPresentationController?.sourceView = view
            controller.completionWithItemsHandler = { [weak self] _, _, _, _ in
                self?.item.wrappedValue = nil
//                self?.dismiss(animated: true) // Removed: Dismisses the bottom sheet that presented this...
            }
            present(controller, animated: true)
            self.controller = controller
        }

        private func dismissController() {
            guard let controller else { return }
            self.controller = nil
            controller.presentingViewController?.dismiss(animated: true)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            previousItem = nil
            controller = nil
            item.wrappedValue = nil
        }
    }
}
#endif
