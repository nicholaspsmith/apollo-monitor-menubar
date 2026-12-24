// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import XCTest
@testable import ApolloMonitorCore

final class KeyRampTests: XCTestCase {
    /// Total dB for a press held for `seconds` after the initial delay.
    private func hold(_ seconds: Double, every interval: Double, flagged: Bool = true,
                      rate: Double = KeyRamp.monitorRate) -> Double {
        var ramp = KeyRamp()
        var total = ramp.step(token: "up", isRepeat: false, now: 100)
        for i in 0...Int((seconds / interval).rounded()) {
            total += ramp.step(token: "up", isRepeat: flagged,
                               now: 100 + (flagged ? 0.225 : interval) + Double(i) * interval, rate: rate)
        }
        return total
    }

    func testEveryTapIsAFullStep() {
        var ramp = KeyRamp()
        for i in 0..<5 {   // as fast as anyone taps
            XCTAssertEqual(ramp.step(token: "up", isRepeat: false, now: 100 + Double(i) * 0.12), 3)
        }
        XCTAssertEqual(ramp.step(token: "down", isRepeat: false, now: 100.5), 3)
    }

    func testHoldSpeedDoesNotDependOnTheRepeatRate() {
        for interval in [0.03, 0.09, 0.15] {
            XCTAssertEqual(hold(3, every: interval), 3 + 30, accuracy: 1.5, "\(interval)")
        }
    }

    func testLineHoldsMoveTwiceAsFast() {
        for interval in [0.03, 0.15] {
            XCTAssertEqual(hold(3, every: interval, rate: KeyRamp.lineRate), 3 + 60, accuracy: 3)
        }
    }

    func testHoldIsLinear() {
        let one = hold(1, every: 0.03) - 3, four = hold(4, every: 0.03) - 3
        XCTAssertEqual(four, one * 4, accuracy: 4)
    }

    /// A lost repeat flag must not turn every repeat into a tap.
    func testUnflaggedRepeatsStillRampSlowly() {
        XCTAssertLessThanOrEqual(hold(1, every: 0.03, flagged: false), 14)
    }

    func testAStallIsNotABigJump() {
        var ramp = KeyRamp()
        _ = ramp.step(token: "up", isRepeat: false, now: 100)
        _ = ramp.step(token: "up", isRepeat: true, now: 100.2)
        XCTAssertLessThanOrEqual(ramp.step(token: "up", isRepeat: true, now: 105), 2)
    }

    func testTapAfterAHoldIsAFullStep() {
        var ramp = KeyRamp()
        _ = ramp.step(token: "up", isRepeat: false, now: 100)
        _ = ramp.step(token: "up", isRepeat: true, now: 100.2)
        XCTAssertEqual(ramp.step(token: "up", isRepeat: false, now: 100.4), 3)
    }
}
