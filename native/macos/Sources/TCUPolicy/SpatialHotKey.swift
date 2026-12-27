import Carbon.HIToolbox
import AppKit

/// An exact opt-in Carbon hotkey, not continuous keyboard monitoring.
@MainActor enum SpatialHotKey {
    static let label = "⌃⌥⌘P"
    static let commentsLabel = "⌃⌥⌘C"
    nonisolated(unsafe) private static var commentsRef: EventHotKeyRef?
    static var commentsRegistered:Bool { commentsRef != nil }
    nonisolated(unsafe) private static var ref: EventHotKeyRef?
    nonisolated(unsafe) private static var handler: EventHandlerRef?
    static var isRegistered: Bool { ref != nil }

    static func register() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var received = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &received) == noErr,
                  received.signature == OSType(0x4F4D_5350), [2,3].contains(received.id)
            else { return OSStatus(eventNotHandledErr) }
            let identifier=received.id
            DispatchQueue.main.async { MainActor.assumeIsolated { if identifier==2 { SpatialPanelController.shared.beginFromFrontmost() } else { SpatialReviewBoard.shared.showFromFrontmost() } } }
            return noErr
        }, 1, &spec, nil, &handler)
        guard installed == noErr else { return }
        let id = EventHotKeyID(signature: OSType(0x4F4D_5350), id: 2) // 'OMSP'
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey),
                                         id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr {
            ref = nil
            FileHandle.standardError.write(Data("Other Mouse: Point & delegate hotkey unavailable; use menu.\n".utf8))
        }
        let commentsID=EventHotKeyID(signature:OSType(0x4F4D_5350),id:3)
        let commentsStatus=RegisterEventHotKey(UInt32(kVK_ANSI_C),UInt32(controlKey | optionKey | cmdKey),commentsID,GetApplicationEventTarget(),0,&commentsRef)
        if commentsStatus != noErr {commentsRef=nil; FileHandle.standardError.write(Data("Other Mouse: Comments hotkey unavailable; use menu.\n".utf8))}
    }
}
