// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreFoundation
import XCTest
@testable import MonitorFlux

/// F-11 (audit 2026-10-23): explicit, idempotent, restartable lifetimes for the global-shortcut
/// registrations and the media-key tap. No real hot key is registered and no real event tap is
/// created: the center uses a balance-checking fake registrar, and the tap is a plain
/// `CFMachPort` standing in through `MediaKeyTapIO`.
@MainActor
final class CallbackLifetimeTests: XCTestCase {
    // MARK: - Hot keys

    /// Tracks live tokens and fails on unbalanced or foreign unregistration.
    final class BalancedRegistrar: HotKeyRegistering {
        var onPress: ((UInt32) -> Void)?
        private(set) var live: Set<ObjectIdentifier> = []
        private(set) var registered = 0

        func register(keyCode: UInt32, modifiers: UInt32, actionID: UInt32) -> HotKeyToken? {
            let token = HotKeyToken(carbonRef: nil)
            live.insert(ObjectIdentifier(token))
            registered += 1
            return token
        }

        func unregister(_ token: HotKeyToken) {
            XCTAssertNotNil(live.remove(ObjectIdentifier(token)), "unbalanced or repeated unregister")
        }
    }

    private func shortcut(_ keyCode: UInt32) -> GlobalShortcut {
        GlobalShortcut(keyCode: keyCode, carbonModifiers: 256)
    }

    func testTokensBalanceAcrossReplaceStopAndRestart() {
        let fake = BalancedRegistrar()
        let center = HotKeyCenter(registrar: fake)
        center.update([.brightnessUp: shortcut(10), .volumeUp: shortcut(11)])
        XCTAssertEqual(fake.live.count, 2)
        center.update([.contrastUp: shortcut(12)]) // replace
        XCTAssertEqual(fake.live.count, 1)

        center.stop()
        XCTAssertTrue(fake.live.isEmpty)
        center.stop() // idempotent: no second unregister
        XCTAssertTrue(fake.live.isEmpty)

        center.update([.volumeDown: shortcut(13)]) // restartable
        XCTAssertEqual(fake.live.count, 1)
        center.stop()
        XCTAssertTrue(fake.live.isEmpty)
        XCTAssertEqual(fake.registered, 4)
    }

    func testStopClearsConflictsAndRejectsLaterPresses() {
        let fake = BalancedRegistrar()
        let center = HotKeyCenter(registrar: fake)
        var fired: [HotKeyAction] = []
        center.onAction = { fired.append($0) }
        center.update([.brightnessUp: shortcut(10), .volumeUp: GlobalShortcut(keyCode: 11, carbonModifiers: 0)])
        XCTAssertEqual(center.conflictedActions, [.volumeUp])

        fake.onPress?(HotKeyAction.brightnessUp.hotKeyID)
        center.stop()
        XCTAssertTrue(center.conflictedActions.isEmpty)
        fake.onPress?(HotKeyAction.brightnessUp.hotKeyID) // a press delivered after shutdown
        XCTAssertEqual(fired, [.brightnessUp])
    }

    func testPressForAReplacedRegistrationIsDropped() {
        let fake = BalancedRegistrar()
        let center = HotKeyCenter(registrar: fake)
        var fired: [HotKeyAction] = []
        center.onAction = { fired.append($0) }
        center.update([.brightnessUp: shortcut(10)])
        center.update([.volumeUp: shortcut(11)])
        fake.onPress?(HotKeyAction.brightnessUp.hotKeyID)
        fake.onPress?(HotKeyAction.volumeUp.hotKeyID)
        XCTAssertEqual(fired, [.volumeUp])
    }

    func testPressAfterCenterReleaseIsInert() {
        let fake = BalancedRegistrar()
        var fired = false
        do {
            let center = HotKeyCenter(registrar: fake)
            center.onAction = { _ in fired = true }
            center.update([.brightnessUp: shortcut(10)])
            center.stop()
        }
        fake.onPress?(HotKeyAction.brightnessUp.hotKeyID)
        XCTAssertFalse(fired)
        XCTAssertTrue(fake.live.isEmpty)
    }

    // MARK: - Media-key tap

    /// Hands out plain mach ports (never an event tap) and records enable calls.
    final class FakeTapIO {
        var trusted = true
        private(set) var ports: [CFMachPort] = []
        private(set) var enabled: [ObjectIdentifier: Bool] = [:]

