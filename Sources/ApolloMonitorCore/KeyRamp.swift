// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import Foundation

/// Turns the events of a volume key into level changes.
///
/// A tap is one good-sized step in dB. Holding moves the knob position instead,
/// at a constant share of its travel per second: the bar is what people watch,
/// and dB are not spread evenly along it, so a constant dB rate crawls at the
/// bottom and races at the top. The speed comes from elapsed time, not from the
/// number of repeats, which arrive every 30 to 150 ms depending on the user's
/// Keyboard settings.
public struct KeyRamp {
    public enum Move: Equatable {
        /// Step the level by `tapStep` dB.
        case tap
        /// Set the knob to this position, 0...1.
        case position(Double)
        /// Held, with nothing to send for this repeat.
        case none
    }

    /// dB per tap.
    public static let tapStep = 3.0
    /// Share of the knob's travel per second while held: end to end in 4 s.
    public static let holdRate = 0.25
    /// Positions `CRMonitorLevelTapered` can hold: multiples of 1/54.
    public static let monitorGrid = 54.0
    /// The Line 3–4 send takes any position; this only avoids needless writes.
    public static let lineGrid = 400.0
    /// Nobody taps a key this fast, so a shorter gap is a repeat even if it was
    /// not flagged as one. Without this, a missed flag would make every repeat
    /// a full tap and run the level up at full speed.
    static let fastestTap: TimeInterval = 0.06
    /// Longest gap between repeats that counts towards a hold, so a stall does
    /// not come out as one big jump.
    static let longestGap: TimeInterval = 0.2

    private var token: String?
    private var last: TimeInterval = 0
    /// Where the hold has got to, kept here because the engine's own reports
    /// lag behind the writes.
    private var held: Double?
    private var sent = 0.0

    public init() {}

    /// `position` is the knob's current position, read only when a hold starts.
    /// `now` is a monotonic time in seconds.
    public mutating func move(
        token: String, _ direction: StepDirection, isRepeat: Bool,
        now: TimeInterval, position: Double, grid: Double
    ) -> Move {
        let gap = now - last
        let sameKey = token == self.token
        self.token = token
        last = now

        guard isRepeat || (sameKey && gap >= 0 && gap < Self.fastestTap) else {
            held = nil
            return .tap
        }
        // The first repeat marks the end of the system's initial delay, which is
        // not part of the hold.
        guard sameKey, let from = held else {
            held = KnobPosition.clampTapered(position)
            sent = (held! * grid).rounded()
            return .none
        }
        let distance = min(max(gap, 0), Self.longestGap) * Self.holdRate
        let to = KnobPosition.clampTapered(direction == .up ? from + distance : from - distance)
        held = to
        let slot = (to * grid).rounded()
        guard slot != sent else { return .none }
        sent = slot
        return .position(slot / grid)
    }
}
