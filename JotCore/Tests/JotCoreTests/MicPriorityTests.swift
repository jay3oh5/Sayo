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

final class MicPriorityTests: XCTestCase {
    private let settings = SettingsStore()

    private let razer = AudioInputDevices.Device(
        id: 101,
        name: "Razer Seiren Mini",
        uid: "usb-razer-1532-0531",
        transportLabel: "1532:0531"
    )
    private let sonyBT = AudioInputDevices.Device(
        id: 102,
        name: "WH-1000XM3",
        uid: "bt-sony-wh1000xm3",
        transportLabel: "Bluetooth"
    )
    private let builtIn = AudioInputDevices.Device(
        id: 103,
        name: "Internal Microphone",
        uid: "builtin-mic",
        transportLabel: "Built-in"
    )
    private let virtualMic = AudioInputDevices.Device(
        id: 104,
        name: "BlackHole 2ch",
        uid: "virtual-blackhole",
        transportLabel: "Virtual"
    )

    override func setUp() {
        clearDefaults()
    }

    override func tearDown() {
        clearDefaults()
    }

    private func clearDefaults() {
        UserDefaults.standard.removeObject(forKey: SettingsStore.micPriorityListKey)
        UserDefaults.standard.removeObject(forKey: "preferredInputDeviceUID")
        UserDefaults.standard.removeObject(forKey: "restoreMicAfterDictation")
    }

    // MARK: - Priority resolution

    func testFirstConnectedDeviceWins() {
        let list: [MicPriorityEntry] = [
            MicPriorityEntry(device: razer),
            .systemDefault,
            MicPriorityEntry(device: builtIn),
        ]
        let resolved = SettingsStore.resolveMicrophone(
            priorityList: list,
            connectedDevices: [builtIn, razer]
        )
        XCTAssertEqual(resolved, .device(MicPriorityEntry(device: razer)))
        XCTAssertEqual(resolved.targetDeviceUID, razer.uid)
        XCTAssertEqual(resolved.activeEntryID, razer.uid)
    }

    func testUnpluggedHigherPriorityDeviceIsSkipped() {
        let list: [MicPriorityEntry] = [
            MicPriorityEntry(device: sonyBT),
            MicPriorityEntry(device: builtIn),
            .systemDefault,
        ]
        // Sony BT is unplugged; Built-in is connected and above System default.
        let resolved = SettingsStore.resolveMicrophone(
            priorityList: list,
            connectedDevices: [builtIn, virtualMic]
        )
        XCTAssertEqual(resolved, .device(MicPriorityEntry(device: builtIn)))
        XCTAssertEqual(resolved.targetDeviceUID, builtIn.uid)
        XCTAssertEqual(resolved.activeEntryID, builtIn.uid)
    }

    func testSystemDefaultStopsFallbackEvenWhenLowerDevicesAreConnected() {
        let list: [MicPriorityEntry] = [
            MicPriorityEntry(device: razer),
            .systemDefault,
            MicPriorityEntry(device: builtIn),
            MicPriorityEntry(device: virtualMic),
        ]
        // Razer is unplugged; System default is reached at #2 before Built-in at #3.
        let resolved = SettingsStore.resolveMicrophone(
            priorityList: list,
            connectedDevices: [builtIn, virtualMic]
        )
        XCTAssertEqual(resolved, .systemDefault)
        XCTAssertNil(resolved.targetDeviceUID)
        XCTAssertEqual(resolved.activeEntryID, MicPriorityEntry.systemDefaultUID)
    }

    func testSystemDefaultAtTopAlwaysResolvesToSystemDefault() {
        let list: [MicPriorityEntry] = [
            .systemDefault,
            MicPriorityEntry(device: razer),
            MicPriorityEntry(device: builtIn),
        ]
        let resolved = SettingsStore.resolveMicrophone(
            priorityList: list,
            connectedDevices: [razer, builtIn]
        )
        XCTAssertEqual(resolved, .systemDefault)
        XCTAssertNil(resolved.targetDeviceUID)
    }

