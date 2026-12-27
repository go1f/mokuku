import Carbon.HIToolbox
import Foundation
import PostureCore

/// 基于 Carbon HIToolbox 的宿主级全局快捷键中心，供多个内置插件共享并自动检测冲突。
@MainActor
final class GlobalHotkeyCenter {
    static let shared = GlobalHotkeyCenter()

    /// 四字符签名 `"MKKU"`。
    private static let signature: OSType = 0x4D4B4B55

    private struct Entry {
        let numericID: UInt32
        let owner: String
        let id: String
        let label: String
        let spec: HotkeySpec
        let handler: @MainActor () -> Void
        var hotKeyRef: EventHotKeyRef?
    }

    private var entries: [UInt32: Entry] = [:]
    private var nextNumericID: UInt32 = 1
    private var eventHandlerRef: EventHandlerRef?
    private var suspendDepth: Int = 0
    private var suspensionObservers: [UUID: @MainActor (Bool) -> Void] = [:]

    var isSuspended: Bool {
        suspendDepth > 0
    }

    private init() {}

    func observeSuspension(_ handler: @escaping @MainActor (Bool) -> Void) -> UUID {
        let token = UUID()
        suspensionObservers[token] = handler
        return token
    }

    func removeSuspensionObserver(_ token: UUID) {
        suspensionObservers.removeValue(forKey: token)
    }

    /// 录制快捷键时使用引用计数暂停全部全局热键，避免录制时误触发自身动作。
    func pushSuspension() {
        suspendDepth += 1
        if suspendDepth == 1 {
            for key in entries.keys {
                if let ref = entries[key]?.hotKeyRef {
                    UnregisterEventHotKey(ref)
                    entries[key]?.hotKeyRef = nil
                }
            }
            notifySuspensionObservers(true)
        }
    }

    func popSuspension() {
        guard suspendDepth > 0 else { return }
        suspendDepth -= 1
        if suspendDepth == 0 {
            for key in entries.keys {
                guard var entry = entries[key], entry.hotKeyRef == nil else { continue }
                entry.hotKeyRef = registerCarbon(entry)
                entries[key] = entry
            }
            notifySuspensionObservers(false)
        }
    }

    private func notifySuspensionObservers(_ suspended: Bool) {
        for observer in suspensionObservers.values {
            observer(suspended)
        }
    }

    @discardableResult
    func register(
        owner: String,
        id: String,
        label: String = "",
        spec: HotkeySpec,
        handler: @escaping @MainActor () -> Void
    ) -> Bool {
        guard spec.isValid else { return false }
        installHandlerIfNeeded()

        // 覆盖同 owner + id 的旧注册。
        if let existingKey = entries.first(where: { $0.value.owner == owner && $0.value.id == id })?.key {
            if let ref = entries[existingKey]?.hotKeyRef {
                UnregisterEventHotKey(ref)
            }
            entries.removeValue(forKey: existingKey)
        }

        let numericID = nextNumericID
        nextNumericID &+= 1
        if nextNumericID == 0 { nextNumericID = 1 }

        var entry = Entry(
            numericID: numericID,
            owner: owner,
            id: id,
            label: label.isEmpty ? id : label,
            spec: spec,
            handler: handler,
            hotKeyRef: nil
        )

        if !isSuspended {
            guard let ref = registerCarbon(entry) else { return false }
            entry.hotKeyRef = ref
        }
        entries[numericID] = entry
        return true
    }

    func unregisterAll(owner: String) {
        let keys = entries.compactMap { $0.value.owner == owner ? $0.key : nil }
        for key in keys {
            if let ref = entries[key]?.hotKeyRef {
                UnregisterEventHotKey(ref)
            }
            entries.removeValue(forKey: key)
        }
    }

    func conflictDescription(for spec: HotkeySpec, excludingOwner: String, excludingID: String) -> String? {
        guard let conflict = entries.values.first(where: {
            $0.spec == spec && !($0.owner == excludingOwner && $0.id == excludingID)
        }) else { return nil }
        return "与「\(conflict.label)」冲突"
    }

    private func registerCarbon(_ entry: Entry) -> EventHotKeyRef? {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: entry.numericID)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            entry.spec.keyCode,
            entry.spec.modifiers.carbonFlags,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        return status == noErr ? hotKeyRef : nil
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var ref: EventHandlerRef?
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == 0x4D4B4B55 else {
                return OSStatus(eventNotHandledErr)
            }
            let pressedID = hotKeyID.id
            Task { @MainActor in
                GlobalHotkeyCenter.shared.dispatch(id: pressedID)
            }
            return noErr
        }
        let result = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            nil,
            &ref
        )
        if result == noErr {
            eventHandlerRef = ref
        }
    }

    private func dispatch(id: UInt32) {
        guard !isSuspended, let entry = entries[id] else { return }
        entry.handler()
    }
}
