// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Carbon.HIToolbox
import Foundation

/// An opaque handle to a registered hot key, returned by a registrar so the center can
/// unregister it later. Carbon tokens carry the `EventHotKeyRef`; fakes carry nil.
final class HotKeyToken {
    let carbonRef: EventHotKeyRef?
    init(carbonRef: EventHotKeyRef?) {
        self.carbonRef = carbonRef
    }
}

/// Abstracts global hot-key registration so the center's conflict bookkeeping is testable
/// without Carbon — tests inject a fake that can simulate "this combo is already taken".
@MainActor
protocol HotKeyRegistering: AnyObject {
    /// Invoked with a pressed hot key's action id.
    var onPress: ((UInt32) -> Void)? { get set }
    /// Register a hot key, or return nil if it couldn't be registered (e.g. a conflict).
    func register(keyCode: UInt32, modifiers: UInt32, actionID: UInt32) -> HotKeyToken?
    func unregister(_ token: HotKeyToken)
}

/// Registers the user's custom global shortcuts and routes presses to `onAction`, tracking
/// which ones failed to register (because another app already owns the combo). Carbon hot
/// keys fire system-wide without intercepting every keystroke and need no Accessibility
/// permission. Carbon delivers presses on the main event target, so this is `@MainActor`.
@MainActor
final class HotKeyCenter {
    var onAction: ((HotKeyAction) -> Void)?
    /// Actions whose shortcut couldn't be registered (already taken by another app).
    private(set) var conflictedActions: Set<HotKeyAction> = []

    private let registrar: HotKeyRegistering
    private var tokens: [HotKeyAction: HotKeyToken] = [:]

    init(registrar: HotKeyRegistering = CarbonHotKeyRegistrar()) {
        self.registrar = registrar
        registrar.onPress = { [weak self] actionID in
            // Only an action registered right now dispatches: a press delivered after `stop()`,
            // or for a registration `update` already replaced, is dropped.
            guard let self,
                  let action = HotKeyAction.allCases.first(where: { $0.hotKeyID == actionID }),
                  self.tokens[action] != nil
            else {
                return
            }
            self.onAction?(action)
        }
    }

    /// Replace all registrations with `shortcuts`; returns the actions that failed to
    /// register (conflicts), and stores them on `conflictedActions`.
    @discardableResult
    func update(_ shortcuts: [HotKeyAction: GlobalShortcut]) -> Set<HotKeyAction> {
        unregisterAll()

        var conflicts: Set<HotKeyAction> = []
        // Skip only a genuinely empty shortcut (the legacy-migration `0,0` sentinel). Carbon key
        // code 0 is `kVK_ANSI_A`, so a modified combo on the A key (⌘A) is real and must register —
        // filtering on `keyCode != 0` alone silently dropped it.
        for (action, shortcut) in shortcuts where shortcut.keyCode != 0 || shortcut.carbonModifiers != 0 {
            guard shortcut.isSafeForGlobalRegistration else {
                conflicts.insert(action)
                continue
            }
            if let token = registrar.register(
                keyCode: shortcut.keyCode,
                modifiers: shortcut.carbonModifiers,
                actionID: action.hotKeyID
            ) {
                tokens[action] = token
            } else {
                conflicts.insert(action)
            }
        }
        conflictedActions = conflicts
        return conflicts
    }

    /// The explicit end of this center's registrations (app termination): unregister every
    /// token and drop pending conflicts, after which presses no longer dispatch. Idempotent,
    /// and not terminal — a later `update` registers again. There is deliberately no deinit
    /// teardown: `registrar` is main-actor state a nonisolated deinit cannot call; the Carbon
    /// registrar instead releases its own native registrations in its deinit.
    func stop() {
        unregisterAll()
        conflictedActions = []
    }

    private func unregisterAll() {
        for token in tokens.values {
            registrar.unregister(token)
        }
        tokens.removeAll()
    }
}

/// The Carbon handler's callback context. The installed handler retains it, so Carbon never
/// holds a pointer to the registrar itself; a press racing the registrar's release finds nil.
private final class CarbonHotKeyRelay {
    weak var registrar: CarbonHotKeyRegistrar?
    init(_ registrar: CarbonHotKeyRegistrar) { self.registrar = registrar }
}

/// The native Carbon handles one registrar owns. A plain (nonisolated) class so its `deinit`
/// can release whatever is still live when the registrar goes away — a main-actor class's
/// nonisolated deinit cannot touch these handles itself. Only the registrar mutates it, on the
/// main actor.
private final class CarbonHotKeyHandles {
    var eventHandler: EventHandlerRef?
    /// Retained for exactly as long as `eventHandler` is installed.
    var handlerContext: Unmanaged<CarbonHotKeyRelay>?
    /// Every registration issued and not yet unregistered.
    var liveRefs: [ObjectIdentifier: EventHotKeyRef] = [:]

    deinit {
        for ref in liveRefs.values {
            UnregisterEventHotKey(ref)
        }
        removeHandler()
    }

    func removeHandler() {
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
        eventHandler = nil
        handlerContext?.release()
        handlerContext = nil
    }
}

/// Carbon-backed registrar: `RegisterEventHotKey` plus one `kEventHotKeyPressed` handler. The
/// handler exists only while at least one hot key is registered: it is installed with the first
/// registration and removed with the last, and anything still live is released when the
/// registrar is (see `CarbonHotKeyHandles`).
@MainActor
final class CarbonHotKeyRegistrar: HotKeyRegistering {
    var onPress: ((UInt32) -> Void)?
    private let handles = CarbonHotKeyHandles()
    // 'MFlx' — a four-char signature so our hot-key ids don't collide with other apps'.
    private let signature: OSType = 0x4D_46_6C_78

    func register(keyCode: UInt32, modifiers: UInt32, actionID: UInt32) -> HotKeyToken? {
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: signature, id: actionID)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            id,
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            removeHandlerIfUnused()
            return nil
        }
        let token = HotKeyToken(carbonRef: ref)
        handles.liveRefs[ObjectIdentifier(token)] = ref
        return token
    }

    /// Idempotent: a token unregisters once; repeats (or foreign tokens) are no-ops.
    func unregister(_ token: HotKeyToken) {
        guard let ref = handles.liveRefs.removeValue(forKey: ObjectIdentifier(token)) else {
            return
        }
        UnregisterEventHotKey(ref)
        removeHandlerIfUnused()
    }

    private func removeHandlerIfUnused() {
        if handles.liveRefs.isEmpty {
            handles.removeHandler()
        }
    }

    private func installHandlerIfNeeded() {
        guard handles.eventHandler == nil else {
            return
        }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let context = Unmanaged.passRetained(CarbonHotKeyRelay(self))
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, userData in
                guard let event, let userData else {
                    return noErr
                }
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
                guard status == noErr else {
                    return noErr
                }
                let id = hotKeyID.id
                // Carbon delivers hot-key events on the main event target (main thread).
                MainActor.assumeIsolated {
                    let relay = Unmanaged<CarbonHotKeyRelay>.fromOpaque(userData).takeUnretainedValue()
                    relay.registrar?.onPress?(id)
                }
                return noErr
            },
            1,
            &spec,
            context.toOpaque(),
            &handler
        )
        if status == noErr, let handler {
            handles.eventHandler = handler
            handles.handlerContext = context
        } else {
            context.release()
        }
    }
}