    func testEmptyOrAllOfflineListFallsBackToSystemDefault() {
        XCTAssertEqual(
            SettingsStore.resolveMicrophone(priorityList: [], connectedDevices: [builtIn]),
            .systemDefault
        )
        XCTAssertEqual(
            SettingsStore.resolveMicrophone(
                priorityList: [MicPriorityEntry(device: razer), MicPriorityEntry(device: sonyBT)],
                connectedDevices: [builtIn]
            ),
            .systemDefault
        )
    }

    func testFastO1ResolverStopsAtSystemDefaultAndSkipsOfflineDevices() {
        settings.setMicPriorityList([
            MicPriorityEntry(device: razer),
            MicPriorityEntry(device: sonyBT),
            .systemDefault,
            MicPriorityEntry(device: builtIn),
        ])

        var queriedUIDs: [String] = []
        let firstResult = settings.resolveActiveMicrophoneID { uid in
            queriedUIDs.append(uid)
            return uid == self.sonyBT.uid ? self.sonyBT.id : nil
        }
        XCTAssertEqual(firstResult?.uid, sonyBT.uid)
        XCTAssertEqual(firstResult?.id, sonyBT.id)
        XCTAssertEqual(queriedUIDs, [razer.uid, sonyBT.uid])

        // When both higher-priority mics are offline, resolver stops at System default
        // and never queries Built-in below it.
        queriedUIDs.removeAll()
        let fallbackResult = settings.resolveActiveMicrophoneID { uid in
            queriedUIDs.append(uid)
            return uid == self.builtIn.uid ? self.builtIn.id : nil
        }
        XCTAssertNil(fallbackResult)
        XCTAssertEqual(queriedUIDs, [razer.uid, sonyBT.uid])
    }

    // MARK: - Migration from preferredInputDeviceUID

    func testMigrationPromotesConnectedLegacyPreferredDeviceToPositionOne() {
        UserDefaults.standard.set(razer.uid, forKey: "preferredInputDeviceUID")

        let migrated = settings.micPriorityList(connectedDevices: [builtIn, razer, virtualMic])

        XCTAssertEqual(migrated.map(\.uid), [
            razer.uid,
            MicPriorityEntry.systemDefaultUID,
            builtIn.uid,
            virtualMic.uid,
        ])
        XCTAssertEqual(migrated[0].name, razer.name)
        XCTAssertEqual(migrated[0].transportLabel, razer.transportLabel)
        XCTAssertTrue(migrated[1].isSystemDefault)

        // Subsequent reads use the persisted list rather than re-migrating.
        UserDefaults.standard.set(builtIn.uid, forKey: "preferredInputDeviceUID")
        let secondRead = settings.micPriorityList(connectedDevices: [builtIn])
        XCTAssertEqual(secondRead.first?.uid, razer.uid)
    }

    func testMigrationPreservesOfflineLegacyPreferredDeviceAtPositionOne() {
        UserDefaults.standard.set("offline-usb-mic", forKey: "preferredInputDeviceUID")

        let migrated = settings.micPriorityList(connectedDevices: [builtIn])

        XCTAssertEqual(migrated.map(\.uid), [
            "offline-usb-mic",
            MicPriorityEntry.systemDefaultUID,
            builtIn.uid,
        ])
        // Since the legacy mic is offline, resolution falls through to System default.
        XCTAssertEqual(
            SettingsStore.resolveMicrophone(priorityList: migrated, connectedDevices: [builtIn]),
            .systemDefault
        )
    }

    func testMigrationWithNoLegacyPreferenceStartsWithSystemDefault() {
        let migrated = settings.micPriorityList(connectedDevices: [builtIn, virtualMic])

        XCTAssertEqual(migrated.map(\.uid), [
            MicPriorityEntry.systemDefaultUID,
            builtIn.uid,
            virtualMic.uid,
        ])
    }

    // MARK: - Merge, promotion & normalization invariants

