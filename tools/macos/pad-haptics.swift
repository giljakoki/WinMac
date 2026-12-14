// The title's vibration on PlayStation 5 pads (DualSense, DualSense Edge), for WINMAC_PAD_HAPTICS (docs/macos.md):
//   pad-haptics <port> <pid>   takes the title's motor levels on 127.0.0.1:<port> until process <pid> ends
//   pad-haptics check          checks the reports it builds; opens no pad and no socket
//
// The title sets four motors on its pad: low and high frequency, and one in each trigger. XInput, which the title's
// rumble goes through otherwise (WINMAC_PAD_RUMBLE), has the first two only, and SDL's driver for these pads has no
// trigger rumble (SDL 2.32.10, SDL_hidapi_ps5.c, HIDAPI_DriverPS5_RumbleJoystickTriggers). So winmac.exe sends all
// four levels here (crates/winmac-hle/src/modules/gameinput_mac.rs, WINMAC_PAD_HAPTICS_PORT) and this process writes
// the pad's own output report: the two motors as SDL's driver writes them, and each trigger motor as the pad's
// "vibration" trigger effect, since the pad has no motor there but the adaptive trigger's own drive.
//
// A process of its own, so that a write that blocks (IOHIDDeviceSetReport has no timeout) holds up neither the
// title nor the pad's input in Wine. Wine's SDL has the pad open too: IOKit opens are shared, and a report changes
// only what its enable bits name, so the lights SDL set stay as they are.
//
// When <pid> ends, or on SIGTERM, SIGINT or SIGHUP, every pad it wrote to is put at rest (motors stopped, trigger
// effects off) and it ends. Nothing is written to a pad before the title's first level.
import Darwin
import Foundation
import IOKit.hid

func say(_ text: String) {
    FileHandle.standardError.write(Data("pad-haptics: \(text)\n".utf8))
}

/// What winmac.exe sends in one datagram: "WMH1" and the title's four motor levels, 0 to 255 each.
struct Levels: Equatable {
    var low: UInt8 = 0
    var high: UInt8 = 0
    var left: UInt8 = 0
    var right: UInt8 = 0

    init() {}
    init(low: UInt8, high: UInt8, left: UInt8, right: UInt8) {
        (self.low, self.high, self.left, self.right) = (low, high, left, right)
    }
    init?(datagram: [UInt8]) {
        guard datagram.count == 8, Array(datagram[0..<4]) == Array("WMH1".utf8) else { return nil }
        (low, high, left, right) = (datagram[4], datagram[5], datagram[6], datagram[7])
    }
}

enum Link: String {
    case usb = "USB"
    case bluetooth = "Bluetooth"
}

/// CRC-32 as zlib's (SDL_crc32 from 0).
func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = crc & 1 != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
        }
    }
    return ~crc
}

/// A trigger motor's level as the pad's trigger effect (11 bytes): off (0x05) at 0, else its vibration mode (0x26)
/// over the whole pull, so that it is felt with the trigger up as a motor in the trigger is. The pad has eight
/// amplitudes, three bits for each of the pull's ten zones; the frequency (Hz) rises with them, 30 to 65, as a
/// motor's does with its speed. The effect is a function of the amplitude alone: a level that moves within one
/// amplitude builds the same bytes, and the pad is not told again.
func triggerEffect(_ level: UInt8) -> [UInt8] {
    var effect = [UInt8](repeating: 0, count: 11)
    guard level > 0 else {
        effect[0] = 0x05
        return effect
    }
    let step = UInt32(level) * 8 / 256
    var amplitudes: UInt32 = 0
    for zone in 0..<10 {
        amplitudes |= step << UInt32(3 * zone)
    }
    effect[0] = 0x26
    (effect[1], effect[2]) = (0xFF, 0x03)
    for byte in 0..<4 {
        effect[3 + byte] = UInt8(amplitudes >> UInt32(8 * byte) & 0xFF)
    }
    effect[9] = UInt8(30 + 5 * step)
    return effect
}

