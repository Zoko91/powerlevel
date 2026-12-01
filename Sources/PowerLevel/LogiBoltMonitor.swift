import CoreGraphics
import Foundation
import IOKit
import IOKit.hid

final class LogiBoltMonitor {
    private static let vendorID = 0x046D
    private static let productID = 0xC548 // Logi Bolt Receiver
    private static let usagePage = 0xFF00

    private static let swIDGetFeature: UInt8 = 0x0D
    private static let swIDGetBattery: UInt8 = 0x0E

    private struct SlotInfo {
        var kind: DeviceKind
        var name: String
        var batteryFeatureIndex: UInt8?
    }

    private let manager: IOHIDManager
    private var device: IOHIDDevice?
    private var reportBuffer: UnsafeMutableBufferPointer<UInt8>?

    private var slots: [UInt8: SlotInfo] = [:]
    private var pendingFeatureLookup: Set<UInt8> = []
    private var pendingBatteryQuery: Set<UInt8> = []
    private var offlineWakeTimer: Timer?
    private var isDiscovering = false
    private var batteries: [DeviceKind: DeviceBattery] = [
        .mouse: .offline(.mouse, name: "Logitech Mouse"),
        .keyboard: .offline(.keyboard, name: "Logitech Keyboard")
    ]

    var onUpdate: (([DeviceKind: DeviceBattery]) -> Void)?

