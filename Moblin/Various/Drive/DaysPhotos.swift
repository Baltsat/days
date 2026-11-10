import Foundation
import Photos

private let daysPhotosAlbumName = "Days"
private let daysPhotosFreeReserveBytes: Int64 = 10 << 30
private let daysPhotosSavedKey = "daysPhotosSavedStems"
private let daysPhotosPendingKey = "daysPhotosPending"

final class DaysPhotos: @unchecked Sendable {
    static let shared = DaysPhotos()
    private let queue = DispatchQueue(label: "days.photos", qos: .utility)
    private let lock = NSLock()
    private var album: PHAssetCollection?

    private var saved: Set<String> {
        lock.withLock { Set(UserDefaults.standard.stringArray(forKey: daysPhotosSavedKey) ?? []) }
    }

    private var pending: [String: String] {
        lock.withLock { UserDefaults.standard.dictionary(forKey: daysPhotosPendingKey) as? [String: String] ?? [:] }
    }

    func process(url: URL?) {
        guard let url, DaysPrefs.isSavePhotos else {
            return
        }
        queue.async { self.save(url) }
    }

    func retryPending() {
        guard DaysPrefs.isSavePhotos else {
            return
        }
        queue.async {
            for (stem, path) in self.pending {
                self.save(URL(fileURLWithPath: path), stem: stem)
            }
        }
    }

    private func markSaved(_ stem: String) {
        lock.withLock {
            var saved = Set(UserDefaults.standard.stringArray(forKey: daysPhotosSavedKey) ?? [])
            saved.insert(stem)
            UserDefaults.standard.set(Array(saved), forKey: daysPhotosSavedKey)
        }
    }

    private func setPending(stem: String, path: String?) {
        lock.withLock {
            var pending = UserDefaults.standard.dictionary(forKey: daysPhotosPendingKey) as? [String: String] ?? [:]
            if let path {
                pending[stem] = path
            } else {
                pending[stem] = nil
            }
            UserDefaults.standard.set(pending, forKey: daysPhotosPendingKey)
        }
    }

    private func freeBytes() -> Int64 {
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func save(_ url: URL, stem: String? = nil) {
        let stem = stem ?? url.deletingPathExtension().lastPathComponent
        guard !saved.contains(stem) else {
            setPending(stem: stem, path: nil)
            return
        }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64, size > 0 else {
            daysLog("photos skipped \(url.lastPathComponent) (missing)")
            setPending(stem: stem, path: nil)
            return
        }
        guard freeBytes() > size + daysPhotosFreeReserveBytes else {
            daysLog("photos skipped \(url.lastPathComponent) (low disk, will retry)")
            setPending(stem: stem, path: url.path)
            return
        }
        requestAddOnlyAccess { granted in
            guard granted else {
                daysLog("photos skipped \(url.lastPathComponent) (no permission)")
                return
            }
            self.addAsset(url: url, stem: stem)
        }
    }

    private func requestAddOnlyAccess(_ completion: @escaping (Bool) -> Void) {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            completion(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                completion(status == .authorized || status == .limited)
            }
        default:
            completion(false)
        }
    }

    private func ensureAlbum(_ completion: @escaping (PHAssetCollection?) -> Void) {
        if let album = lock.withLock({ album }) {
            completion(album)
            return
        }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", daysPhotosAlbumName)
        if let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options).firstObject {
            lock.withLock { self.album = existing }
            completion(existing)
            return
        }
        nonisolated(unsafe) var placeholder: PHObjectPlaceholder?
        PHPhotoLibrary.shared().performChanges({ @Sendable in
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: daysPhotosAlbumName)
            placeholder = request.placeholderForCreatedAssetCollection
        }) { @Sendable success, error in
            guard success, let placeholder else {
                daysLog("photos album create failed \(error?.localizedDescription ?? "")")
                completion(nil)
                return
            }
            let album = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [placeholder.localIdentifier],
                options: nil
            ).firstObject
            if album == nil {
                daysLog("photos album fetch failed after create")
            }
            self.lock.withLock { self.album = album }
            completion(album)
        }
    }

    private func addAsset(url: URL, stem: String) {
        ensureAlbum { album in
            PHPhotoLibrary.shared().performChanges({ @Sendable in
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .video, fileURL: url, options: options)
                if let album, let albumRequest = PHAssetCollectionChangeRequest(for: album),
                   let placeholder = request.placeholderForCreatedAsset
                {
                    albumRequest.addAssets([placeholder] as NSArray)
                }
            }) { @Sendable success, error in
                self.setPending(stem: stem, path: nil)
                if success {
                    self.markSaved(stem)
                    daysLog("photos saved \(url.lastPathComponent)\(album == nil ? " (no album)" : "")")
                } else {
                    daysLog("photos skipped \(url.lastPathComponent) (\(error?.localizedDescription ?? "save failed"))")
                }
            }
        }
    }
}