/// The pad's output report for `levels`, as SDL's driver lays it out (DS5EffectsState_t, 47 bytes after the header).
/// The motors: with a level on either, rumble emulation is on in the report (the improved one where the firmware
/// has it, 2.24 and newer; the old one at half the level, as SDL does to match other pads) and audio haptics off; a
/// report with neither bit stops them. `right` and `left`: whether it sets that trigger's effect, so that an effect
/// that stays is not started again by each change of the motors. Over Bluetooth the report is number 0x31 with a
/// CRC-32 at its end that takes in the 0xA2 the radio puts in front.
func report(_ levels: Levels, link: Link, improvedRumble: Bool, right: Bool, left: Bool) -> [UInt8] {
    var effects = [UInt8](repeating: 0, count: 47)
    if levels.low != 0 || levels.high != 0 {
        if improvedRumble {
            effects[38] |= 0x04
            (effects[2], effects[3]) = (levels.high, levels.low)
        } else {
            effects[0] |= 0x01
            (effects[2], effects[3]) = (levels.high >> 1, levels.low >> 1)
        }
        effects[0] |= 0x02
    }
    if right {
        effects[0] |= 0x04
        effects.replaceSubrange(10..<21, with: triggerEffect(levels.right))
    }
    if left {
        effects[0] |= 0x08
        effects.replaceSubrange(21..<32, with: triggerEffect(levels.left))
    }
    switch link {
    case .usb:
        return [0x02] + effects
    case .bluetooth:
        var report: [UInt8] = [0x31, 0x02] + effects + [UInt8](repeating: 0, count: 25)
        let crc = crc32([0xA2] + report)
        for byte in 0..<4 {
            report.append(UInt8(crc >> UInt32(8 * byte) & 0xFF))
        }
        return report
    }
}

/// What a pad was last told, and the report that takes it to `levels`: nil when nothing changes.
struct Told: Equatable {
    var motors: [UInt8]
    var right: [UInt8]
    var left: [UInt8]

    init(_ levels: Levels) {
        motors = [levels.low, levels.high]
        right = triggerEffect(levels.right)
        left = triggerEffect(levels.left)
    }
}

func nextReport(from told: Told?, to levels: Levels, link: Link, improvedRumble: Bool) -> [UInt8]? {
    let next = Told(levels)
    guard next != told else { return nil }
    return report(levels, link: link, improvedRumble: improvedRumble,
                  right: next.right != told?.right, left: next.left != told?.left)
}

final class Pad {
    let device: IOHIDDevice
    let link: Link
    let improvedRumble: Bool
    var told: Told?
    var failures = 0

    init(_ device: IOHIDDevice) {
        self.device = device
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
        link = transport.localizedCaseInsensitiveContains("bluetooth") ? .bluetooth : .usb
        // As SDL's driver reads it: feature report 0x20, the version in bytes 44 and 45.
        var info = [UInt8](repeating: 0, count: 64)
        info[0] = 0x20
        var length = info.count
        let read = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x20, &info, &length)
        let firmware = read == kIOReturnSuccess && length >= 46 ? UInt16(info[44]) | UInt16(info[45]) << 8 : nil
        // A pad whose firmware is not known gets the old emulation, which every firmware has.
        improvedRumble = (firmware ?? 0) >= 0x0224
        let version = firmware.map { String(format: "firmware %x.%02x", $0 >> 8, $0 & 0xFF) } ?? "firmware not read"
        say("a pad on \(link.rawValue) (\(version)) takes the title's vibration")
    }

    func show(_ levels: Levels) {
        guard let report = nextReport(from: told, to: levels, link: link, improvedRumble: improvedRumble) else { return }
        told = Told(levels)
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(report[0]), report, report.count)
        reports += 1
        if result != kIOReturnSuccess {
            failures += 1
            if failures == 1 {
                say(String(format: "a report to the pad on \(link.rawValue) failed (0x%08x); further failures are counted", result))
            }
        }
    }
}

