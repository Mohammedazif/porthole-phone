import AVKit
import Photos
import QuickLook
import SwiftUI
import UIKit

/// The original of something sent from this iPhone, opened for a preview:
/// the file in Files, or the item in the Photo Library. Releases its access
/// (or its temporary copy) once the preview closes.
final class SentOriginal: Identifiable {
    let id = UUID()
    let name: String
    let url: URL?
    let player: AVPlayer?
    private let release: () -> Void

    init(name: String, url: URL? = nil, player: AVPlayer? = nil, release: @escaping () -> Void = {}) {
        self.name = name
        self.url = url
        self.player = player
        self.release = release
    }

    deinit { release() }

    struct Unavailable: LocalizedError {
        let errorDescription: String?
    }

    static func open(_ source: TransferSource, name: String,
                     completion: @escaping (Result<SentOriginal, Error>) -> Void) {
        let finish: (Result<SentOriginal, Error>) -> Void = { result in
            DispatchQueue.main.async { completion(result) }
        }
        switch source {
        case .staged:
            finish(.failure(Unavailable(errorDescription: "The original isn’t on this iPhone anymore.")))
        case .file(let bookmark):
            var stale = false
            guard let original = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                          bookmarkDataIsStale: &stale) else {
                finish(.failure(Unavailable(errorDescription: "The original is no longer in Files.")))
                return
            }
            let scoped = original.startAccessingSecurityScopedResource()
            guard FileManager.default.fileExists(atPath: original.path) else {
                if scoped { original.stopAccessingSecurityScopedResource() }
                finish(.failure(Unavailable(errorDescription: "The original is no longer in Files.")))
                return
            }
            finish(.success(SentOriginal(name: name, url: original) {
                if scoped { original.stopAccessingSecurityScopedResource() }
            }))
        case .photo(let identifier, _):
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
                finish(.failure(Unavailable(errorDescription: "The original is no longer in your Photo Library.")))
                return
            }
            if asset.mediaType == .video {
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .automatic
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                    guard let item else {
                        finish(.failure(Unavailable(errorDescription: "Porthole couldn’t open this video.")))
                        return
                    }
                    finish(.success(SentOriginal(name: name, player: AVPlayer(playerItem: item))))
                }
                return
            }
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("porthole-sent-preview", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                let copy = folder.appendingPathComponent(name)
                do {
                    guard let data else { throw CocoaError(.fileReadUnknown) }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: copy)
                } catch {
                    finish(.failure(Unavailable(errorDescription: "Porthole couldn’t open this photo.")))
                    return
                }
                finish(.success(SentOriginal(name: name, url: copy) {
                    try? FileManager.default.removeItem(at: folder)
                }))
            }
        }
    }
}

/// Quick Look, as iOS shows it, with Done and the Share button.
struct QuickLookFile: UIViewControllerRepresentable {
    let url: URL
    /// Kept alive while the preview is open (access to the file, a copy).
    var keep: AnyObject? = nil
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: url, keep: keep) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        let close = dismiss
        preview.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in
            close()
        })
        return UINavigationController(rootViewController: preview)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) { }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        let keep: AnyObject?
        init(url: URL, keep: AnyObject?) {
            self.url = url
            self.keep = keep
        }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// A sent video from the Photo Library, played as Photos plays it.
struct SentVideoPreview: View {
    let original: SentOriginal
    let player: AVPlayer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .background(Color.black)
                .navigationTitle(original.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .onAppear { player.play() }
        .onDisappear { player.pause() }
    }
}
