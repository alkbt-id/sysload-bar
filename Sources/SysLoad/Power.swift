import Foundation
import IOKit
import IOKit.ps

/// Power drawn by the whole Mac, from the SMC key PSTR ("system total"), and power coming in from the adapter, from
/// PDTR ("DC in"); the two differ by what the battery takes or gives. Needs no root, unlike `powermetrics`.
/// Battery telemetry in the IORegistry has about the same numbers, but they stay unchanged for tens of seconds.
/// The interface is private: on a Mac without a key its power just becomes nil.
final class PowerMeter {
    /// The driver's SMCParamStruct, 80 bytes. KeyInfo is flattened into it: as a nested struct Swift would place
    /// `result` in that struct's tail padding, where the driver doesn't expect it.
    private struct Message {
        var key: UInt32 = 0
        var version: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var limits: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var size: UInt32 = 0
        var type: UInt32 = 0
        var attributes: UInt32 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var data: UInt32 = 0
        var bytes: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0, 0, 0, 0)
    }

    private static let handleEvent: UInt32 = 2      // kSMCHandleYPCEvent
    private static let readKey: UInt8 = 5           // kSMCReadKey
    private static let getKeyInfo: UInt8 = 9        // kSMCGetKeyInfo
    private static let float = fourCC("flt ")

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private var connection: io_connect_t = 0
    private var system: Message?                    // nil: no such key on this Mac
    private var adapter: Message?

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        defer { IOObjectRelease(service) }
        guard service != 0, IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return }
        system = request("PSTR")
        adapter = request("PDTR")
    }

    deinit { IOServiceClose(connection) }

    /// The whole Mac.
    func watts() -> Double? { read(system) }

    /// Coming in from the power adapter; nil on battery, where the sensor reads 0.
    func adapterWatts() -> Double? { read(adapter).flatMap { $0 >= 0.5 ? $0 : nil } }

    /// Key info doesn't change, so it's asked once and each read is one call instead of two.
    private func request(_ key: String) -> Message? {
        let key = Self.fourCC(key)
        guard let info = call(Message(key: key, command: Self.getKeyInfo)),
              info.size == 4, info.type == Self.float else { return nil }
        return Message(key: key, size: info.size, type: info.type, command: Self.readKey)
    }

    private func read(_ request: Message?) -> Double? {
        guard let request, let reply = call(request) else { return nil }
        let w = Double(Float(bitPattern: reply.bytes.0))
        return (0..<1000).contains(w) ? w : nil     // also rules out NaN
    }

    private func call(_ message: Message) -> Message? {
        var input = message, output = Message()
        var size = MemoryLayout<Message>.stride
        let kr = IOConnectCallStructMethod(connection, Self.handleEvent, &input, size, &output, &size)
        return kr == KERN_SUCCESS && output.result == 0 ? output : nil
    }
}

/// The power the Mac and its adapter agreed on (over USB-C PD it picks one of the voltages the adapter offers).
/// A public API, about 0.15 ms per read.
struct PowerAdapter {
    var watts: Int
    var volts: Double?
    var amps: Double?

    enum Supply {
        case adapter(PowerAdapter)
        case battery
        case unknown        // e.g. a desktop Mac, which doesn't describe its power supply
    }

    static func supply() -> Supply {
        if let d = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any],
           let watts = (d[kIOPSPowerAdapterWattsKey] as? NSNumber)?.intValue, watts > 0 {
            // Millivolts and milliamps. The voltage key has no public constant.
            let mV = (d["AdapterVoltage"] as? NSNumber)?.doubleValue
            let mA = (d[kIOPSPowerAdapterCurrentKey] as? NSNumber)?.doubleValue
            return .adapter(PowerAdapter(watts: watts, volts: mV.map { $0 / 1000 }, amps: mA.map { $0 / 1000 }))
        }
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        return source == kIOPSBatteryPowerValue ? .battery : .unknown
    }
}
