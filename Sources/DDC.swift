import Foundation
import IOKit
import Darwin

struct BrightnessReading {
    var current: Int
    var max: Int
    var name: String

    var percent: Int {
        guard max > 0 else { return 0 }
        return Int((Double(current) * 100.0 / Double(max)).rounded())
    }
}

/// Talks to the external monitor over DDC/CI, the same channel the monitor's
/// own buttons use. On Apple Silicon that channel is the private IOAVService
/// I2C path. Brightness is VCP code 0x10.
final class DDCDisplay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.divyjain.benq-brightness.ddc")
    private var av: CFTypeRef?
    private var service: io_service_t = 0
    private var cachedMax = 100
    private var productName = "BenQ GW2786TC"
    private var pendingPercent: Int?
    private var writing = false

    func read(_ done: @escaping (BrightnessReading?) -> Void) {
        queue.async {
            let reading = self.readNow()
            DispatchQueue.main.async { done(reading) }
        }
    }

    func write(percent: Int) {
        let clamped = min(100, max(0, percent))
        queue.async {
            self.pendingPercent = clamped
            self.drain()
        }
    }

    func readSync() -> BrightnessReading? {
        queue.sync { readNow() }
    }

    func writeSync(percent: Int) -> Bool {
        queue.sync { writeNow(percent: min(100, max(0, percent))) }
    }

    func invalidate() {
        queue.async { self.invalidateLocked() }
    }

    private func readNow() -> BrightnessReading? {
        for _ in 0..<2 {
            guard connect() else { return nil }
            if let value = readVCP(0x10) {
                cachedMax = value.max
                return BrightnessReading(current: value.current, max: value.max, name: productName)
            }
            invalidateLocked()
        }
        return nil
    }

    private func drain() {
        guard !writing, let next = pendingPercent else { return }
        pendingPercent = nil
        writing = true
        _ = writeNow(percent: next)
        writing = false
        if pendingPercent != nil { drain() }
    }

    private func writeNow(percent: Int) -> Bool {
        guard connect() else { return false }
        if cachedMax <= 0 { cachedMax = 100 }
        let value = Int((Double(percent) * Double(cachedMax) / 100.0).rounded())
        if writeVCP(0x10, value: value) { return true }
        invalidateLocked()
        guard connect() else { return false }
        return writeVCP(0x10, value: value)
    }

    private func connect() -> Bool {
        if av != nil { return true }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("DCPAVServiceProxy"),
            &iterator
        ) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }

        while case let svc = IOIteratorNext(iterator), svc != 0 {
            let loc = registryString("Location", svc)
            guard loc == "External" else {
                IOObjectRelease(svc)
                continue
            }
            guard let created = AV.create(kCFAllocatorDefault, svc)?.takeRetainedValue() else {
                IOObjectRelease(svc)
                continue
            }
            service = svc
            av = created
            if let name = readProductName(created) {
                productName = name
            }
            return true
        }
        return false
    }

    private func invalidateLocked() {
        av = nil
        if service != 0 {
            IOObjectRelease(service)
            service = 0
        }
    }

    private func readVCP(_ code: UInt8) -> (current: Int, max: Int)? {
        guard let av else { return nil }
        for _ in 0..<3 {
            var request: [UInt8] = [0x82, 0x01, code]
            request.append(commandChecksum(request))
            let requestCount = UInt32(request.count)
            usleep(30_000)
            let wrote = request.withUnsafeMutableBytes { buf in
                AV.write(av, 0x37, 0x51, buf.baseAddress!, requestCount)
            }
            guard wrote == kIOReturnSuccess else { continue }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 16)
            let replyCount = UInt32(reply.count)
            let read = reply.withUnsafeMutableBytes { buf in
                AV.read(av, 0x37, 0x51, buf.baseAddress!, replyCount)
            }
            guard read == kIOReturnSuccess else { continue }
            guard reply[0] == 0x6E, reply[2] == 0x02, reply[3] == 0x00, reply[4] == code else { continue }
            var check: UInt8 = 0x50
            for byte in reply.prefix(10) { check ^= byte }
            guard check == reply[10] else { continue }
            let max = (Int(reply[6]) << 8) | Int(reply[7])
            let current = (Int(reply[8]) << 8) | Int(reply[9])
            guard max > 0, current >= 0, current <= max else { continue }
            return (current, max)
        }
        return nil
    }

    private func writeVCP(_ code: UInt8, value: Int) -> Bool {
        guard let av else { return false }
        let bounded = max(0, min(0xFFFF, value))
        var packet: [UInt8] = [
            0x84, 0x03, code,
            UInt8((bounded >> 8) & 0xFF),
            UInt8(bounded & 0xFF)
        ]
        packet.append(commandChecksum(packet))
        let count = UInt32(packet.count)
        var succeeded = false
        // A single Set VCP is occasionally dropped with no error, so send it twice.
        for _ in 0..<2 {
            usleep(30_000)
            let result = packet.withUnsafeMutableBytes { buf in
                AV.write(av, 0x37, 0x51, buf.baseAddress!, count)
            }
            if result == kIOReturnSuccess { succeeded = true }
        }
        return succeeded
    }

    /// XOR of the virtual host address, the source address, and the payload.
    private func commandChecksum(_ payload: [UInt8]) -> UInt8 {
        var sum: UInt8 = 0x6E ^ 0x51
        for byte in payload { sum ^= byte }
        return sum
    }

    private func readProductName(_ av: CFTypeRef) -> String? {
        var edid = [UInt8](repeating: 0, count: 128)
        let count = UInt32(edid.count)
        let result = edid.withUnsafeMutableBytes { buf in
            AV.read(av, 0x50, 0x00, buf.baseAddress!, count)
        }
        guard result == kIOReturnSuccess, edid[0] == 0x00, edid[1] == 0xFF else { return nil }
        for start in stride(from: 54, through: 108, by: 18) {
            guard edid[start] == 0, edid[start + 1] == 0, edid[start + 3] == 0xFC else { continue }
            let text = edid[(start + 5)..<(start + 18)]
            let trimmed = text.prefix { $0 != 0x0A && $0 != 0x00 }
            if let name = String(bytes: trimmed, encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces), !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private func registryString(_ key: String, _ service: io_service_t) -> String {
        guard let raw = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return ""
        }
        return (raw.takeRetainedValue() as? String) ?? ""
    }
}

private enum AV {
    typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    static let create: Create = load("IOAVServiceCreateWithService")
    static let read: Transfer = load("IOAVServiceReadI2C")
    static let write: Transfer = load("IOAVServiceWriteI2C")

    private static func load<T>(_ name: String) -> T {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else {
            let reason = dlerror().map { String(cString: $0) } ?? name
            fatalError("Missing \(name) (\(reason))")
        }
        return unsafeBitCast(symbol, to: T.self)
    }
}
