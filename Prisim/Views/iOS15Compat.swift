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
}

/// Primary language subtag ("en" for "en-US" / "en_GB"), via `Locale.Language` on iOS 16+.
func compatLanguageCode(_ identifier: String) -> String? {
    if #available(iOS 16.0, *) {
        return Locale.Language(identifier: identifier).languageCode?.identifier
    }
    return Locale(identifier: identifier).languageCode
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
