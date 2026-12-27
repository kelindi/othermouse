import Carbon.HIToolbox

/// ⇧⌘Esc anywhere toggles Pause (`Pause.toggle`). A registered system hotkey, not a key listener: only that exact
/// chord fires it, and the system swallows it, so it never reaches the app in front (plain Esc stays the app's).
/// Registered for the app's lifetime, so the same chord resumes.
@MainActor enum PauseHotKey {
    nonisolated(unsafe) private static var ref: EventHotKeyRef?
    nonisolated(unsafe) private static var handler: EventHandlerRef?

    static func register() {
        guard ref == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var received = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &received) == noErr,
                  received.signature == OSType(0x4F4D_5053), received.id == 1
            else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { MainActor.assumeIsolated { Pause.toggle() } }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4F4D_5053), id: 1)  // 'OMPS'
        let status = RegisterEventHotKey(UInt32(kVK_Escape), UInt32(cmdKey | shiftKey), id, GetApplicationEventTarget(),
                                         0, &ref)
        if installed != noErr || status != noErr {
            FileHandle.standardError.write(Data("TCUService: \(Pause.hotKeyLabel) hotkey unavailable (\(installed), \(status))\n".utf8))
        }
    }
}
