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
import Foundation

public extension Notification.Name {
    /// The system default input device changed (AirPods connected, headset
    /// unplugged, picker used). Anything holding device-specific state — a
    /// prewarmed capture graph, a menu checkmark — must refresh.
    static let jotDefaultInputChanged = Notification.Name("com.ammaar.jot.default-input-changed")

    /// The list of connected CoreAudio devices changed (microphone plugged in
    /// or unplugged). Settings UI and priority resolvers observe this to update
    /// live connection state without polling.
    static let jotAudioDevicesChanged = Notification.Name("com.ammaar.jot.audio-devices-changed")
}

/// Enumerates input devices and gets/sets the SYSTEM default input.
///
/// Deliberately system-level: engine-level device pinning (AU property or
/// AUAudioUnit.setDeviceID) silently kills the AVAudioEngine tap on macOS 26 —
/// probed, do not reintroduce. Jot always records from the system default;
/// the menu's Microphone picker simply moves that default, exactly like
/// Control Center's input picker.
public enum AudioInputDevices {
    public struct Device: Identifiable, Equatable, Sendable {
        public let id: AudioDeviceID
        public let name: String
        public let uid: String
        public let transportLabel: String?

        public init(
            id: AudioDeviceID,
            name: String,
            uid: String,
            transportLabel: String? = nil
        ) {
            self.id = id
            self.name = name
            self.uid = uid
            self.transportLabel = transportLabel
        }

        /// Display title combining device name and transport/identifier suffix,
        /// e.g. `"Internal Microphone (Built-in)"` or `"Razer Seiren Mini (1532:0531)"`.
        public var displayName: String {
            Self.formatDisplayName(name: name, transportLabel: transportLabel)
        }

        public static func formatDisplayName(name: String, transportLabel: String?) -> String {
            guard let label = transportLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty else {
                return name
            }
            return "\(name) (\(label))"
        }
    }