        var io: MediaKeyTapIO {
            MediaKeyTapIO(
                isTrusted: { [unowned self] in trusted },
                createTap: { [unowned self] _ in
                    let port = CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil)
                    if let port { ports.append(port) }
                    return port
                },
                setEnabled: { [unowned self] port, on in enabled[ObjectIdentifier(port)] = on },
                isEnabled: { [unowned self] port in enabled[ObjectIdentifier(port)] ?? false }
            )
        }

        func simulateSystemDisable(_ port: CFMachPort) { enabled[ObjectIdentifier(port)] = false }
    }

    private func isScheduled(_ source: CFRunLoopSource) -> Bool {
        CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func testTapStopDisablesRemovesAndInvalidatesIdempotently() throws {
        let fake = FakeTapIO()
        let service = KeyboardControlService(io: fake.io)
        XCTAssertTrue(service.start())
        let port = try XCTUnwrap(fake.ports.first)
        let source = try XCTUnwrap(service.installedRunLoopSource)
        XCTAssertTrue(isScheduled(source))
        XCTAssertTrue(fake.io.isEnabled(port))
        XCTAssertTrue(service.start(), "already running and enabled: no second tap")
        XCTAssertEqual(fake.ports.count, 1)

        service.stop()
        XCTAssertFalse(service.isActive)
        XCTAssertFalse(fake.io.isEnabled(port))
        XCTAssertFalse(isScheduled(source))
        XCTAssertFalse(CFRunLoopSourceIsValid(source))
        XCTAssertFalse(CFMachPortIsValid(port))
        XCTAssertNil(service.installedRunLoopSource)
        service.stop() // double stop is a no-op

        XCTAssertTrue(service.start(), "restartable after stop")
        XCTAssertEqual(fake.ports.count, 2)
        XCTAssertTrue(CFMachPortIsValid(fake.ports[1]))
        service.stop()
    }

    func testSystemDisabledTapIsRecreatedNotLeaked() throws {
        let fake = FakeTapIO()
        let service = KeyboardControlService(io: fake.io)
        service.start()
        let first = try XCTUnwrap(fake.ports.first)
        fake.simulateSystemDisable(first)
        XCTAssertTrue(service.start())
        XCTAssertFalse(CFMachPortIsValid(first), "the disabled tap is invalidated before replacement")
        XCTAssertEqual(fake.ports.count, 2)
        service.stop()
    }

    func testReleasingARunningServiceTearsDownItsTap() throws {
        let fake = FakeTapIO()
        var service: KeyboardControlService? = KeyboardControlService(io: fake.io)
        service?.start()
        let port = try XCTUnwrap(fake.ports.first)
        let source = try XCTUnwrap(service?.installedRunLoopSource)
        weak let released = service
        service = nil
        XCTAssertNil(released)
        XCTAssertFalse(isScheduled(source))
        XCTAssertFalse(CFMachPortIsValid(port))
        XCTAssertEqual(fake.io.isEnabled(port), false)
    }

    func testUntrustedStartCreatesNothing() {
        let fake = FakeTapIO()
        fake.trusted = false
        let service = KeyboardControlService(io: fake.io)
        XCTAssertFalse(service.start())
        XCTAssertTrue(fake.ports.isEmpty)
        XCTAssertNil(service.installedRunLoopSource)
    }

    func testRecordingTakeoverSurvivesRestart() {
        let fake = FakeTapIO()
        let service = KeyboardControlService(io: fake.io)
        var recorded: [MediaKeyShortcut] = []
        var dispatched = 0
        service.mediaBindings = [MediaKeyShortcut(keyCode: MediaKey.brightnessUp, control: false, shift: false): .brightnessUp]
        service.onAction = { _ in dispatched += 1; return true }
        service.onRecordShortcut = { recorded.append($0) }
        service.start()
        service.stop()
        service.start()
        XCTAssertTrue(service.handleKeyDown(keyCode: MediaKey.brightnessUp, control: false, shift: false, command: false))
        XCTAssertTrue(service.consumeKeyUp(keyCode: MediaKey.brightnessUp))
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(dispatched, 0, "an armed recorder still claims the key after a restart")
        service.stop()
    }
}
