import AudioToolbox
import CoreAudio

/// The Mac's output volume (whatever device is playing: speakers, headphones, AirPods…).
/// Works for every music source, including a browser tab. Needs no permissions.
enum SystemVolume {
    private static func outputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return err == noErr && id != 0 ? id : nil
    }

    private static var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    private static var muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    /// 0…1, or nil if the current device has no adjustable volume (e.g. some HDMI outputs).
    /// A muted device reads as 0.
    static func get() -> Float? {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &volumeAddress) else { return nil }
        var muted = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(dev, &muteAddress),
           AudioObjectGetPropertyData(dev, &muteAddress, 0, nil, &size, &muted) == noErr, muted != 0 {
            return 0
        }
        var v = Float32(0)
        size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(dev, &volumeAddress, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func set(_ value: Float) {
        guard let dev = outputDevice(), AudioObjectHasProperty(dev, &volumeAddress) else { return }
        var v = Float32(min(1, max(0, value)))
        _ = AudioObjectSetPropertyData(dev, &volumeAddress, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        // Turning it up from silence should unmute; all the way down mutes.
        var settable = DarwinBoolean(false)
        if AudioObjectHasProperty(dev, &muteAddress),
           AudioObjectIsPropertySettable(dev, &muteAddress, &settable) == noErr, settable.boolValue {
            var m = UInt32(v <= 0.001 ? 1 : 0)
            _ = AudioObjectSetPropertyData(dev, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
        }
    }
}
