import AppKit
import Carbon.HIToolbox

/// Global shortcut presets for the quick-search window. Registered with
/// RegisterEventHotKey, which needs no Accessibility permission.
enum HotKeyChoice: String, CaseIterable, Identifiable {
    case none, ctrlOptSpace, optSpace, cmdShiftSpace, ctrlOptF
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "None"
        case .ctrlOptSpace: return "⌃⌥Space"
        case .optSpace: return "⌥Space"
        case .cmdShiftSpace: return "⇧⌘Space"
        case .ctrlOptF: return "⌃⌥F"
        }
    }
    var keyAndMods: (UInt32, UInt32)? {
        switch self {
        case .none: return nil
        case .ctrlOptSpace: return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        case .optSpace: return (UInt32(kVK_Space), UInt32(optionKey))
        case .cmdShiftSpace: return (UInt32(kVK_Space), UInt32(cmdKey | shiftKey))
        case .ctrlOptF: return (UInt32(kVK_ANSI_F), UInt32(controlKey | optionKey))
        }
    }
}

final class HotKeyCenter {
    static let shared = HotKeyCenter()
    var onPress: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handlerInstalled = false
    /// False when another app already owns the chosen combination.
    private(set) var lastRegistrationOK = true

    func register(_ choice: HotKeyChoice) {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
        installHandler()
        guard let (key, mods) = choice.keyAndMods else { lastRegistrationOK = true; return }
        let id = EventHotKeyID(signature: OSType(0x4654484D), id: 1) // 'FTHM'
        let st = RegisterEventHotKey(key, mods, id, GetApplicationEventTarget(), 0, &ref)
        lastRegistrationOK = st == noErr
    }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKeyCenter.shared.onPress?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
