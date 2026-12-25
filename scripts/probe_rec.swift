import CoreAudio
import Foundation
// probe_rec set NAME | probe_rec rec NAME OUT : raw = per buffer [UInt64 ns][UInt32 frames][Float32 mono ...]
func devices() -> [(AudioDeviceID, String)] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var size: UInt32 = 0; AudioObjectGetPropertyDataSize(1, &a, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / 4); AudioObjectGetPropertyData(1, &a, 0, nil, &size, &ids)
    return ids.map { id in
        var n = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var name: Unmanaged<CFString>?; var s = UInt32(MemoryLayout<CFString?>.size); AudioObjectGetPropertyData(id, &n, 0, nil, &s, &name)
        return (id, (name?.takeRetainedValue() as String?) ?? "?")
    }
}
let args = CommandLine.arguments
print("devices:", devices().map(\.1))
guard let dev = devices().first(where: { $0.1.contains(args[2]) })?.0 else { print("no device"); exit(1) }
if args[1] == "set" {
    for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0); var d = dev
        print("set", AudioObjectSetPropertyData(1, &a, 0, nil, 4, &d))
    }
    exit(0)
}
FileManager.default.createFile(atPath: args[3], contents: nil)
let out = FileHandle(forWritingAtPath: args[3])!
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
let q = DispatchQueue(label: "w")
var proc: AudioDeviceIOProcID?
print("proc", AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil) { _, input, time, _, _ in
    let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))[0]
    let ch = Int(b.mNumberChannels), n = Int(b.mDataByteSize) / 4 / max(1, ch)
    guard let d = b.mData?.assumingMemoryBound(to: Float32.self) else { return }
    var data = Data(); var t = time.pointee.mHostTime * UInt64(tb.numer) / UInt64(tb.denom), c = UInt32(n)
    withUnsafeBytes(of: &t) { data.append(contentsOf: $0) }; withUnsafeBytes(of: &c) { data.append(contentsOf: $0) }
    for i in 0..<n { var f = d[i * ch]; withUnsafeBytes(of: &f) { data.append(contentsOf: $0) } }
    q.async { out.write(data) }
})
print("start", AudioDeviceStart(dev, proc)); setvbuf(stdout, nil, _IONBF, 0)
signal(SIGTERM) { _ in exit(0) }
RunLoop.main.run()
