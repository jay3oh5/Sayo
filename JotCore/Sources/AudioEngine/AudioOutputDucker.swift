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

import AudioToolbox
import CoreAudio
import Foundation

/// Abstraction over CoreAudio default-output volume/mute controls so
/// `AudioOutputDucker` is exhaustively unit-testable across built-in speakers,
/// AirPods/Bluetooth, and fixed-level USB DACs without touching live audio hardware.
public protocol AudioOutputHardware: Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func isVirtualMainVolumeSettable(deviceID: AudioDeviceID) -> Bool
    func getVirtualMainVolume(deviceID: AudioDeviceID) -> Float?
    @discardableResult func setVirtualMainVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool
    func isMuteSettable(deviceID: AudioDeviceID) -> Bool
    func isMuted(deviceID: AudioDeviceID) -> Bool?
    @discardableResult func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool
}

/// Public CoreAudio / AudioToolbox output volume controller.
///
/// Uses `AudioHardwareService` (`kAudioHardwareServiceDeviceProperty_VirtualMainVolume`)
/// with explicit `AudioHardwareServiceIsPropertySettable` probing, falling back to
/// `kAudioDevicePropertyMute` or a safe no-op on fixed-level USB DACs / HDMI outputs.
/// Never touches input devices or `AVAudioEngine` hardware pinning.
public struct CoreAudioOutputHardware: AudioOutputHardware {
    public init() {}

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    private func virtualVolumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func muteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    public func isVirtualMainVolumeSettable(deviceID: AudioDeviceID) -> Bool {
        var address = virtualVolumeAddress()
        guard AudioHardwareServiceHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioHardwareServiceIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    public func getVirtualMainVolume(deviceID: AudioDeviceID) -> Float? {
        var address = virtualVolumeAddress()
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioHardwareServiceGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        guard status == noErr else { return nil }
        return volume
    }

    @discardableResult
    public func setVirtualMainVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
        var address = virtualVolumeAddress()
        var clamped: Float32 = min(1.0, max(0.0, volume))
        let status = AudioHardwareServiceSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &clamped
        )
        return status == noErr
    }

    public func isMuteSettable(deviceID: AudioDeviceID) -> Bool {
        var address = muteAddress()
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    public func isMuted(deviceID: AudioDeviceID) -> Bool? {
        var address = muteAddress()
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        guard status == noErr else { return nil }
        return muted != 0
    }

    @discardableResult
    public func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        var address = muteAddress()
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &value
        )
        return status == noErr
    }
}

/// Temporarily ducks (or mutes) system output audio while dictating and
/// guarantees idempotent restoration on stop, cancel, error, sleep, or quit.
public final class AudioOutputDucker: @unchecked Sendable {
    private enum SavedState {
        case volume(deviceID: AudioDeviceID, originalVolume: Float)
        case mute(deviceID: AudioDeviceID, originalMuted: Bool)
    }

    private let hardware: AudioOutputHardware
    private let lock = NSLock()
    private var savedState: SavedState?

    public var isDucked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return savedState != nil
    }

    public init(hardware: AudioOutputHardware = CoreAudioOutputHardware()) {
        self.hardware = hardware
    }

    /// Lowers the default output device to `targetLevel` (`0.0` = mute, up to `0.8`).
    /// Safe no-op if already ducked, if the device is already quieter than `targetLevel`,
    /// or if an external DAC exposes neither virtual main volume nor mute.
    public func duck(targetLevel: Float) {
        lock.lock()
        defer { lock.unlock() }
        guard savedState == nil else { return }

        guard let deviceID = hardware.defaultOutputDeviceID() else {
            Log.audio.info("AudioOutputDucker: no default output device — skipping duck")
            return
        }

        // If the output device is already muted, leave it untouched so ducking
        // and subsequent restore never disturb the user's mute state or unmute
        // certain CoreAudio devices when restoring VirtualMainVolume.
        if hardware.isMuted(deviceID: deviceID) == true {
            return
        }

        let clampedTarget = min(0.8, max(0.0, targetLevel))

        // If user chose Mute (0.0) and mute property is available, prefer mute directly.
        if clampedTarget <= 0.001, hardware.isMuteSettable(deviceID: deviceID) {
            if hardware.setMuted(true, deviceID: deviceID) {
                savedState = .mute(deviceID: deviceID, originalMuted: false)
                Log.audio.info("AudioOutputDucker: muted output device \(deviceID) during dictation")
                return
            }
        }

        // Primary path: VirtualMainVolume (Built-in speakers, AirPods, Bluetooth, most USB audio).
        if hardware.isVirtualMainVolumeSettable(deviceID: deviceID),
           let currentVolume = hardware.getVirtualMainVolume(deviceID: deviceID) {
            // Never raise the user's volume if it's already quieter than the ducking target.
            guard currentVolume > clampedTarget + 0.005 else { return }
            if hardware.setVirtualMainVolume(clampedTarget, deviceID: deviceID) {
                savedState = .volume(deviceID: deviceID, originalVolume: currentVolume)
                Log.audio.info("AudioOutputDucker: ducked output device \(deviceID) from \(currentVolume, format: .fixed(precision: 2)) to \(clampedTarget, format: .fixed(precision: 2))")
                return
            }
        }

        // Fallback path: Mute if VirtualMainVolume isn't settable (some external DACs/HDMI).
        if hardware.isMuteSettable(deviceID: deviceID) {
            let currentlyMuted = hardware.isMuted(deviceID: deviceID) ?? false
            guard !currentlyMuted else { return }
            if hardware.setMuted(true, deviceID: deviceID) {
                savedState = .mute(deviceID: deviceID, originalMuted: false)
                Log.audio.info("AudioOutputDucker: virtual volume unavailable — muted output device \(deviceID)")
                return
            }
        }

        Log.audio.info("AudioOutputDucker: output device \(deviceID) does not expose settable volume or mute — safe no-op")
    }

    /// Restores the saved output volume or mute state. Idempotent.
    public func restore() {
        lock.lock()
        let state = savedState
        savedState = nil
        lock.unlock()

        guard let state else { return }
        switch state {
        case .volume(let deviceID, let originalVolume):
            _ = hardware.setVirtualMainVolume(originalVolume, deviceID: deviceID)
            Log.audio.info("AudioOutputDucker: restored output device \(deviceID) volume to \(originalVolume, format: .fixed(precision: 2))")
        case .mute(let deviceID, let originalMuted):
            _ = hardware.setMuted(originalMuted, deviceID: deviceID)
            Log.audio.info("AudioOutputDucker: restored output device \(deviceID) mute to \(originalMuted)")
        }
    }
}
