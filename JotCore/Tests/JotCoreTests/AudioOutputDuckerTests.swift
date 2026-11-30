// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import CoreAudio
import XCTest
@testable import JotCore

final class AudioOutputDuckerTests: XCTestCase {
    private final class MockHardware: AudioOutputHardware, @unchecked Sendable {
        var deviceID: AudioDeviceID? = 42
        var volumeSettable = true
        var volume: Float = 0.75
        var muteSettable = true
        var muted = false
        var setVolumeCalls: [Float] = []
        var setMuteCalls: [Bool] = []

        func defaultOutputDeviceID() -> AudioDeviceID? { deviceID }
        func isVirtualMainVolumeSettable(deviceID: AudioDeviceID) -> Bool { volumeSettable }
        func getVirtualMainVolume(deviceID: AudioDeviceID) -> Float? { volume }
        func setVirtualMainVolume(_ newVolume: Float, deviceID: AudioDeviceID) -> Bool {
            guard volumeSettable else { return false }
            volume = newVolume
            setVolumeCalls.append(newVolume)
            return true
        }
        func isMuteSettable(deviceID: AudioDeviceID) -> Bool { muteSettable }
        func isMuted(deviceID: AudioDeviceID) -> Bool? { muted }
        func setMuted(_ newMuted: Bool, deviceID: AudioDeviceID) -> Bool {
            guard muteSettable else { return false }
            muted = newMuted
            setMuteCalls.append(newMuted)
            return true
        }
    }

    func testDucksAndRestoresVirtualMainVolume() {
        let hw = MockHardware()
        hw.volume = 0.80
        let ducker = AudioOutputDucker(hardware: hw)

        ducker.duck(targetLevel: 0.15)
        XCTAssertTrue(ducker.isDucked)
        XCTAssertEqual(hw.volume, 0.15, accuracy: 0.001)

        // Second duck while already ducked is idempotent and does not clobber baseline
        ducker.duck(targetLevel: 0.10)
        XCTAssertEqual(hw.setVolumeCalls.count, 1)

        ducker.restore()
        XCTAssertFalse(ducker.isDucked)
        XCTAssertEqual(hw.volume, 0.80, accuracy: 0.001)

        // Second restore is a safe no-op
        ducker.restore()
        XCTAssertEqual(hw.setVolumeCalls.count, 2)
    }

    func testNeverRaisesVolumeWhenAlreadyQuieterThanTarget() {
        let hw = MockHardware()
        hw.volume = 0.10
        let ducker = AudioOutputDucker(hardware: hw)

        ducker.duck(targetLevel: 0.25)
        XCTAssertFalse(ducker.isDucked)
        XCTAssertEqual(hw.volume, 0.10, accuracy: 0.001)
        XCTAssertTrue(hw.setVolumeCalls.isEmpty)
    }

    func testFallsBackToMuteWhenVirtualVolumeUnsupported() {
        let hw = MockHardware()
        hw.volumeSettable = false
        hw.muteSettable = true
        hw.muted = false
        let ducker = AudioOutputDucker(hardware: hw)

        ducker.duck(targetLevel: 0.20)
        XCTAssertTrue(ducker.isDucked)
        XCTAssertTrue(hw.muted)

        ducker.restore()
        XCTAssertFalse(ducker.isDucked)
        XCTAssertFalse(hw.muted)
    }

    func testSafeNoOpOnFixedLevelDACWithNeitherVolumeNorMute() {
        let hw = MockHardware()
        hw.volumeSettable = false
        hw.muteSettable = false
        let ducker = AudioOutputDucker(hardware: hw)

        ducker.duck(targetLevel: 0.15)
        XCTAssertFalse(ducker.isDucked)
        XCTAssertTrue(hw.setVolumeCalls.isEmpty)
        XCTAssertTrue(hw.setMuteCalls.isEmpty)
        ducker.restore()
    }

    func testMuteTargetPrefersMutePropertyWhenAvailable() {
        let hw = MockHardware()
        hw.volumeSettable = true
        hw.muteSettable = true
        hw.muted = false
        let ducker = AudioOutputDucker(hardware: hw)

        ducker.duck(targetLevel: 0.0)
        XCTAssertTrue(ducker.isDucked)
        XCTAssertTrue(hw.muted)
        XCTAssertTrue(hw.setVolumeCalls.isEmpty)

        ducker.restore()
        XCTAssertFalse(hw.muted)
    }
}
