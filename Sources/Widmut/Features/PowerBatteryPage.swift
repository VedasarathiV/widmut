import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import SwiftUI

struct BatteryDetails: Sendable {
    let present: Bool
    let currentPercent: Int
    let healthPercent: Int
    let cycleCount: Int
    let temperatureC: Double
    let isCharging: Bool
    let externalConnected: Bool
    let adapterWatts: Int
    let designCapacity: Int
    let maxCapacity: Int
}

struct SleepAssertion: Identifiable, Hashable, Sendable {
    let pid: Int32
    let processName: String
    let assertionType: String
    let reason: String

    var id: String { "\(pid):\(assertionType):\(reason)" }
    var isSystemCritical: Bool {
        pid <= 300 || processName == "powerd" || processName == "WindowServer" || processName == "loginwindow"
    }
}

enum KeepAwakeDuration: String, CaseIterable, Identifiable {
    case off = "Off"
    case thirtyMin = "30 Min"
    case oneHour = "1 Hour"
    case indefinite = "Indefinite"

    var id: String { rawValue }
    var seconds: TimeInterval? {
        switch self {
        case .off: nil
        case .thirtyMin: 1800
        case .oneHour: 3600
        case .indefinite: nil
        }
    }
}

@MainActor
final class PowerBatteryStore: ObservableObject {
    @Published var battery: BatteryDetails?
    @Published var assertions: [SleepAssertion] = []
    @Published var keepAwakeMode: KeepAwakeDuration = .off
    @Published var keepAwakeUntil: Date?
    @Published var loading = false
    @Published var statusNote: String?

    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var timerTask: Task<Void, Never>?

    deinit {
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
        }
    }

    func refresh() {
        loading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let bat = Self.readBattery()
            let wakes = Self.readSleepAssertions()
            await MainActor.run { [weak self] in
                self?.battery = bat
                self?.assertions = wakes
                self?.loading = false
            }
        }
    }

    func stopAssertionProcess(_ item: SleepAssertion) {
        guard !item.isSystemCritical, item.pid > 1 else { return }
        if Darwin.kill(item.pid, SIGTERM) == 0 {
            statusNote = "Stopped \(item.processName) (PID \(item.pid))."
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                refresh()
            }
        } else {
            statusNote = "Could not stop \(item.processName): \(String(cString: strerror(errno)))"
        }
    }

    func setKeepAwake(_ mode: KeepAwakeDuration) {
        releaseAssertion()
        timerTask?.cancel()
        timerTask = nil
        keepAwakeUntil = nil

        guard mode != .off else {
            keepAwakeMode = .off
            statusNote = "Normal Mac sleep restored."
            return
        }

        var id: IOPMAssertionID = 0
        let reason = "Widmut Keep Awake (\(mode.rawValue))" as CFString
        let rc = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &id
        )
        guard rc == kIOReturnSuccess else {
            keepAwakeMode = .off
            statusNote = "Could not create macOS power assertion (code \(rc))."
            return
        }
        assertionID = id
        hasAssertion = true
        keepAwakeMode = mode
        if let secs = mode.seconds {
            let target = Date().addingTimeInterval(secs)
            keepAwakeUntil = target
            statusNote = "Staying awake until \(target.formatted(date: .omitted, time: .shortened))."
            timerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(secs))
                guard !Task.isCancelled else { return }
                self?.setKeepAwake(.off)
            }
        } else {
            statusNote = "Staying awake indefinitely."
        }
    }

    private func releaseAssertion() {
        if hasAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            hasAssertion = false
        }
    }

    // MARK: - System Probes

    private nonisolated static func readBattery() -> BatteryDetails {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        p.arguments = ["-rn", "AppleSmartBattery"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            return BatteryDetails(present: false, currentPercent: 0, healthPercent: 0, cycleCount: 0,
                                  temperatureC: 0, isCharging: false, externalConnected: true,
                                  adapterWatts: 0, designCapacity: 0, maxCapacity: 0)
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return BatteryDetails(present: false, currentPercent: 0, healthPercent: 0, cycleCount: 0,
                                  temperatureC: 0, isCharging: false, externalConnected: true,
                                  adapterWatts: 0, designCapacity: 0, maxCapacity: 0)
        }

        func intVal(_ key: String) -> Int? {
            let pattern = "\"\(key)\"\\s*=\\s*(\\d+)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return Int(text[r])
        }

        func boolVal(_ key: String) -> Bool {
            let pattern = "\"\(key)\"\\s*=\\s*(Yes|No|true|false)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return false }
            let s = text[r].lowercased()
            return s == "yes" || s == "true"
        }

        let design = intVal("DesignCapacity") ?? 0
        let maxCap = intVal("AppleRawMaxCapacity") ?? intVal("NominalChargeCapacity") ?? intVal("MaxCapacity") ?? 0
        let health = (design > 0 && maxCap > 0) ? min(100, Int((Double(maxCap) / Double(design)) * 100.0)) : 100
        let currentPct = intVal("CurrentCapacity") ?? 0
        let cycles = intVal("CycleCount") ?? 0
        let rawTemp = intVal("Temperature") ?? 0
        let tempC = rawTemp > 0 ? Double(rawTemp) / 100.0 : 0
        let watts = intVal("Watts") ?? 0

        return BatteryDetails(
            present: true,
            currentPercent: currentPct,
            healthPercent: health,
            cycleCount: cycles,
            temperatureC: tempC,
            isCharging: boolVal("IsCharging"),
            externalConnected: boolVal("ExternalConnected"),
            adapterWatts: watts,
            designCapacity: design,
            maxCapacity: maxCap
        )
    }

    private nonisolated static func readSleepAssertions() -> [SleepAssertion] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "assertions"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var list: [SleepAssertion] = []
        let pattern = #"pid\s+(\d+)\(([^)]+)\):\s+\[[^\]]+\]\s+\S+\s+(\S+)\s+named:\s+"([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for line in text.split(separator: "\n") {
            let s = String(line)
            guard let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let pidR = Range(m.range(at: 1), in: s),
                  let procR = Range(m.range(at: 2), in: s),
                  let typeR = Range(m.range(at: 3), in: s),
                  let reasonR = Range(m.range(at: 4), in: s),
                  let pid = Int32(s[pidR]) else { continue }
            list.append(SleepAssertion(
                pid: pid,
                processName: String(s[procR]),
                assertionType: String(s[typeR]),
                reason: String(s[reasonR])
            ))
        }
        return list
    }
}

