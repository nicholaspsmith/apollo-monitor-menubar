// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import Foundation

/// How far each event from a volume key moves the level.
///
/// A tap is one good-sized step. Holding then moves at a constant speed, worked
/// out from elapsed time rather than from the number of repeats: key repeats
/// arrive anywhere from every 30 ms to every 150 ms depending on the user's
/// Keyboard settings, and a fixed step per repeat is unusably fast at one end.
public struct KeyRamp {
    /// dB per tap.
    public static let tapStep = 3.0
    /// dB per second while held, for the monitor level.
    public static let monitorRate = 10.0
    /// The same for Line 3–4. Its range is 156 dB rather than 96, so it has to
    /// move faster to feel like the monitor keys.
    public static let lineRate = 20.0
    /// Nobody taps a key this fast, so a shorter gap is a repeat even if it was
    /// not flagged as one. Without this, a missed flag would make every repeat
    /// a full tap and run the level up at full speed.
    static let fastestTap: TimeInterval = 0.06
    /// Longest gap between repeats that counts towards a hold, so a stall does
    /// not come out as one big jump.
    static let longestGap: TimeInterval = 0.2

    private var token: String?
    private var last: TimeInterval = 0
    private var holding = false
    private var owed = 0.0

    public init() {}

    /// Whole dB to move for this event; 0 when a repeat has nothing due yet.
    /// `now` is a monotonic time in seconds.
    public mutating func step(
        token: String, isRepeat: Bool, now: TimeInterval, rate: Double = monitorRate
    ) -> Double {
        let gap = now - last
        let sameKey = token == self.token
        defer { self.token = token; last = now }

        guard sameKey, isRepeat || (gap >= 0 && gap < Self.fastestTap) else {
            holding = false
            owed = 0
            // A repeat with no press before it (the tap was down for it) starts
            // a hold rather than counting as a tap.
            return isRepeat ? 0 : Self.tapStep
        }
        // The first repeat marks the end of the system's initial delay, which is
        // not part of the hold.
        guard holding else { holding = true; return 0 }

        owed += min(max(gap, 0), Self.longestGap) * rate
        // The tolerance keeps a sum such as 0.9999999 from slipping a repeat.
        let due = (owed + 1e-6).rounded(.down)
        owed = max(0, owed - due)
        return due
    }
}