    public static func list() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard hasInputStreams(id), let name = name(of: id), let uid = uid(of: id) else { return nil }
            let label = transportLabel(of: id, uid: uid)
            return Device(id: id, name: name, uid: uid, transportLabel: label)
        }
    }

    private static let monitoringLock = NSLock()
    private static var isMonitoringDefaultChanges = false

    /// Signal, never poll: CoreAudio tells us when the default input moves or
    /// when audio hardware is connected/disconnected.
    /// Idempotent — calling more than once does not register duplicate listeners.
    public static func startMonitoringDefaultChanges() {
        monitoringLock.lock()
        guard !isMonitoringDefaultChanges else {
            monitoringLock.unlock()
            return
        }
        isMonitoringDefaultChanges = true
        monitoringLock.unlock()

        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defaultAddress, DispatchQueue.main
        ) { _, _ in
            NotificationCenter.default.post(name: .jotDefaultInputChanged, object: nil)
        }

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &devicesAddress, DispatchQueue.main
        ) { _, _ in
            NotificationCenter.default.post(name: .jotAudioDevicesChanged, object: nil)
        }
    }

    public static func currentDefaultID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else {
            return nil
        }
        return deviceID
    }

    /// Name of whatever the engine will actually record from right now.
    public static func currentDefaultName() -> String? {
        currentDefaultID().flatMap(name(of:))
    }

    /// Persistent UID of whatever the engine will record from right now.
    public static func currentDefaultUID() -> String? {
        currentDefaultID().flatMap(uid(of:))
    }

    /// Looks up the transient AudioDeviceID for a persistent CoreAudio device UID
    /// in O(1) via CoreAudio UID translation instead of enumerating every device.
    public static func id(for uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown), hasInputStreams(deviceID) else {
            return nil
        }
        return deviceID
    }

    /// Looks up the device with the given persistent CoreAudio UID in O(1).
    public static func device(forUID uid: String) -> Device? {
        guard let deviceID = id(for: uid), let name = name(of: deviceID) else { return nil }
        let label = transportLabel(of: deviceID, uid: uid)
        return Device(id: deviceID, name: name, uid: uid, transportLabel: label)
    }

    @discardableResult
    public static func setDefault(id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = id
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID
        )
        if status != noErr {
            Log.audio.error("AudioInputDevices: set default failed (\(status))")
        }
        return status == noErr
    }

    @discardableResult
    public static func setDefault(uid: String) -> Bool {
        guard let id = id(for: uid) else {
            Log.audio.warning("AudioInputDevices: device with UID \(uid, privacy: .public) not found")
            return false
        }
        return setDefault(id: id)
    }

    public static func uid(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr,
              let cfUID = uid?.takeRetainedValue() else {
            return nil
        }
        return cfUID as String
    }

    /// Queries the model UID of an audio device (often contains USB VID:PID on macOS).
    public static func modelUID(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyModelUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var model: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &model) == noErr,
              let cfModel = model?.takeRetainedValue() else {
            return nil
        }
        return cfModel as String
    }

    /// Queries the transport type of an audio device (e.g. Built-in, Bluetooth, USB).
    public static func transportType(of id: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }

    /// Human-readable transport or USB VID:PID suffix for display beside a device name.
    public static func transportLabel(of id: AudioDeviceID, uid: String? = nil) -> String? {
        let transport = transportType(of: id)
        let resolvedUID = uid ?? Self.uid(of: id)
        let model = modelUID(of: id)
        return transportLabel(for: transport, uid: resolvedUID, modelUID: model)
    }

    /// Pure formatter mapping CoreAudio transport types and optional UID/modelUID
    /// strings to clean UI labels (`"Built-in"`, `"Bluetooth"`, `"Virtual"`,
    /// `"1532:0531"`, `"USB"`, etc.).
    public static func transportLabel(
        for transport: UInt32?,
        uid: String? = nil,
        modelUID: String? = nil
    ) -> String? {
        guard let transport else { return nil }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return "Built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "Bluetooth"
        case kAudioDeviceTransportTypeVirtual:
            return "Virtual"
        case kAudioDeviceTransportTypeAggregate:
            return "Aggregate"
        case kAudioDeviceTransportTypeUSB:
            if let usbID = extractUSBVendorProductID(from: modelUID) ?? extractUSBVendorProductID(from: uid) {
                return usbID
            }
            return "USB"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "Continuity"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            return "Display"
        case kAudioDeviceTransportTypeThunderbolt:
            return "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay:
            return "AirPlay"
        case kAudioDeviceTransportTypePCI:
            return "PCI"
        case kAudioDeviceTransportTypeFireWire:
            return "FireWire"
        case kAudioDeviceTransportTypeAVB:
            return "AVB"
        default:
            return nil
        }
    }

    /// Precompiled regex matching colon- or underscore-delimited 4-hex-digit USB
    /// VID:PID pairs such as `"...:1532:0531:..."` or `"USB_1532_0531"`.
    private static let usbVIDPIDRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|[:_\-\s])([0-9A-Fa-f]{4})[:_]([0-9A-Fa-f]{4})(?:$|[:_\-\s])"#
    )

    /// Extracts a lowercase `xxxx:yyyy` USB vendor/product identifier from a
    /// CoreAudio device UID or model UID when present (e.g. `"1532:0531"`).
    public static func extractUSBVendorProductID(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty, let regex = usbVIDPIDRegex else { return nil }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        guard let match = regex.firstMatch(in: raw, range: range),
              match.numberOfRanges >= 3,
              let vidRange = Range(match.range(at: 1), in: raw),
              let pidRange = Range(match.range(at: 2), in: raw) else {
            return nil
        }
        return "\(raw[vidRange].lowercased()):\(raw[pidRange].lowercased())"
    }

    /// Whether the device is attached via Bluetooth (classic or LE).
    public static func isBluetooth(id: AudioDeviceID) -> Bool {
        guard let transport = transportType(of: id) else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Whether the device with the given persistent CoreAudio UID is Bluetooth.
    public static func isBluetooth(uid: String) -> Bool {
        guard let id = id(for: uid) else { return false }
        return isBluetooth(id: id)
    }

    /// Whether the current system default input device is Bluetooth.
    public static func isCurrentDefaultBluetooth() -> Bool {
        guard let id = currentDefaultID() else { return false }
        return isBluetooth(id: id)
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    public static func name(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr,
              let cfName = name?.takeRetainedValue() else {
            return nil
        }
        return cfName as String
    }
}
