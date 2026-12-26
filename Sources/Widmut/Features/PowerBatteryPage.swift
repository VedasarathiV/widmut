import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import SwiftUI

struct BatteryDetails: Sendable {
    let present: Bool
    let readError: String?
    let currentPercent: Int?
    let healthPercent: Int?
    let cycleCount: Int?
    let temperatureC: Double?
    let isCharging: Bool?
    let externalConnected: Bool?
    let adapterWatts: Int?
    let designCapacity: Int?
    let maxCapacity: Int?
}

struct SleepAssertion: Identifiable, Hashable, Sendable {
    let pid: Int32
    let processName: String
    let assertionType: String
    let reason: String
    let processIdentity: ProcessIdentity?

    var id: String { "\(pid):\(assertionType):\(reason)" }
    var isSystemCritical: Bool {
        pid <= 300 || processName == "powerd" || processName == "WindowServer" || processName == "loginwindow"
            || processIdentity?.isAppleSystemExecutable == true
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
    @Published var assertionsUnavailable: String?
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
            let wakeResult = Self.readSleepAssertions()
            await MainActor.run { [weak self] in
                self?.battery = bat
                self?.assertions = wakeResult.assertions
                self?.assertionsUnavailable = wakeResult.error
                self?.loading = false
            }
        }
    }

    func stopAssertionProcess(_ item: SleepAssertion) {
        guard !item.isSystemCritical, item.pid > 1 else { return }
        guard let identity = item.processIdentity, identity.isCurrent else {
            statusNote = "\(item.processName) changed since the scan. Refresh the list before stopping it."
            refresh()
            return
        }
        if Darwin.kill(item.pid, SIGTERM) == 0 {
            statusNote = "Sent a normal stop signal to \(item.processName) (PID \(item.pid)). Checking whether it exits…"
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                self.statusNote = identity.isCurrent
                    ? "Stop signal sent to \(item.processName), but it is still running. It may be saving work or ignoring the request."
                    : "\(item.processName) stopped."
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
            return BatteryDetails(present: false, readError: error.localizedDescription, currentPercent: nil, healthPercent: nil, cycleCount: nil,
                                  temperatureC: nil, isCharging: nil, externalConnected: nil,
                                  adapterWatts: nil, designCapacity: nil, maxCapacity: nil)
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            return BatteryDetails(present: false, readError: "macOS battery probe exited with status \(p.terminationStatus).", currentPercent: nil, healthPercent: nil, cycleCount: nil,
                                  temperatureC: nil, isCharging: nil, externalConnected: nil,
                                  adapterWatts: nil, designCapacity: nil, maxCapacity: nil)
        }
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return BatteryDetails(present: false, readError: nil, currentPercent: nil, healthPercent: nil, cycleCount: nil,
                                  temperatureC: nil, isCharging: nil, externalConnected: nil,
                                  adapterWatts: nil, designCapacity: nil, maxCapacity: nil)
        }

        func intVal(_ key: String) -> Int? {
            let pattern = "\"\(key)\"\\s*=\\s*(\\d+)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return Int(text[r])
        }

        func boolVal(_ key: String) -> Bool? {
            let pattern = "\"\(key)\"\\s*=\\s*(Yes|No|true|false)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            let s = text[r].lowercased()
            return s == "yes" || s == "true"
        }

        let design = intVal("DesignCapacity")
        let maxCap = intVal("AppleRawMaxCapacity") ?? intVal("NominalChargeCapacity") ?? intVal("MaxCapacity")
        let health: Int? = if let design, design > 0, let maxCap, maxCap > 0 {
            min(100, Int((Double(maxCap) / Double(design)) * 100.0))
        } else {
            nil
        }
        let rawTemp = intVal("Temperature")
        let tempC = rawTemp.map { Double($0) / 100.0 }

        return BatteryDetails(
            present: true,
            readError: nil,
            currentPercent: intVal("CurrentCapacity"),
            healthPercent: health,
            cycleCount: intVal("CycleCount"),
            temperatureC: tempC,
            isCharging: boolVal("IsCharging"),
            externalConnected: boolVal("ExternalConnected"),
            adapterWatts: intVal("Watts"),
            designCapacity: design,
            maxCapacity: maxCap
        )
    }

    private nonisolated static func readSleepAssertions() -> (assertions: [SleepAssertion], error: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "assertions"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return ([], "macOS couldn’t start the sleep-assertion check: \(error.localizedDescription)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            return ([], "macOS sleep-assertion check exited with status \(p.terminationStatus).")
        }
        guard let text = String(data: data, encoding: .utf8) else { return ([], "macOS returned unreadable sleep-assertion data.") }

        var list: [SleepAssertion] = []
        let pattern = #"pid\s+(\d+)\(([^)]+)\):\s+\[[^\]]+\]\s+\S+\s+(\S+)\s+named:\s+"([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return ([], "Widmut couldn’t interpret the sleep-assertion output.") }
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
                reason: String(s[reasonR]),
                processIdentity: ProcessIdentity.capture(pid: pid, expectedName: String(s[procR]))
            ))
        }
        return (list, nil)
    }
}

