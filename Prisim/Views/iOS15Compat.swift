import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - iOS 15 compatibility
//
// The app deploys to iOS 15.0. Everything here uses the iOS 16+ SwiftUI API when it exists (so iOS 16–26 behave
// exactly as before) and falls back to the closest iOS 15 equivalent otherwise.

// MARK: Navigation

/// `NavigationStack` on iOS 16+, a stack-style `NavigationView` on iOS 15.
struct CompatNavigationStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
    }
}

extension View {
    /// `.navigationDestination(isPresented:)` on iOS 16+; a hidden `NavigationLink(isActive:)` on iOS 15.
    /// Must be used inside a `CompatNavigationStack` (or another navigation container).
    @ViewBuilder
    func compatNavigationDestination<Destination: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            self.background(
                NavigationLink(isActive: isPresented, destination: destination) { EmptyView() }
                    .hidden()
            )
        }
    }
}

// MARK: Sheets, menus, text

extension View {
    /// `.presentationDetents([.medium, .large])` (+ optional visible drag indicator) on iOS 16+.
    /// iOS 15 SwiftUI sheets are always full height, which is the natural fallback.
    @ViewBuilder
    func compatMediumLargeDetents(showsDragIndicator: Bool = false) -> some View {
        if #available(iOS 16.0, *) {
            if showsDragIndicator {
                self.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            } else {
                self.presentationDetents([.medium, .large])
            }
        } else {
            self
        }
    }

    /// `.menuOrder(.fixed)` on iOS 16+ (no equivalent on iOS 15; the menu keeps the system order there).
    @ViewBuilder
    func compatFixedMenuOrder() -> some View {
        if #available(iOS 16.0, *) {
            self.menuOrder(.fixed)
        } else {
            self
        }
    }

    /// `.fontWeight(_:)` on iOS 16+; on iOS 15 a body-sized font of that weight (used for toolbar buttons,
    /// which are body-sized anyway).
    @ViewBuilder
    func compatFontWeight(_ weight: Font.Weight) -> some View {
        if #available(iOS 16.0, *) {
            self.fontWeight(weight)
        } else {
            self.font(.body.weight(weight))
        }
    }

    /// `.scrollDismissesKeyboard(.immediately)` on iOS 16+ (iOS 15 keeps the default behaviour).
    @ViewBuilder
    func compatScrollDismissesKeyboardImmediately() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.immediately)
        } else {
            self
        }
    }

    /// `.scrollContentBackground(.hidden)` on iOS 16+ (no-op on iOS 15).
    @ViewBuilder
    func compatHideScrollContentBackground() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

// MARK: Text-field alerts

/// One text field inside a `compatTextFieldAlert`.
struct CompatAlertTextField {
    var placeholder: String
    var text: Binding<String>
    var keyboardType: UIKeyboardType = .default
    /// `nil` keeps the system default.
    var autocapitalization: UITextAutocapitalizationType? = nil
}

extension View {
    /// An alert with one or two text fields, a Cancel button and a primary button.
    ///
    /// iOS 16+: the native SwiftUI `.alert` with `TextField`s (unchanged behaviour). iOS 15 ignores `TextField`s inside
    /// SwiftUI alert actions (the alert shows no field), so there a `UIAlertController` with `addTextField` is presented
    /// from this view's own window instead. Field edits are written back to the bindings live, like SwiftUI does.
    /// Button actions run first, then `isPresented` is set to `false` (SwiftUI order). Setting `isPresented` to `false`
    /// from outside dismisses the alert without running either action.
    func compatTextFieldAlert(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String? = nil,
        id: AnyHashable? = nil,
        fields: [CompatAlertTextField],
        cancelTitle: String = "Cancel",
        onCancel: @escaping () -> Void = {},
        confirmTitle: String,
        onConfirm: @escaping () -> Void
    ) -> some View {
        modifier(CompatTextFieldAlertModifier(
            config: CompatTextFieldAlertConfig(
                title: title, message: message, fields: fields,
                cancelTitle: cancelTitle, onCancel: onCancel,
                confirmTitle: confirmTitle, onConfirm: onConfirm
            ),
            isPresented: isPresented,
            id: id
        ))
    }
}

