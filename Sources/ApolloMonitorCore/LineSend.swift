// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import Foundation

/// Resolve the stereo virtual channel and its cue send by name across Apollo layouts.
public struct LineSend: Equatable {
    public init() {}
    private var input: String?
    private var source: String?
    private var send: String?
    private var stereo = false
    private var active = false
    private var cue = false
    public private(set) var tapered: Double?
    public private(set) var db: Double?
    /// Levels written by `step` that the engine has not echoed back yet. An echo
    /// takes about 65 ms, longer than the gap between steps in a hold.
    private var unconfirmed: [Double] = []

    public var available: Bool {
        stereo && active && cue && tapered != nil && db != nil
    }

    public func write(position: Double) -> Data? {
        guard available, let send else { return nil }
        return StateTreeCodec.set(send + "/GainTapered/value", KnobPosition.clampTapered(position))
    }

    /// Range of the send's gain that the keys step through. The engine goes on
    /// down to -144 (off), but nothing is audible there.
    public static let quietest = -96.0
    public static let off = -144.0
    public static let loudest = 12.0

    /// One key press: moves the send by `step` dB, snapped to whole dB like the
    /// monitor level. Stepping below `quietest` turns the send off, and stepping
    /// up from off starts at `quietest`. Records the new level straight away so
    /// key repeats compound instead of racing the engine's echo.
    public mutating func step(_ direction: StepDirection, by step: Double) -> Data? {
        guard available, let send, let current = db, current.isFinite else { return nil }
        let next: Double
        switch direction {
        case .up:
            next = current < Self.quietest
                ? Self.quietest : min(Self.loudest, current.rounded(.down) + step)
        case .down:
            let lowered = current.rounded(.up) - step
            next = lowered < Self.quietest ? Self.off : lowered
        }
        db = next
        unconfirmed.append(next)
        return StateTreeCodec.set(send + "/Gain/value", next)
    }

    /// Drops the echo of a step that a later one has already replaced; taking it
    /// would pull the level back and lose steps. Any other value is a change
    /// made elsewhere, and wins.
    private mutating func receiveGain(_ value: Double?) {
        if let value, let i = unconfirmed.firstIndex(where: { abs($0 - value) < 0.001 }) {
            unconfirmed.removeFirst(i + 1)
            if !unconfirmed.isEmpty { return }
        } else {
            unconfirmed = []
        }
        db = value
    }

    public mutating func receive(_ message: StateTreeMessage, device: Int) -> [Data] {
        let inputs = Paths.device(device) + "/inputs"
        let path = message.path
        let props = message.value?["properties"]
        let name = props?["Name"]?["value"]?.stringValue
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        func children() -> [Data] {
            (message.value?["children"]?.objectKeys ?? []).compactMap(Int.init).map {
                StateTreeCodec.get(path + "/\($0)")
            }
        }
        func observe(_ keys: [String]) -> [Data] {
            keys.flatMap { key in
                let leaf = path + "/" + key + "/value"
                return [StateTreeCodec.subscribe(leaf), StateTreeCodec.get(leaf)]
            }
        }
        if path == inputs { return children() }
        if "/" + parent == inputs, name == "VIRTUAL 1" {
            input = path
            return observe(["Stereo", "Active"]) + [StateTreeCodec.get(path + "/sends")]
        }
        // The physical LINE 3/4 output also has this name, but its source is cue2.
        if "/" + parent == Paths.outputs(device), name == "LINE 3/4",
           let mix = props?["MixInSource"]?["value"]?.stringValue, ["cue", "mon"].contains(mix) {
            source = path + "/MixInSource/value"
            return observe(["MixInSource"])
        }
        if path == source { cue = message.value?.stringValue == "cue" }
        guard let input else { return [] }
        switch path {
        case input + "/Stereo/value": stereo = message.value?.boolValue == true
        case input + "/Active/value": active = message.value?.boolValue == true
        case input + "/sends": return children()
        default: break
        }
        if "/" + parent == input + "/sends", name == "LINE 3-4" {
            send = path
            return observe(["Gain", "GainTapered"])
        }
        if let send {
            if path == send + "/Gain/value" { receiveGain(message.value?.doubleValue) }
            if path == send + "/GainTapered/value" { tapered = message.value?.doubleValue }
        }
        return []
    }
}
