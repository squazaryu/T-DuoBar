import Foundation
import IOKit
import IOKit.ps

enum AccessoryBatteryFallbacks {
    struct Reading: Equatable {
        var percentage: Int?
        var isCharging: Bool?
    }

    static func fillMissingReadings(
        _ connected: [AccessoryBattery],
        readHID: (Set<String>) -> [String: Reading],
        readPowerSources: () -> [String: Reading]
    ) -> [AccessoryBattery] {
        let missing = connected.filter(needsReading)
        guard !missing.isEmpty else { return connected }
        let addresses = Set(missing.compactMap(\.bluetoothAddress))
        let hidReadings = addresses.isEmpty ? [:] : readHID(addresses)
        var result = connected
        for index in result.indices where needsReading(result[index]) {
            if let address = result[index].bluetoothAddress, let reading = hidReadings[address] {
                fill(reading, into: &result[index])
            }
        }

        // pmset has no Bluetooth address. A name must be unique among all
        // connected devices, including devices that already have a reading.
        let grouped = Dictionary(grouping: connected, by: { nameKey($0.name) })
        let candidates = result.indices.filter {
            needsReading(result[$0]) && grouped[nameKey(result[$0].name)]?.count == 1
        }
        guard !candidates.isEmpty else { return result }
        let powerReadings = readPowerSources()
        for index in candidates {
            if let reading = powerReadings[nameKey(result[index].name)] {
                fill(reading, into: &result[index])
            }
        }
        return result
    }

    private static func needsReading(_ item: AccessoryBattery) -> Bool {
        item.percentage == nil || item.isCharging == nil
    }

    private static func fill(_ reading: Reading, into item: inout AccessoryBattery) {
        if item.percentage == nil { item.levels["main"] = reading.percentage }
        if item.isCharging == nil { item.isCharging = reading.isCharging }
    }

    static func readHIDReadings(for addresses: Set<String>) -> [String: Reading] {
        var readings: [String: [Reading]] = [:]
        for serviceClass in ["AppleDeviceManagementHIDEventService", "IOHIDDevice"] {
            collectHIDReadings(className: serviceClass, addresses: addresses, into: &readings)
        }
        return readings.mapValues { entries in
            let levels = Set(entries.compactMap(\.percentage))
            let states = Set(entries.compactMap(\.isCharging))
            return Reading(percentage: levels.count == 1 ? levels.first : nil,
                isCharging: states.count == 1 ? states.first : nil)
        }
    }

    private static func collectHIDReadings(className: String, addresses: Set<String>, into readings: inout [String: [Reading]]) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        while !Task.isCancelled {
            let service = IOIteratorNext(iterator)
            guard service != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(service) }
            guard let transport = registryProperty(service, "Transport") as? String,
                  ["bluetooth", "bluetooth low energy"].contains(transport.lowercased()) else { continue }
            let rawAddress = registryProperty(service, "DeviceAddress") as? String
            let serial = registryProperty(service, "SerialNumber") as? String
            guard let address = AccessoryBatteryParser.normalizedAddress(rawAddress)
                    ?? AccessoryBatteryParser.normalizedAddress(serial), addresses.contains(address) else { continue }
            readings[address, default: []].append(Reading(
                percentage: AccessoryBatteryParser.percentage(registryProperty(service, "BatteryPercent")),
                isCharging: AccessoryBatteryParser.chargingState(registryProperty(service, "IsCharging"))
            ))
        }
    }

    static func powerReadings(in report: Data, excluding names: Set<String>) -> [String: Reading] {
        guard let output = String(data: report, encoding: .utf8) else { return [:] }
        let sourceLine = #/[ \t]*-(.+) \(id=-?[0-9]+\)\t([^\t]*) present: true[ \t]*/#
        let percentagePrefix = #/([0-9]{1,3})%;/#
        let excluded = Set(names.map(nameKey))
        var seenNames = Set<String>()
        var readings: [String: Reading] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: sourceLine) else { continue }
            let name = nameKey(match.1)
            guard !name.isEmpty, !excluded.contains(name) else { continue }
            guard seenNames.insert(name).inserted else {
                readings.removeValue(forKey: name)
                continue
            }
            let charge = match.2.prefixMatch(of: percentagePrefix)
            let percentage = charge.flatMap { AccessoryBatteryParser.percentage(String($0.1)) }
            let stateStart = charge?.range.upperBound ?? match.2.startIndex
            let stateText = match.2[stateStart...].split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let isCharging = stateText.lazy.compactMap { value -> Bool? in
                if value == "finishing charge" { return true }
                return AccessoryBatteryParser.chargingState(value)
            }.first
            if percentage != nil || isCharging != nil {
                readings[name] = Reading(percentage: percentage, isCharging: isCharging)
            }
        }
        return readings
    }

    static func systemPowerSourceNames() -> Set<String> {
        // The public power-source list describes the Mac and any UPS.
        // Exclude those names because pmset includes their batteries as well.
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        return Set(sources.compactMap { source in
            let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            return description?[kIOPSNameKey] as? String
        })
    }

    private static func registryProperty(_ service: io_service_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func nameKey<S: StringProtocol>(_ name: S) -> String {
        name.trimmingCharacters(in: .whitespaces).lowercased()
    }
}