    func testMergeAppendsNewDevicesWithoutLosingRememberedOrder() {
        settings.setMicPriorityList([
            MicPriorityEntry(device: razer),
            .systemDefault,
            MicPriorityEntry(uid: sonyBT.uid, name: "Old Sony Name", transportLabel: nil),
        ])

        let updatedSony = AudioInputDevices.Device(
            id: sonyBT.id,
            name: "WH-1000XM3",
            uid: sonyBT.uid,
            transportLabel: "Bluetooth"
        )
        let merged = settings.mergeConnectedDevices([updatedSony, builtIn, virtualMic], persist: true)

        XCTAssertEqual(merged.map(\.uid), [
            razer.uid,
            MicPriorityEntry.systemDefaultUID,
            sonyBT.uid,
            builtIn.uid,
            virtualMic.uid,
        ])
        XCTAssertEqual(merged[2].name, "WH-1000XM3")
        XCTAssertEqual(merged[2].transportLabel, "Bluetooth")
    }

    func testSystemDefaultCannotBeRemovedAndDuplicatesAreStripped() {
        settings.setMicPriorityList([
            MicPriorityEntry(device: razer),
            MicPriorityEntry(device: razer),
            MicPriorityEntry(device: builtIn),
        ])
        let stored = settings.micPriorityList(connectedDevices: [razer, builtIn])
        XCTAssertEqual(stored.map(\.uid), [
            razer.uid,
            builtIn.uid,
            MicPriorityEntry.systemDefaultUID,
        ])
    }

    func testPromoteMicrophoneToTopMovesDeviceOrSystemDefaultToIndexZero() {
        settings.setMicPriorityList([
            MicPriorityEntry(device: razer),
            .systemDefault,
            MicPriorityEntry(device: builtIn),
        ])

        let promotedBuiltIn = settings.promoteMicrophoneToTop(uid: builtIn.uid, connectedDevices: [razer, builtIn])
        XCTAssertEqual(promotedBuiltIn.map(\.uid), [
            builtIn.uid,
            razer.uid,
            MicPriorityEntry.systemDefaultUID,
        ])

        let promotedSystem = settings.promoteMicrophoneToTop(uid: nil, connectedDevices: [razer, builtIn])
        XCTAssertEqual(promotedSystem.map(\.uid), [
            MicPriorityEntry.systemDefaultUID,
            builtIn.uid,
            razer.uid,
        ])
    }

    // MARK: - Transport labels & display formatting

    func testTransportLabelsAndUSBIdentifierExtraction() {
        XCTAssertEqual(AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeBuiltIn), "Built-in")
        XCTAssertEqual(AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeBluetooth), "Bluetooth")
        XCTAssertEqual(AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeBluetoothLE), "Bluetooth")
        XCTAssertEqual(AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeVirtual), "Virtual")
        XCTAssertEqual(AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeAggregate), "Aggregate")
        XCTAssertEqual(
            AudioInputDevices.transportLabel(
                for: kAudioDeviceTransportTypeUSB,
                uid: "AppleUSBAudioEngine:Razer:Razer Seiren Mini:1532:0531:1",
                modelUID: nil
            ),
            "1532:0531"
        )
        XCTAssertEqual(
            AudioInputDevices.transportLabel(
                for: kAudioDeviceTransportTypeUSB,
                uid: "some-usb-uid",
                modelUID: "USB_32E6_9228"
            ),
            "32e6:9228"
        )
        XCTAssertEqual(
            AudioInputDevices.transportLabel(for: kAudioDeviceTransportTypeUSB, uid: "generic-usb", modelUID: nil),
            "USB"
        )
        XCTAssertNil(AudioInputDevices.transportLabel(for: nil))

        XCTAssertEqual(razer.displayName, "Razer Seiren Mini (1532:0531)")
        XCTAssertEqual(MicPriorityEntry.systemDefault.displayTitle, "System default")
        XCTAssertEqual(MicPriorityEntry(uid: "x", name: "Plain Mic", transportLabel: nil).displayTitle, "Plain Mic")
    }
}
