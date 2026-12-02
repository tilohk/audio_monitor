import Carbon.HIToolbox

/// A system-wide hotkey through Carbon's RegisterEventHotKey. It works while Ableton is in front
/// and needs no Accessibility permission (unlike a global NSEvent monitor).
final class HotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    /// `nil` if the key combination is already taken by another app.
    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hotKey.action() }
            return noErr
        }, 1, &spec, me, &handlerRef)
        guard installed == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x414D_5243), id: 1) // "AMRC"
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(),
                                  0, &hotKeyRef) == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
    }

    /// ⌃⌥⌘ plus a letter key (only the keys this app uses).
    static func controlOptionCommand(_ letter: Character, action: @escaping () -> Void) -> HotKey? {
        let codes: [Character: Int] = ["R": kVK_ANSI_R]
        guard let code = codes[letter] else { return nil }
        return HotKey(keyCode: code, modifiers: controlKey | optionKey | cmdKey, action: action)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
