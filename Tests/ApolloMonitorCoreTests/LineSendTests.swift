// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import XCTest
@testable import ApolloMonitorCore

final class LineSendTests: XCTestCase {
    func testOnlyLinkedVirtualCueReceivesWrites() {
        var line = LineSend()
        func push(_ path: String, _ value: StateTreeValue) {
            _ = line.receive(.init(path: "/devices/0/" + path, value: value), device: 0)
        }
        func node(_ name: String, _ mix: String = "") -> StateTreeValue {
            .object(["properties": .object([
                "Name": .object(["value": .string(name)]),
                "MixInSource": .object(["value": .string(mix)])
            ])])
        }
        push("outputs/1", node("LINE 3/4", "cue"))
        push("outputs/6", node("LINE 3/4", "cue2"))
        push("outputs/1/MixInSource/value", .string("cue"))
        push("inputs/12", node("VIRTUAL 1"))
        push("inputs/12/Active/value", .bool(true))
        push("inputs/12/Stereo/value", .bool(true))
        let send = "inputs/12/sends/3"
        push(send, node("LINE 3-4"))
        push(send + "/Gain/value", .number(-8.9))
        XCTAssertNil(line.write(percent: 50))
        push(send + "/GainTapered/value", .number(0.62))
        push("inputs/0/sends/3", node("LINE 3-4"))
        XCTAssertEqual(line.write(percent: 50),
                       StateTreeCodec.set("/devices/0/inputs/12/sends/3/GainTapered/value", 0.5))
        push("outputs/1/MixInSource/value", .string("mon"))
        XCTAssertNil(line.write(percent: 50))
        push("outputs/1/MixInSource/value", .string("cue"))
        push("inputs/12/Stereo/value", .bool(false))
        XCTAssertNil(line.write(percent: 50))
    }
}
