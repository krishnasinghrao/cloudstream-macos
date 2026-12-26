import CoreAudio
import Foundation

// Records what is played into a loopback device, for the player test set
// (docs/Maintenance.md, "Player test set"). GitHub's Macs only: `use` makes
// the device the Mac's sound output.
//
//   record_sound use NAME
//   record_sound record NAME FILE     until it is stopped (SIGTERM)
//
// The file is a run of blocks: the time of the first sample in ns
// (mach_absolute_time's clock), the number of samples, then the samples of
// the first channel as 32-bit floats.

let arguments = CommandLine.arguments
guard arguments.count >= 3, ["use", "record"].contains(arguments[1]), arguments[1] == "use" || arguments.count == 4 else {
    print("usage: record_sound use NAME | record_sound record NAME FILE")
    exit(64)
}

func devices() -> [(id: AudioDeviceID, name: String)] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids)
    return ids.map { id in
        var naming = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var length = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(id, &naming, 0, nil, &length, &name)
        return (id, (name?.takeRetainedValue() as String?) ?? "")
    }
}

guard let device = devices().first(where: { $0.name.contains(arguments[2]) })?.id else {
    print("no sound device named \(arguments[2])")
    exit(1)
}

if arguments[1] == "use" {
    for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var chosen = device
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                                UInt32(MemoryLayout<AudioDeviceID>.size), &chosen)
        guard status == noErr else {
            print("could not switch the sound output (\(status))")
            exit(1)
        }
    }
    exit(0)
}

FileManager.default.createFile(atPath: arguments[3], contents: nil)
guard let output = FileHandle(forWritingAtPath: arguments[3]) else {
    print("could not write \(arguments[3])")
    exit(1)
}
var clock = mach_timebase_info_data_t()
mach_timebase_info(&clock)
let (numerator, denominator) = (UInt64(clock.numer), UInt64(clock.denom))
let writing = DispatchQueue(label: "record-sound")
var process: AudioDeviceIOProcID?
let created = AudioDeviceCreateIOProcIDWithBlock(&process, device, nil) { _, input, time, _, _ in
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard let buffer = buffers.first, let samples = buffer.mData?.assumingMemoryBound(to: Float32.self) else { return }
    let channels = max(1, Int(buffer.mNumberChannels))
    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size / channels
    var block = Data(capacity: 12 + 4 * count)
    withUnsafeBytes(of: time.pointee.mHostTime * numerator / denominator) { block.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(count)) { block.append(contentsOf: $0) }
    for index in 0..<count { withUnsafeBytes(of: samples[index * channels]) { block.append(contentsOf: $0) } }
    let finished = block
    writing.async { output.write(finished) }
}
guard created == noErr, AudioDeviceStart(device, process) == noErr else {
    print("could not record from \(arguments[2])")
    exit(1)
}
signal(SIGTERM) { _ in exit(0) }
RunLoop.main.run()