struct CompatTextFieldAlertConfig {
    var title: String
    var message: String?
    var fields: [CompatAlertTextField]
    var cancelTitle: String
    var onCancel: () -> Void
    var confirmTitle: String
    var onConfirm: () -> Void
}

private struct CompatTextFieldAlertModifier: ViewModifier {
    let config: CompatTextFieldAlertConfig
    @Binding var isPresented: Bool
    let id: AnyHashable?

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            if let message = config.message {
                content.alert(config.title, isPresented: $isPresented) { actions } message: { Text(message) }
            } else {
                content.alert(config.title, isPresented: $isPresented) { actions }
            }
        } else {
            content.modifier(LegacyTextFieldAlertModifier(config: config, isPresented: $isPresented, id: id))
        }
    }

    @available(iOS 16.0, *)
    @ViewBuilder
    private var actions: some View {
        // Alert action builders don't take `ForEach` of text fields reliably; two fields cover every caller.
        if config.fields.indices.contains(0) { field(config.fields[0]) }
        if config.fields.indices.contains(1) { field(config.fields[1]) }
        Button(config.cancelTitle, role: .cancel) { config.onCancel() }
        Button(config.confirmTitle) { config.onConfirm() }
    }

    @available(iOS 16.0, *)
    @ViewBuilder
    private func field(_ field: CompatAlertTextField) -> some View {
        let base = TextField(field.placeholder, text: field.text).keyboardType(field.keyboardType)
        switch field.autocapitalization {
        case .some(.none): base.textInputAutocapitalization(.never)
        case .some(.words): base.textInputAutocapitalization(.words)
        case .some(.allCharacters): base.textInputAutocapitalization(.characters)
        case .some(.sentences): base.textInputAutocapitalization(.sentences)
        default: base
        }
    }
}

/// iOS 15 path: presents a `UIAlertController` while `isPresented` is true.
private struct LegacyTextFieldAlertModifier: ViewModifier {
    let config: CompatTextFieldAlertConfig
    @Binding var isPresented: Bool
    let id: AnyHashable?
    @StateObject private var presenter = LegacyTextFieldAlertPresenter()

    func body(content: Content) -> some View {
        // Keep the latest closures/bindings so actions never fire stale captures.
        presenter.config = config
        presenter.isPresented = $isPresented
        return content
            .background(LegacyAlertAnchor(presenter: presenter).frame(width: 0, height: 0))
            .onChange(of: isPresented) { presented in
                presented ? presenter.present() : presenter.dismissWithoutActions()
            }
            .onChange(of: id) { _ in
                // A different request replaced the shown one: re-present with its title and text.
                guard isPresented else { return }
                presenter.dismissWithoutActions()
                presenter.present()
            }
            .onAppear { if isPresented { presenter.present() } }
            .onDisappear { presenter.dismissWithoutActions() }
    }
}

private final class LegacyTextFieldAlertPresenter: ObservableObject {
    var config: CompatTextFieldAlertConfig?
    var isPresented: Binding<Bool>?
    /// Window of the hosting view, so the alert appears in the right scene (multi-window iPad / iPhone Duo).
    weak var anchorWindow: UIWindow?
    private weak var alert: UIAlertController?
    private var pendingPresent = false

    func present(attempt: Int = 0) {
        // A retry is already queued (or an alert is up): never stack a second presentation.
        guard alert == nil, let config, attempt > 0 || !pendingPresent else { return }
        guard isPresented?.wrappedValue ?? false else { pendingPresent = false; return }
        guard let host = Self.topViewController(from: anchorWindow ?? Self.fallbackWindow()),
              !host.isBeingDismissed, !host.isBeingPresented, !(host is UIAlertController) else {
            // Another presentation is animating (e.g. a context menu or sheet closing): retry briefly.
            guard attempt < 20 else { pendingPresent = false; isPresented?.wrappedValue = false; return }
            pendingPresent = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.present(attempt: attempt + 1)
            }
            return
        }
        pendingPresent = false