struct PowerBatteryPage: View {
    @ObservedObject var store: PowerBatteryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. Visual Battery & Power Gauges
            if let bat = store.battery {
                if bat.present {
                    HStack(spacing: 16) {
                        GlowCard(glow: .lime, style: .rim, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label("Charge", systemImage: bat.isCharging ? "bolt.fill" : "battery.100")
                                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Glow.lime.color)
                                    Spacer()
                                    Tag(text: bat.isCharging ? "Charging" : (bat.externalConnected ? "AC" : "Battery"),
                                        color: bat.isCharging ? Glow.lime.color : Theme.accent)
                                }
                                MetricValue(value: "\(bat.currentPercent)", unit: "%", dot: 5)
                                DotMeter(value: Double(bat.currentPercent) / 100.0, count: 22, color: Glow.lime.color)
                            }
                        }

                        GlowCard(glow: .blue, style: .core, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Battery Health", systemImage: "heart.fill")
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Glow.blue.color)
                                MetricValue(value: "\(bat.healthPercent)", unit: "%", dot: 5)
                                DotMeter(value: Double(bat.healthPercent) / 100.0, count: 22,
                                         color: bat.healthPercent >= 80 ? Glow.blue.color : Theme.accent)
                            }
                        }

                        GlowCard(glow: .ember, style: .core, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Cycles & Temp", systemImage: "thermometer.medium")
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                                MetricValue(value: "\(bat.cycleCount)", unit: "cycles", dot: 5)
                                Text(bat.temperatureC > 0 ? String(format: "%.1f °C · %d W", bat.temperatureC, bat.adapterWatts) : "\(bat.adapterWatts) W adapter")
                                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }
                } else {
                    GlowCard(glow: .sage, style: .plain, padding: 16) {
                        Label("Desktop Mac (AC Power) — Keep Awake & Sleep Assertions are active.", systemImage: "desktopcomputer")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                }
            }

            // 2. Keep Awake (Caffeine Mode) with Live Countdown
            GlowCard(glow: .ember, style: .rim) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Keep Awake", systemImage: "cup.and.saucer.fill")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.accent)
                        Spacer()
                        if let until = store.keepAwakeUntil {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                let rem = max(0, Int(until.timeIntervalSince(ctx.date)))
                                Tag(text: String(format: "%02d:%02d left", rem / 60, rem % 60), color: Theme.accent)
                            }
                        } else if store.keepAwakeMode != .off {
                            Tag(text: "Indefinite", color: Theme.accent)
                        }
                    }

                    HStack(spacing: 10) {
                        ForEach(KeepAwakeDuration.allCases) { mode in
                            Button(mode.rawValue) { store.setKeepAwake(mode) }
                                .buttonStyle(PillButtonStyle(kind: store.keepAwakeMode == mode ? .primary : .secondary))
                        }
                        Spacer()
                        Button("Refresh") { store.refresh() }.buttonStyle(.pillSecondary)
                    }

                    if let note = store.statusNote {
                        Text(note).font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                    }
                }
            }

            // 3. Sleep-Drain Detective with Interactive Stop Button
            GlowCard(glow: .violet, style: .plain) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Sleep-Drain Detective", systemImage: "moon.zzz.fill")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(Glow.violet.color)
                        Spacer()
                        Tag(text: "\(store.assertions.count) active", color: store.assertions.isEmpty ? Glow.lime.color : Theme.accent)
                    }

                    if store.assertions.isEmpty {
                        Label("Nothing is blocking Mac sleep right now.", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13)).foregroundStyle(Glow.lime.color)
                    } else {
                        ForEach(store.assertions) { item in
                            HStack(spacing: 12) {
                                if let appIcon = NSRunningApplication(processIdentifier: item.pid)?.icon {
                                    Image(nsImage: appIcon).resizable().frame(width: 22, height: 22)
                                } else {
                                    Image(systemName: "gearshape.fill").frame(width: 22, height: 22).foregroundStyle(Theme.secondaryText)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.processName).font(.system(size: 13, weight: .semibold))
                                    Text(item.reason).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText).lineLimit(1)
                                }
                                Spacer()
                                Tag(text: item.assertionType, color: Glow.violet.color)
                                if !item.isSystemCritical {
                                    Button("Stop") { store.stopAssertionProcess(item) }
                                        .buttonStyle(.pillDanger)
                                }
                            }
                            Divider().overlay(Theme.hairline)
                        }
                    }
                }
            }
        }
        .onAppear {
            if store.battery == nil { store.refresh() }
        }
    }
}
