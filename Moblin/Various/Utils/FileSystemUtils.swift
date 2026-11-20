import Foundation
import UniformTypeIdentifiers

extension URL {
    var attributes: [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            logger.info("file-system: Failed to get attributes for file \(self)")
        }
        return nil
    }

    var fileSize: UInt64 {
        attributes?[.size] as? UInt64 ?? UInt64(0)
    }

    func remove() {
        try? FileManager.default.removeItem(at: self)
    }

    func exists() -> Bool {
        FileManager.default.fileExists(atPath: path())
    }
}

extension FileManager {
    func ids(directory: String) -> [UUID] {
        var ids: [UUID] = []
        for file in (try? contentsOfDirectory(atPath: directory)) ?? [] {
            guard let id = UUID(uuidString: file) else {
                continue
            }
            ids.append(id)
        }
        return ids
    }

    func idsBeforeDot(directory: String) -> [UUID] {
        var ids: [UUID] = []
        for file in (try? contentsOfDirectory(atPath: directory)) ?? [] {
            let parts = file.components(separatedBy: ".")
            guard parts.count > 1, let id = UUID(uuidString: parts[0]) else {
                continue
            }
            ids.append(id)
        }
        return ids
    }
}

func getAvailableDiskSpace() -> UInt64? {
    guard let free = try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage
    else {
        return nil
    }
    return UInt64(max(0, free))
}

func deleteTrash() {
    let folders = [
        URL.temporaryDirectory,
        URL.documentsDirectory.appending(component: ".Trash"),
    ]
    for folder in folders {
        guard let paths = try? FileManager.default.contentsOfDirectory(atPath: folder.path()) else {
            continue
        }
        for path in paths {
            try? FileManager.default.removeItem(at: folder.appending(component: path))
        }
    }
}

func createAndGetDirectory(root: URL = .documentsDirectory, name: String...) -> URL {
    var directory = root
    for name in name {
        directory = directory.appending(component: name)
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

func excludeFromBackup(_ url: URL) {
    var url = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
}

func createAndGetDirectoryWithoutBackup(name: String) -> URL {
    var directory = createAndGetDirectory(name: name)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
    return directory
}

let moblinSettingsFileType = UTType(exportedAs: "com.eerimoq.moblin.settings", conformingTo: .data)
