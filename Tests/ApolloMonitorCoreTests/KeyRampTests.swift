// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import XCTest
@testable import ApolloMonitorCore

final class KeyRampTests: XCTestCase {
    private func tap(_ ramp: inout KeyRamp, _ token: String = "up", at now: Double) -> KeyRamp.Move {
        ramp.move(token: token, .up, isRepeat: false, now: now, position: 0.5, grid: 54)
    }

    /// Where a hold from `start` has got to after `seconds`.
    private func hold(
        _ seconds: Double, from start: Double, _ direction: StepDirection = .up,
        every interval: Double = 0.03, grid: Double = KeyRamp.monitorGrid, flagged: Bool = true
    ) -> Double {
        var ramp = KeyRamp()
        var position = start
        XCTAssertEqual(ramp.move(token: "k", direction, isRepeat: false, now: 100,
                                 position: start, grid: grid), .tap)
        let first = 100 + (flagged ? 0.225 : interval)
        for i in 0...Int((seconds / interval).rounded()) {
            // The reported position is stale during a hold; it must not matter.
            if case .position(let p) = ramp.move(
                token: "k", direction, isRepeat: flagged, now: first + Double(i) * interval,
                position: start, grid: grid
            ) { position = p }
        }
        return position
    }

    func testEveryTapIsATap() {
        var ramp = KeyRamp()
        for i in 0..<5 {   // as fast as anyone taps
            XCTAssertEqual(tap(&ramp, at: 100 + Double(i) * 0.12), .tap)
        }
        XCTAssertEqual(tap(&ramp, "down", at: 100.5), .tap)
    }

    func testHoldCoversTheSameDistanceEverywhere() {
        for grid in [KeyRamp.monitorGrid, KeyRamp.lineGrid] {
            for start in [0.0, 0.2, 0.4, 0.7] {
                XCTAssertEqual(hold(1, from: start, grid: grid) - start, 0.25, accuracy: 0.02)
                XCTAssertEqual(hold(1, from: 1 - start, .down, grid: grid), 0.75 - start, accuracy: 0.02)
            }
        }
    }

    func testHoldSpeedDoesNotDependOnTheRepeatRate() {
        for interval in [0.03, 0.09, 0.15] {
            XCTAssertEqual(hold(3, from: 0, every: interval), 0.75, accuracy: 0.04, "\(interval)")
        }
    }

    func testHoldStopsAtTheEnds() {
        XCTAssertEqual(hold(6, from: 0.1), 1)
        XCTAssertEqual(hold(6, from: 0.9, .down), 0)
    }

    /// A lost repeat flag must not turn every repeat into a tap.
    func testUnflaggedRepeatsStillRampSlowly() {
        XCTAssertEqual(hold(1, from: 0.2, flagged: false), 0.45, accuracy: 0.03)
    }

    func testAStallIsNotABigJump() {
        var ramp = KeyRamp()
        _ = tap(&ramp, at: 100)
        for (now, expected) in [(100.2, KeyRamp.Move.none), (105, .position(30.0 / 54))] {
            XCTAssertEqual(ramp.move(token: "up", .up, isRepeat: true, now: now,
                                     position: 0.5, grid: 54), expected)
        }
    }

    func testTapAfterAHoldIsATap() {
        var ramp = KeyRamp()
        _ = tap(&ramp, at: 100)
        _ = ramp.move(token: "up", .up, isRepeat: true, now: 100.2, position: 0.5, grid: 54)
        XCTAssertEqual(tap(&ramp, at: 100.4), .tap)
    }
}