var pads: [Pad] = []
var levels = Levels()
var datagrams = 0
var reports = 0
var driven = Set<String>()

func set(_ next: Levels) {
    for (name, level) in [("low", next.low), ("high", next.high), ("left trigger", next.left), ("right trigger", next.right)]
    where level != 0 && driven.insert(name).inserted {
        say(String(format: "the title drives the \(name) motor (first level %.2f)", Double(level) / 255))
    }
    levels = next
    for pad in pads {
        pad.show(next)
    }
}

func finish() -> Never {
    for pad in pads where pad.told != nil {
        // Both trigger effects are named, whatever the pad was told last.
        pad.told = nil
        pad.show(Levels())
    }
    let failures = pads.reduce(0) { $0 + $1.failures }
    say("ending: \(datagrams) datagrams from the title, \(reports) reports to pads, \(failures) failed")
    exit(0)
}

func check() -> Never {
    var checks = 0
    func expect(_ ok: Bool, _ what: String) {
        guard ok else {
            say("check failed: \(what)")
            exit(1)
        }
        checks += 1
    }
    expect(crc32(Array("123456789".utf8)) == 0xCBF4_3926, "CRC-32 of the standard check string")
    expect(Levels(datagram: Array("WMH1".utf8) + [1, 2, 3, 4]) == Levels(low: 1, high: 2, left: 3, right: 4), "a datagram's levels")
    expect(Levels(datagram: Array("WMH2".utf8) + [1, 2, 3, 4]) == nil, "another magic is refused")
    expect(Levels(datagram: Array("WMH1".utf8) + [1, 2, 3]) == nil, "a short datagram is refused")
    expect(Levels(datagram: Array("WMH1".utf8) + [1, 2, 3, 4, 5]) == nil, "a long datagram is refused")
    expect(triggerEffect(0) == [0x05, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "a trigger at 0 is the effect off")
    expect(triggerEffect(1) == [0x26, 0xFF, 0x03, 0, 0, 0, 0, 0, 0, 30, 0], "the lowest trigger level")
    expect(triggerEffect(255) == [0x26, 0xFF, 0x03, 0xFF, 0xFF, 0xFF, 0x3F, 0, 0, 65, 0], "the highest trigger level")
    expect(triggerEffect(100) == triggerEffect(120) && triggerEffect(100) != triggerEffect(140), "levels of one amplitude build one effect")

    let all = Levels(low: 200, high: 100, left: 255, right: 1)
    let usb = report(all, link: .usb, improvedRumble: true, right: true, left: true)
    expect(usb.count == 48 && usb[0] == 0x02, "the USB report's size and number")
    expect(usb[1] == 0x0E && usb[39] == 0x04, "improved rumble: audio haptics off, both triggers, bit 0x04 of the third enable byte")
    expect(usb[3] == 100 && usb[4] == 200, "improved rumble: high on the right motor, low on the left")
    expect(Array(usb[11..<22]) == triggerEffect(1) && Array(usb[22..<33]) == triggerEffect(255), "the trigger effects' places")
    let old = report(all, link: .usb, improvedRumble: false, right: false, left: false)
    expect(old[1] == 0x03 && old[39] == 0 && old[3] == 50 && old[4] == 100, "old rumble: its bit, and half the level")
    expect(old[11] == 0 && old[22] == 0, "a trigger that is not set is left out")
    let still = report(Levels(), link: .usb, improvedRumble: true, right: false, left: false)
    expect(still == [0x02] + [UInt8](repeating: 0, count: 47), "motors at 0: no enable bit")

    let radio = report(all, link: .bluetooth, improvedRumble: true, right: true, left: true)
    expect(radio.count == 78 && radio[0] == 0x31 && radio[1] == 0x02, "the Bluetooth report's size, number and tag")
    expect(Array(radio[2..<49]) == Array(usb[1...]), "the Bluetooth report carries the same effects")
    let crc = crc32([0xA2] + Array(radio[0..<74]))
    expect((0..<4).allSatisfy { radio[74 + $0] == UInt8(crc >> UInt32(8 * $0) & 0xFF) }, "the Bluetooth report's CRC")

    let link = Link.usb
    expect(nextReport(from: nil, to: Levels(), link: link, improvedRumble: true)?[1] == 0x0C, "a pad's first report names both triggers")
    let told = Told(all)
    expect(nextReport(from: told, to: all, link: link, improvedRumble: true) == nil, "the same levels again: no report")
    var moved = all
    moved.low = 10
    expect(nextReport(from: told, to: moved, link: link, improvedRumble: true)?[1] == 0x02, "motors alone: no trigger is set again")
    moved.right = 0
    expect(nextReport(from: told, to: moved, link: link, improvedRumble: true)?[1] == 0x06, "a trigger that changed is set, the other is not")
    moved = all
    moved.left = 250
    expect(nextReport(from: told, to: moved, link: link, improvedRumble: true) == nil, "a level within the same amplitude: no report")
    say("\(checks) checks passed")
    exit(0)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["check"] {
    check()
}
guard arguments.count == 2, let port = UInt16(arguments[0]), port != 0, let parent = pid_t(arguments[1]), parent > 1 else {
    say("usage: pad-haptics <port> <pid> | pad-haptics check")
    exit(2)
}

// The title's levels: datagrams on the loopback address only.
let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
var address = sockaddr_in()
address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
address.sin_family = sa_family_t(AF_INET)
address.sin_port = port.bigEndian
address.sin_addr.s_addr = inet_addr("127.0.0.1")
let bound = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
}
guard socket >= 0, bound == 0 else {
    say("cannot listen on 127.0.0.1:\(port) (\(String(cString: strerror(errno)))); the pads get no vibration from here")
    exit(1)
}
_ = fcntl(socket, F_SETFL, O_NONBLOCK)
let incoming = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
incoming.setEventHandler {
    // Of the datagrams waiting, the last one counts: after a write that took long the pad is told where the
    // title is now, not each step on the way.
    var buffer = [UInt8](repeating: 0, count: 64)
    var last: Levels?
    while true {
        let size = recv(socket, &buffer, buffer.count, 0)
        guard size >= 0 else { break }
        datagrams += 1
        last = Levels(datagram: Array(buffer[0..<size])) ?? last
    }
    if let last {
        set(last)
    }
}
incoming.resume()

// The pads: both models, as they come and go.
let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let models = [0x0CE6, 0x0DF2].map { [kIOHIDVendorIDKey: 0x054C, kIOHIDProductIDKey: $0] }
IOHIDManagerSetDeviceMatchingMultiple(manager, models as CFArray)
IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, device in
    guard !pads.contains(where: { CFEqual($0.device, device) }) else { return }
    let pad = Pad(device)
    pads.append(pad)
    if levels != Levels() {
        pad.show(levels)
    }
}, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, device in
    pads.removeAll { CFEqual($0.device, device) }
}, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
guard opened == kIOReturnSuccess else {
    say(String(format: "cannot open the pads (0x%08x); they get no vibration from here", opened))
    exit(1)
}

// The end: with the process that started the title, or when told to.
signal(SIGPIPE, SIG_IGN)
var endings: [DispatchSourceProtocol] = []
for number in [SIGTERM, SIGINT, SIGHUP] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { finish() }
    source.resume()
    endings.append(source)
}
let gone = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
gone.setEventHandler { finish() }
gone.resume()
if kill(parent, 0) != 0 && errno == ESRCH {
    finish()
}
say("the title's motor levels are taken on 127.0.0.1:\(port)")
CFRunLoopRun()