    var hasOnlineDevice: Bool {
        batteries.values.contains { $0.isOnline && $0.percentage != nil }
    }

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.vendorID,
            kIOHIDProductIDKey as String: Self.productID,
            kIOHIDPrimaryUsagePageKey as String: Self.usagePage
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, dev in
            guard let context else { return }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<LogiBoltMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.attachDevice(dev)
            }
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, dev in
            guard let context else { return }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<LogiBoltMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.detachDevice(dev)
            }
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func stop() {
        stopOfflineWakeTimer()
        if let dev = device {
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            device = nil
        }
        reportBuffer?.deallocate()
        reportBuffer = nil
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func refresh() {
        guard device != nil else { return }
        let hasMouse = slots.values.contains { $0.kind == .mouse }
        let hasKeyboard = slots.values.contains { $0.kind == .keyboard }
        if !hasMouse || !hasKeyboard {
            discoverPairedSlots()
        }
        for (idx, entry) in slots.enumerated() {
            let delay = Double(idx) * 0.04
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let info = self.slots[entry.key] else { return }
                self.queryBattery(slot: entry.key, featureIndex: info.batteryFeatureIndex)
            }
        }
    }

    private func attachDevice(_ dev: IOHIDDevice) {
        guard device == nil else { return }
        guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return }

        let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 32)
        buf.initialize(repeating: 0)
        reportBuffer = buf
        device = dev

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            dev,
            buf.baseAddress!,
            buf.count,
            { context, _, _, _, _, report, length in
                guard let context, length >= 7 else { return }
                let buffer = UnsafeBufferPointer(start: report, count: length)
                MainActor.assumeIsolated {
                    let monitor = Unmanaged<LogiBoltMonitor>.fromOpaque(context).takeUnretainedValue()
                    monitor.handleReport(buffer)
                }
            },
            ctx
        )
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        slots.removeAll()
        pendingFeatureLookup.removeAll()
        pendingBatteryQuery.removeAll()
        discoverPairedSlots()
    }

    private func detachDevice(_ dev: IOHIDDevice) {
        guard let current = device, CFEqual(current, dev) else { return }
        stopOfflineWakeTimer()
        IOHIDDeviceClose(current, IOOptionBits(kIOHIDOptionsTypeNone))
        device = nil
        reportBuffer?.deallocate()
        reportBuffer = nil
        slots.removeAll()
        pendingFeatureLookup.removeAll()
        pendingBatteryQuery.removeAll()

        batteries[.mouse] = .offline(.mouse, name: batteries[.mouse]?.name)
        batteries[.keyboard] = .offline(.keyboard, name: batteries[.keyboard]?.name)
        onUpdate?(batteries)
    }

    private func discoverPairedSlots() {
        guard device != nil, !isDiscovering else { return }
        isDiscovering = true
        // Pace Bolt 0xB5 slot queries (20ms apart) so the receiver TX queue never drops slot 6
        // when another app (e.g. SmoothMX) opens the Bolt receiver simultaneously at login.
        for slot: UInt8 in 1...6 {
            let delay = Double(slot - 1) * 0.020
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.device != nil else { return }
                self.sendShort([0x10, 0xFF, 0x83, 0xB5, 0x50 + slot, 0x00, 0x00])
                if slot == 6 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.isDiscovering = false
                        self?.syncOfflineWakeTimer()
                    }
                }
            }
        }
    }

    private func syncOfflineWakeTimer() {
        let hasOfflinePairedSlot = slots.values.contains { info in
            batteries[info.kind]?.isOnline != true
        }
        if hasOfflinePairedSlot {
            guard offlineWakeTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.checkOfflineSlotsOnInput()
                }
            }
            timer.tolerance = 3.0
            offlineWakeTimer = timer
        } else {
            stopOfflineWakeTimer()
        }
    }

    private func stopOfflineWakeTimer() {
        offlineWakeTimer?.invalidate()
        offlineWakeTimer = nil
    }

    private func checkOfflineSlotsOnInput() {
        guard device != nil else { return }
        for (slot, info) in slots {
            guard batteries[info.kind]?.isOnline != true else { continue }
            let eventType: CGEventType = (info.kind == .keyboard) ? .keyDown : .mouseMoved
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: eventType)
            if idle < 12.0 {
                queryBattery(slot: slot, featureIndex: info.batteryFeatureIndex)
            }
        }
    }

    private func queryBattery(slot: UInt8, featureIndex: UInt8?) {
        if let featureIndex {
            // Unified Battery (0x1004) function 1: get_status
            pendingBatteryQuery.insert(slot)
            sendLong([0x11, slot, featureIndex, (1 << 4) | Self.swIDGetBattery])
        } else {
            // Root (0x0000) function 0: getFeature(0x1004 = Unified Battery)
            pendingFeatureLookup.insert(slot)
            sendLong([0x11, slot, 0x00, Self.swIDGetFeature, 0x10, 0x04])
        }
    }

    private func sendShort(_ payload: [UInt8]) {
        guard let dev = device else { return }
        var report = payload
        if report.count < 7 {
            report.append(contentsOf: repeatElement(0, count: 7 - report.count))
        }
        report.withUnsafeBytes { raw in
            _ = IOHIDDeviceSetReport(
                dev,
                kIOHIDReportTypeOutput,
                CFIndex(0x10),
                raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                7
            )
        }
    }

    private func sendLong(_ payload: [UInt8]) {
        guard let dev = device else { return }
        var report = payload
        if report.count < 20 {
            report.append(contentsOf: repeatElement(0, count: 20 - report.count))
        }
        report.withUnsafeBytes { raw in
            _ = IOHIDDeviceSetReport(
                dev,
                kIOHIDReportTypeOutput,
                CFIndex(0x11),
                raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                20
            )
        }
    }

    private func handleReport(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard bytes.count >= 7 else { return }
        let reportID = bytes[0]
        let slot = bytes[1]

        // 1. Bolt receiver 0xB5 pairing info & device name responses (long report, device 0xFF)
        if reportID == 0x11 && slot == 0xFF && bytes[2] == 0x83 && bytes[3] == 0xB5 {
            let sub = bytes[4]
            if sub >= 0x51 && sub <= 0x56 {
                let targetSlot = sub - 0x50
                let typeByte = bytes[5]
                let isLinked = (typeByte & 0x40) == 0
                let rawType = typeByte & 0x0F
                guard isLinked else { return }

                let kind: DeviceKind? = switch rawType {
                case 0x01: .keyboard
                case 0x02, 0x08, 0x09: .mouse
                default: nil
                }
                guard let kind else { return }

                let isNewSlot = slots[targetSlot] == nil
                if isNewSlot {
                    slots[targetSlot] = SlotInfo(kind: kind, name: kind.fallbackName, batteryFeatureIndex: nil)
                } else {
                    slots[targetSlot]?.kind = kind
                }
                // Request device name and battery with slight spacing so the Bolt TX queue never overflows
                if isNewSlot || slots[targetSlot]?.name == kind.fallbackName {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                        self?.sendShort([0x10, 0xFF, 0x83, 0xB5, 0x60 + targetSlot, 0x01, 0x00])
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.060) { [weak self] in
                    guard let self, let info = self.slots[targetSlot] else { return }
                    self.queryBattery(slot: targetSlot, featureIndex: info.batteryFeatureIndex)
                }
                syncOfflineWakeTimer()
            } else if sub >= 0x61 && sub <= 0x66 && bytes.count >= 8 {
                let targetSlot = sub - 0x60
                let nameLen = Int(bytes[6])
                let end = min(7 + nameLen, bytes.count)
                if nameLen > 0, end > 7,
                   let name = String(bytes: bytes[7..<end], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty,
                   var info = slots[targetSlot] {
                    info.name = name
                    slots[targetSlot] = info
                    if var bat = batteries[info.kind] {
                        bat.name = name
                        batteries[info.kind] = bat
                        onUpdate?(batteries)
                    }
                }
            }
            return
        }

        // 2. Device connection / disconnection notification (short report 0x10, subID 0x41)
        if reportID == 0x10 && bytes[2] == 0x41 && (1...6).contains(slot) {
            if let info = slots[slot] {
                let linkLost = (bytes[4] & 0x40) != 0
                if linkLost {
                    batteries[info.kind] = .offline(info.kind, name: info.name)
                    onUpdate?(batteries)
                    syncOfflineWakeTimer()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self, let latest = self.slots[slot] else { return }
                        self.queryBattery(slot: slot, featureIndex: latest.batteryFeatureIndex)
                    }
                }
            } else {
                // New or previously undiscovered slot just connected
                discoverPairedSlots()
            }
            return
        }

        // 2b. HID++ 1.0 error (0x8F) for a known slot (e.g. 0x09 = ERR_RESOURCE_ERROR when device is off)
        // Only react when PowerLevel itself had an in-flight query for this slot (ignores errors from other apps like SmoothMX).
        if reportID == 0x10 && bytes[2] == 0x8F, let info = slots[slot] {
            let hadPending = pendingFeatureLookup.remove(slot) != nil || pendingBatteryQuery.remove(slot) != nil
            guard hadPending else { return }
            let errCode = bytes[5]
            if errCode == 0x09 || errCode == 0x04 {
                if batteries[info.kind]?.isOnline == true {
                    batteries[info.kind] = .offline(info.kind, name: info.name)
                    onUpdate?(batteries)
                }
                syncOfflineWakeTimer()
            }
            return
        }

        // 3. HID++ 2.0 responses/events for a known slot
        guard reportID == 0x11, var info = slots[slot] else { return }
        let featureIndex = bytes[2]
        let funcAndSw = bytes[3]
        let swID = funcAndSw & 0x0F
        let fn = (funcAndSw & 0xF0) >> 4

        // Any live HID++ 2.0 packet from an offline slot proves the device woke up — refresh its battery immediately!
        if batteries[info.kind]?.isOnline != true,
           !pendingFeatureLookup.contains(slot),
           !pendingBatteryQuery.contains(slot),
           !(featureIndex == 0x00 && fn == 0 && swID == Self.swIDGetFeature),
           !(info.batteryFeatureIndex == featureIndex) {
            queryBattery(slot: slot, featureIndex: info.batteryFeatureIndex)
        }

        // Root GetFeature(0x1004) response — only accept when we actually requested it
        // (avoids collisions when Logi Options+ queries Root 0x00 for unrelated features)
        if featureIndex == 0x00 && fn == 0 && swID == Self.swIDGetFeature {
            guard pendingFeatureLookup.remove(slot) != nil, info.batteryFeatureIndex == nil else {
                return
            }
            let discoveredIndex = bytes[4]
            if discoveredIndex != 0 {
                info.batteryFeatureIndex = discoveredIndex
                slots[slot] = info
                queryBattery(slot: slot, featureIndex: discoveredIndex)
            }
            return
        }

        // Unified Battery (0x1004) response (fn 1, swID 0x0E) or async event (fn 0, swID 0x00)
        if let batIdx = info.batteryFeatureIndex, featureIndex == batIdx {
            let isOurReply = (fn == 1 && swID == Self.swIDGetBattery && pendingBatteryQuery.remove(slot) != nil)
            let isAsyncEvent = (fn == 0 && swID == 0x00)
            guard isOurReply || isAsyncEvent else { return }

            let rawPct = Int(bytes[4])
            let levelMask = bytes[5]
            let rawCharging = bytes[6]

            // Validate Unified Battery payload (levelMask is a single bit in 1|2|4|8, charging in 0...4)
            let validLevel = levelMask == 0x01 || levelMask == 0x02 || levelMask == 0x04 || levelMask == 0x08
            guard rawPct <= 100, rawCharging <= 4, validLevel else {
                // Feature index may have been misidentified; re-discover on next refresh
                info.batteryFeatureIndex = nil
                slots[slot] = info
                return
            }

            let charging: ChargingState = switch rawCharging {
            case 0: .discharging
            case 1, 2: .charging
            case 3: .full
            default: .unknown
            }

            batteries[info.kind] = DeviceBattery(
                kind: info.kind,
                name: info.name,
                percentage: rawPct,
                charging: charging,
                isOnline: true,
                lastUpdated: Date()
            )
            onUpdate?(batteries)
            syncOfflineWakeTimer()
        }
    }
}
