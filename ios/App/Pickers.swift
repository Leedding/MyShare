import SwiftUI
import UIKit
import PhotosUI
import QuickLook
import UniformTypeIdentifiers

struct DocumentPickerView: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else { return }
            let stagingRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Outbound", isDirectory: true)
            var staged = [URL]()
            for src in urls {
                let sub = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                let name = WireProtocol.safeName(src.lastPathComponent)
                let dest = sub.appendingPathComponent(name)
                if (try? FileManager.default.copyItem(at: src, to: dest)) != nil {
                    staged.append(dest)
                } else {
                    staged.append(src)
                }
            }
            if !staged.isEmpty { onPick(staged) }
        }
    }
}

struct MediaPickerView: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    @Environment(\.presentationMode) private var presentationMode

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { presentationMode.wrappedValue.dismiss() })
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: ([URL]) -> Void
        let dismiss: () -> Void
        init(onPick: @escaping ([URL]) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            dismiss()
            guard !results.isEmpty else { return }

            let stagingDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Outbound", isDirectory: true)
            try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let group = DispatchGroup()
            let lock = NSLock()
            var copied = [(Int, URL)]()

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                let typeId = provider.registeredTypeIdentifiers.first ?? UTType.data.identifier
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                    defer { group.leave() }
                    guard let src = url else { return }
                    let baseName = src.lastPathComponent.isEmpty ? "media-\(index + 1)" : src.lastPathComponent
                    let sub = stagingDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                    let dest = sub.appendingPathComponent(WireProtocol.safeName(baseName))
                    do {
                        try FileManager.default.copyItem(at: src, to: dest)
                        lock.synced { copied.append((index, dest)) }
                    } catch {}
                }
            }

            group.notify(queue: .main) {
                let ordered = copied.sorted { $0.0 < $1.0 }.map { $0.1 }
                if !ordered.isEmpty {
                    self.onPick(ordered)
                }
            }
        }
    }
}

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        let nav = UINavigationController(rootViewController: ql)
        ql.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成", style: .done, target: context.coordinator, action: #selector(Coordinator.close)
        )
        context.coordinator.controller = nav
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        weak var controller: UIViewController?
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
        @objc func close() {
            controller?.dismiss(animated: true)
        }
    }
}

struct ActivityShareView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}
