// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import AppKit

/// Notes whether the key event now being delivered is an auto-repeat.
///
/// `HotkeyTap` hands over only a binding's token, which cannot tell a quick
/// second tap from a held key. This tap sits in front of it, reads the event's
/// own repeat flag and always passes the event on untouched. It must be started
/// after the `HotkeyTap`, since the newest tap sees events first.
final class KeyRepeatProbe {
    private(set) var isRepeat = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    func start() {
        guard tap == nil else { return }
        // keyDown and NX_SYSDEFINED (media keys). Not listen-only: those are
        // delivered without holding the event back, so could arrive too late.
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << 14)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                if let refcon {
                    Unmanaged<KeyRepeatProbe>.fromOpaque(refcon).takeUnretainedValue()
                        .note(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        tap = port
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    private func note(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        } else if type == .keyDown {
            isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        } else if type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 {
            isRepeat = ns.data1 & 0x1 == 1
        }
    }
}
