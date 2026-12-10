import AudioToolbox
import CoreAudio
import Foundation

/// Listens to what the Mac is playing (a Core Audio process tap, macOS 14.2+) and turns it into
/// two numbers for the room: overall loudness and bass "punch", both 0…1.
/// Nothing is recorded or stored: each audio buffer is measured and dropped.
/// The first start shows macOS's "capture audio from other apps" permission prompt;
/// without permission the tap only hears silence.
final class MusicReactor: @unchecked Sendable {
    static let shared = MusicReactor()

    private let lock = NSLock()
    private var rms: Float = 0      // latest mean-square of the signal
    private var bass: Float = 0     // latest mean-square of the low-passed signal
    private var lowState: Float = 0 // low-pass filter memory (audio thread only)
    private var lowCoeff: Float = 0.0157

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "spindle.music-reactor", qos: .userInteractive)
    private(set) var isRunning = false

    /// Loudness and bass, 0…1 (a rough dB mapping; independent of the Mac's volume setting).
    /// For previews: fixed levels instead of listening.
    var previewLevels: (level: Float, bass: Float)?

    func levels() -> (level: Float, bass: Float) {
        if let p = previewLevels { return p }
        lock.lock(); let r = rms, b = bass; lock.unlock()
        func norm(_ ms: Float, floor: Float, range: Float) -> Float {
            guard ms > 1e-10 else { return 0 }
            let db = 10 * log10(ms)
            return min(1, max(0, (db - floor) / range))
        }
        return (norm(r, floor: -48, range: 42), norm(b, floor: -46, range: 40))
    }

    func start() {
        guard !isRunning else { return }
        guard #available(macOS 14.2, *) else { NSLog("Spindle: React to Music needs macOS 14.2"); return }
        do { try startTap(); isRunning = true } catch {
            NSLog("Spindle: couldn't listen to system audio: \(error)")
            stop()
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil; aggregateID = kAudioObjectUnknown; tapID = kAudioObjectUnknown
        isRunning = false
        lock.lock(); rms = 0; bass = 0; lock.unlock()
    }

    private struct Failure: Error { let step: String; let status: OSStatus }

    @available(macOS 14.2, *)
    private func startTap() throws {
        // 1. A private tap on everything the Mac plays, left audible.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        var st = AudioHardwareCreateProcessTap(desc, &tap)
        guard st == noErr else { throw Failure(step: "create tap", status: st) }
        tapID = tap

        // Sample rate, for the bass filter (~120 Hz one-pole low-pass)
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &fmt) == noErr, fmt.mSampleRate > 0 {
            lowCoeff = Float(1 - exp(-2 * Double.pi * 120 / fmt.mSampleRate))
        }

        // 2. A private aggregate device that carries the tap, clocked by the current output device.
        let outputUID = try Self.defaultOutputUID()
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Spindle Music Listener",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var aggID = AudioObjectID(kAudioObjectUnknown)
        st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID)
        guard st == noErr else { throw Failure(step: "create aggregate device", status: st) }
        aggregateID = aggID

        // 3. Measure each buffer as it arrives.
        var proc: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&proc, aggID, queue) { [weak self] _, input, _, _, _ in
            self?.measure(input)
        }
        guard st == noErr, let proc else { throw Failure(step: "create IO proc", status: st) }
        procID = proc
        st = AudioDeviceStart(aggID, proc)
        guard st == noErr else { throw Failure(step: "start", status: st) }
    }

    private func measure(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let data = first.mData else { return }
        // First channel only (interleaved or not), 32-bit float samples.
        let step = max(1, Int(first.mNumberChannels))
        let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size / step
        guard count > 0 else { return }
        let samples = data.assumingMemoryBound(to: Float.self)
        var sum: Float = 0, low: Float = 0
        var y = lowState
        let a = lowCoeff
        for i in 0..<count {
            let s = samples[i * step]
            sum += s * s
            y += a * (s - y)
            low += y * y
        }
        lowState = y
        lock.lock()
        rms = sum / Float(count)
        bass = low / Float(count)
        lock.unlock()
    }

    private static func defaultOutputUID() throws -> String {
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        guard st == noErr else { throw Failure(step: "default output", status: st) }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        st = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid)
        guard st == noErr, let uid else { throw Failure(step: "output UID", status: st) }
        return uid.takeRetainedValue() as String
    }
}