        let controller = UIAlertController(title: config.title, message: config.message, preferredStyle: .alert)
        for (index, field) in config.fields.prefix(2).enumerated() {
            controller.addTextField { [weak self] textField in
                textField.placeholder = field.placeholder
                textField.text = field.text.wrappedValue
                textField.keyboardType = field.keyboardType
                if let caps = field.autocapitalization { textField.autocapitalizationType = caps }
                textField.clearButtonMode = .whileEditing
                textField.addAction(UIAction { [weak self, weak textField] _ in
                    guard let self, let fields = self.config?.fields, fields.indices.contains(index) else { return }
                    fields[index].text.wrappedValue = textField?.text ?? ""
                }, for: .editingChanged)
            }
        }
        controller.addAction(UIAlertAction(title: config.cancelTitle, style: .cancel) { [weak self] _ in
            self?.finish { $0.onCancel() }
        })
        let confirm = UIAlertAction(title: config.confirmTitle, style: .default) { [weak self] _ in
            self?.finish { $0.onConfirm() }
        }
        controller.addAction(confirm)
        controller.preferredAction = confirm
        alert = controller
        host.present(controller, animated: true)
    }

    /// `isPresented` became false (or the view went away): close without running actions.
    func dismissWithoutActions() {
        pendingPresent = false
        guard let controller = alert else { return }
        alert = nil
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true)
        }
    }

    private func finish(_ action: (CompatTextFieldAlertConfig) -> Void) {
        alert = nil
        if let config { action(config) }
        if isPresented?.wrappedValue == true { isPresented?.wrappedValue = false }
    }

    private static func fallbackWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.filter { $0.activationState == .foregroundActive }
            + scenes.filter { $0.activationState != .foregroundActive }
        for scene in ordered {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) { return key }
        }
        return ordered.first?.windows.first
    }

    private static func topViewController(from window: UIWindow?) -> UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

/// Zero-size view that reports which window the alert's host view lives in.
private struct LegacyAlertAnchor: UIViewRepresentable {
    let presenter: LegacyTextFieldAlertPresenter

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.presenter = presenter
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        uiView.presenter = presenter
        if let window = uiView.window { presenter.anchorWindow = window }
    }

    final class AnchorView: UIView {
        weak var presenter: LegacyTextFieldAlertPresenter?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { presenter?.anchorWindow = window }
        }
    }
}

// MARK: Photo picking

/// A button that picks one image from the photo library and hands back its data.
/// iOS 16+: SwiftUI `PhotosPicker`. iOS 15: `PHPickerViewController` in a sheet.
struct CompatPhotoPicker<Label: View>: View {
    let onPick: (Data) -> Void
    @ViewBuilder let label: () -> Label

    init(onPick: @escaping (Data) -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.onPick = onPick
        self.label = label
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            ModernPhotoPicker(onPick: onPick, label: label)
        } else {
            LegacyPhotoPickerButton(onPick: onPick, label: label)
        }
    }
}

@available(iOS 16.0, *)
private struct ModernPhotoPicker<Label: View>: View {
    let onPick: (Data) -> Void
    let label: () -> Label
    @State private var item: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) { label() }
            .onChange(of: item) { newItem in
                guard let newItem else { return }
                Task { @MainActor in
                    if let data = try? await newItem.loadTransferable(type: Data.self) {
                        onPick(data)
                    }
                    // Reset so choosing the same photo again still fires.
                    item = nil
                }
            }
    }
}

private struct LegacyPhotoPickerButton<Label: View>: View {
    let onPick: (Data) -> Void
    let label: () -> Label
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: { label() }
            .sheet(isPresented: $isPresented) {
                PHPickerSheet(onPick: onPick)
                    .ignoresSafeArea()
            }
    }
}

/// `PHPickerViewController` (single image) for SwiftUI. Runs out of process, so no photo-library permission is needed.
struct PHPickerSheet: UIViewControllerRepresentable {
    let onPick: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: PHPickerSheet

        init(parent: PHPickerSheet) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let onPick = parent.onPick
            parent.dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return }
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data else { return }
                DispatchQueue.main.async { onPick(data) }
            }
        }
    }
}