struct PowerBatteryPage: View {
    @ObservedObject var store: PowerBatteryStore
    @ViewState private var confirmStop: ConfirmAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 1. Visual Battery & Power Gauges
            if let bat = store.battery {
                if bat.present {
                    HStack(spacing: 16) {
                        GlowCard(glow: .lime, style: .rim, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label("Charge", systemImage: bat.isCharging == true ? "bolt.fill" : "battery.100")
                                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.success)
                                    Spacer()
                                    let source = bat.isCharging == true ? "Charging" : (bat.externalConnected.map { $0 ? "AC Power" : "Battery" } ?? "Power status unavailable")
                                    Tag(text: source,
                                        color: bat.isCharging == true ? Theme.success : Theme.accent)
                                }
                                MetricValue(value: bat.currentPercent.map(String.init) ?? "—", unit: bat.currentPercent == nil ? "Unavailable" : "%", dot: 5)
                                if let percent = bat.currentPercent {
                                    DotMeter(value: min(1, max(0, Double(percent) / 100.0)), count: 22, color: Theme.success)
                                }
                            }
                        }

                        GlowCard(glow: .blue, style: .core, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Battery Health", systemImage: "heart.fill")
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Glow.blue.color)
                                MetricValue(value: bat.healthPercent.map(String.init) ?? "—", unit: bat.healthPercent == nil ? "Unavailable" : "%", dot: 5)
                                if let percent = bat.healthPercent {
                                    DotMeter(value: min(1, max(0, Double(percent) / 100.0)), count: 22,
                                             color: percent >= 80 ? Glow.blue.color : Theme.warning)
                                }
                            }
                        }

                        GlowCard(glow: .ember, style: .core, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Cycles & Temp", systemImage: "thermometer.medium")
                                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                                MetricValue(value: bat.cycleCount.map(String.init) ?? "—", unit: bat.cycleCount == nil ? "Cycles unavailable" : "cycles", dot: 5)
                                Text(batteryDetailLine(temperature: bat.temperatureC, watts: bat.adapterWatts))
                                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }
                } else {
                    GlowCard(glow: .sage, style: .plain, padding: 16) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(bat.readError == nil ? "No battery telemetry is available" : "Battery readings unavailable",
                                  systemImage: bat.readError == nil ? "desktopcomputer" : "exclamationmark.triangle")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(bat.readError == nil ? Theme.secondaryText : Theme.warning)
                            if let error = bat.readError { Text(error).caption() }
                            Text("Keep Awake and sleep assertions are still available.").caption()
                        }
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
                        Tag(text: "\(store.assertions.count) active", color: store.assertions.isEmpty ? Theme.success : Theme.accent)
                    }

                    if let error = store.assertionsUnavailable {
                        Label("Sleep assertions unavailable", systemImage: "exclamationmark.triangle")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.warning)
                        Text(error).caption()
                        Button("Try again") { store.refresh() }.buttonStyle(.pillSecondary)
                    } else if store.assertions.isEmpty {
                        Label("Nothing is blocking Mac sleep right now.", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 13)).foregroundStyle(Theme.success)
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
                                    Tag(text: item.assertionType, color: Theme.accent)
                                if !item.isSystemCritical, item.processIdentity != nil {
                                    Button("Stop") {
                                        confirmStop = ConfirmAction(
                                            title: "Stop \(item.processName)?",
                                            message: "This sends a normal quit signal to PID \(item.pid), which currently has a \(item.assertionType) sleep assertion. The assertion may be owned by a document or task in that app.",
                                            button: "Stop Process"
                                        ) { store.stopAssertionProcess(item) }
                                    }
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
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                store.refresh()
            }
        }
        .confirmation($confirmStop)
    }

    private func batteryDetailLine(temperature: Double?, watts: Int?) -> String {
        var details: [String] = []
        if let temperature { details.append(String(format: "%.1f °C", temperature)) }
        if let watts { details.append("\(watts) W adapter") }
        return details.isEmpty ? "Battery telemetry unavailable" : details.joined(separator: " · ")
    }
}
