//
//  ClickyAudioHardware.swift
//  leanring-buddy
//
//  Two questions about the Mac's audio setup that AVFoundation doesn't answer:
//  is the sound going to headphones, and is Buddy using a microphone right now?
//

import CoreAudio
import Foundation

nonisolated enum ClickyAudioHardware {

    /// With headphones the microphone can't hear Buddy, so its voice doesn't have
    /// to be taken out of the sound.
    static var isSoundGoingToHeadphones: Bool {
        guard let outputDevice: AudioObjectID = value(of: kAudioHardwarePropertyDefaultOutputDevice, on: AudioObjectID(kAudioObjectSystemObject), startingWith: 0),
              outputDevice != 0 else { return false }
        let transportType: UInt32 = value(of: kAudioDevicePropertyTransportType, on: outputDevice, startingWith: 0) ?? 0
        if transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE { return true }
        // The headphone jack is a source of the built-in output on some Macs.
        let dataSource: UInt32 = value(of: kAudioDevicePropertyDataSource, on: outputDevice, scope: kAudioObjectPropertyScopeOutput, startingWith: 0) ?? 0
        return dataSource == 0x6864_706E // 'hdpn'
    }

    /// Whether macOS counts this app as using a microphone (the orange dot).
    static var isThisAppUsingMicrophone: Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var processID = getpid()
        var processObject = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &processID, &size, &processObject
        ) == noErr, processObject != 0 else { return false }
        let isRunningInput: UInt32 = value(of: kAudioProcessPropertyIsRunningInput, on: processObject, startingWith: 0) ?? 0
        return isRunningInput != 0
    }

    private static func value<Value>(
        of selector: AudioObjectPropertySelector, on object: AudioObjectID,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, startingWith initialValue: Value
    ) -> Value? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initialValue
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }
}
