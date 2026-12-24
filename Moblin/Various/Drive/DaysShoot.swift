import Foundation
import UIKit

private let daysShootKey = "daysShoot"

/// A `script-*.txt` file on Drive. Agents put it in Days/_scripts; the phone lists it in the prompter.
struct DaysScript: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let text: String
    let stamp: String
}

/// user-req: away from the Mac KB films a script or his reaction to the phone screen in a few taps, and agents later see how and why
/// each take was made (KB, 2026-12-24). The mode comes from what he does: prompter open = script, screen shared = reaction.
@MainActor
final class DaysShoot: ObservableObject {
    static let shared = DaysShoot()

    enum Mode: String {
        case script
        case reaction
    }

    @Published private(set) var scripts: [DaysScript] = []
    @Published var pickScreen = 0
    private var entry = "app"
    private var next: Mode?
    private var startedByMode = false
    private var restoreBack = false
    private var checkedAt = Date.distantPast
    private let file = URL.documentsDirectory.appending(path: "days-scripts.json")

    private init() {
        scripts = (try? JSONDecoder().decode([DaysScript].self, from: Data(contentsOf: file))) ?? []
    }

    /// Silence and stillness mean nothing in a take he set up on purpose, so the filter leaves it whole.
    nonisolated static var deliberate: Bool {
        UserDefaults.standard.string(forKey: daysShootKey) != nil
    }

    private var mode: Mode? {
        get { UserDefaults.standard.string(forKey: daysShootKey).flatMap(Mode.init) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: daysShootKey) }
    }

    static func installActions() {
        UIApplication.shared.shortcutItems = [
            UIApplicationShortcutItem(type: Mode.script.rawValue, localizedTitle: "Read a script", localizedSubtitle: nil,
                                      icon: UIApplicationShortcutIcon(systemImageName: "text.alignleft")),
            UIApplicationShortcutItem(type: Mode.reaction.rawValue, localizedTitle: "React to my screen", localizedSubtitle: nil,
                                      icon: UIApplicationShortcutIcon(systemImageName: "rectangle.on.rectangle")),
        ]
    }

    func open(_ type: String, model: Model, entry: String, cold: Bool = false) {
        guard let wanted = Mode(rawValue: type) else {
            return
        }
        daysLog("shoot \(type) from \(entry)")
        NotificationCenter.default.post(name: .daysCloseCovers, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + (cold ? 2.5 : 0.6)) {
            self.entry = entry
            switch wanted {
            case .script:
                self.useFront(model)
                DaysPrompter.shared.shown = true
                DaysPrompter.shared.editing = true
            case .reaction:
                self.useFront(model)
                if model.isRecording {
                    self.pickScreen += 1
                } else {
                    self.next = .reaction
                    model.startRecording()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        self.pickScreen += 1
                    }
                }
            }
        }
    }

    /// The main camera has the full quality, so a talking take uses the front one as the main camera, not as the bubble.
    func useFront(_ model: Model) {
        guard !model.isRecording, let scene = model.getSelectedScene(), scene.videoSource.cameraPosition == .back else {
            return
        }
        restoreBack = true
        scene.videoSource.cameraPosition = .front
        model.daysCameraSideChanged()
    }

    func takeStarted() {
        let prompter = DaysPrompter.shared
        let wanted = next ?? (prompter.shown && !prompter.paragraphs.isEmpty ? .script : nil)
        next = nil
        mode = wanted
        startedByMode = wanted != nil
        guard let wanted else {
            entry = "app"
            return
        }
        var values = ["mode": wanted.rawValue, "entry": entry]
        if wanted == .script {
            values["script"] = prompter.scriptName
            values["text"] = prompter.script
        }
        entry = "app"
        later("mode", values)
    }

    func takeStopped(_ model: Model) {
        mode = nil
        startedByMode = false
        if restoreBack {
            restoreBack = false
            if let scene = model.getSelectedScene(), scene.videoSource.cameraPosition == .front {
                scene.videoSource.cameraPosition = .back
                model.daysCameraSideChanged()
            }
        }
    }

    func screen(_ on: Bool) {
        guard DaysPace.isRecording else {
            return
        }
        driveUploader.event(type: "screen", detail: on ? "on" : "off")
        if on, mode == nil {
            mode = .reaction
            later("mode", ["mode": Mode.reaction.rawValue, "entry": "app"])
        } else if !on, !startedByMode {
            mode = nil
        }
    }

    /// The upload session opens a moment after the take starts, and an event sent before that is lost.
    private func later(_ type: String, _ values: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            driveUploader.event(type: type, detail: String(decoding: data, as: UTF8.self))
        }
    }

    func refresh() async {
        guard Date().timeIntervalSince(checkedAt) > 20 else {
            return
        }
        checkedAt = Date()
        let api = DriveApi()
        guard let found = try? await api.search("name contains 'script-' and mimeType='text/plain' and trashed=false",
                                                fields: "id,name,modifiedTime")
        else {
            return
        }
        var list: [DaysScript] = []
        for item in found.prefix(30) {
            guard let id = item["id"] as? String, let name = item["name"] as? String, name.hasPrefix("script-") else {
                continue
            }
            let stamp = item["modifiedTime"] as? String ?? ""
            if let known = scripts.first(where: { $0.id == id && $0.stamp == stamp }) {
                list.append(known)
            } else if let data = try? await api.downloadMedia(fileId: id) {
                list.append(DaysScript(id: id, name: name, text: String(decoding: data, as: UTF8.self), stamp: stamp))
            } else if let known = scripts.first(where: { $0.id == id }) {
                list.append(known)
            }
        }
        if list != scripts {
            scripts = list
            try? JSONEncoder().encode(list).write(to: file, options: .atomic)
        }
    }
}

extension Model {
    func daysCameraSideChanged() {
        daysAutoPreset()
        sceneUpdated(attachCamera: true, updateRemoteScene: false)
        if !isRecording {
            daysPickStereoMic()
        }
        storeSettings()
    }
}
