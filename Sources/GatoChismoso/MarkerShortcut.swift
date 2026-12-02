import Carbon

/// The shortcut only owns the key combination during an actual recording.
final class MarkerShortcut {
    private static let signature: OSType = 0x47434D4B // GCMK
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var mark: (() -> Void)?
    var isRegistered: Bool { hotKey != nil }

    @discardableResult
    func register(mark: @escaping () -> Void) -> Bool {
        if isRegistered { return true }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard result == noErr, key.signature == MarkerShortcut.signature, key.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            Unmanaged<MarkerShortcut>.fromOpaque(context).takeUnretainedValue().mark?()
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_G), UInt32(controlKey | optionKey | cmdKey),
                                         id, GetApplicationEventTarget(), 0, &hotKey)
        guard result == noErr else { unregister(); return false }
        self.mark = mark
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
        mark = nil
    }

    deinit { unregister() }
}
