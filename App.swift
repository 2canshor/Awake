// App.swift — Awake: Apple HIG two-layer menu-bar utility keeping a MacBook awake
// with the lid closed via `pmset disablesleep`, with auto-off timer, battery cutoff,
// Low Power Mode safety net, and Launch at Login.
import AppKit
import QuartzCore
import ServiceManagement
import SwiftUI

// MARK: - Tunables & Domain Models

private let pollInterval: TimeInterval = 60
private let floorKey = "batteryFloorPercent"
private let legacySuiteName = "com.aboudjem.Sleepless"
private let floorDefault = 15
private let floorMin = 5
private let floorMax = 50

enum SleepGlyph: Equatable {
    case off
    case on
    case armed
}

enum AutoOffPreset: Int, CaseIterable, Identifiable {
    case off = 0
    case oneHour = 60
    case twoHours = 120
    case fourHours = 240

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .off: return "Off"
        case .oneHour: return "1h"
        case .twoHours: return "2h"
        case .fourHours: return "4h"
        }
    }
}

private enum ToggleResult: Equatable {
    case ok
    case grantMissing
    case failed(String)
}

private func makeAwakeGlyph(_ glyph: SleepGlyph) -> NSImage {
    let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular).applying(.init(scale: .medium))
    let name = (glyph == .off) ? "eye" : "eye.fill"
    let base = NSImage(systemSymbolName: name, accessibilityDescription: "Awake")?
        .withSymbolConfiguration(cfg)
        ?? NSImage(systemSymbolName: "eye", accessibilityDescription: "Awake")
        ?? NSImage()

    guard glyph == .armed else {
        base.isTemplate = true
        return base
    }
    let size = base.size
    guard size.width > 0, size.height > 0 else {
        base.isTemplate = true
        return base
    }
    let composed = NSImage(size: size)
    composed.lockFocus()
    base.draw(in: NSRect(origin: .zero, size: size))
    let d: CGFloat = 4.0
    let dot = NSBezierPath(ovalIn: NSRect(
        x: size.width - d,
        y: size.height - d,
        width: d,
        height: d
    ))
    NSColor.black.setFill()
    dot.fill()
    composed.unlockFocus()
    composed.isTemplate = true
    return composed
}

// MARK: - ViewModel

@MainActor
final class AwakeViewModel: ObservableObject {
    @Published var isOn: Bool = false
    @Published var isArmedOnBattery: Bool = false
    @Published var batteryPercent: Int = 100
    @Published var batteryFloorPercent: Int = floorDefault
    @Published var autoOffPreset: AutoOffPreset = .off
    @Published var countdownText: String? = nil
    @Published var launchAtLogin: Bool = false
    @Published var isSettingsOpen: Bool = false
    @Published var isHoveringMainCard: Bool = false
    @Published var isHoveringQuit: Bool = false

    var onGlyphChanged: ((SleepGlyph, String) -> Void)?

    private var userForcedOn: Bool = false
    private var keepAwakeTimer: Timer?
    private var countdownTicker: Timer?
    private var pollTimer: Timer?
    private var timerEndDate: Date?
    private var isPopoverOpen: Bool = false

    init() {
        let saved = UserDefaults.standard.object(forKey: floorKey) as? Int
            ?? UserDefaults(suiteName: legacySuiteName)?.object(forKey: floorKey) as? Int
            ?? floorDefault
        let clamped = min(max(saved, floorMin), floorMax)
        batteryFloorPercent = clamped
        if UserDefaults.standard.object(forKey: floorKey) == nil {
            UserDefaults.standard.set(clamped, forKey: floorKey)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func startMonitoring() {
        refresh()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopMonitoring() {
        pollTimer?.invalidate(); pollTimer = nil
        cancelKeepAwakeTimer()
    }

    func popoverOpened() {
        isPopoverOpen = true
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if keepAwakeTimer != nil { startCountdownTicker() }
        updateCountdownText()
        refreshAsync()
    }

    func popoverClosed() {
        isPopoverOpen = false
        countdownTicker?.invalidate(); countdownTicker = nil
        isSettingsOpen = false
        isHoveringMainCard = false
        isHoveringQuit = false
    }

    var statusColor: Color {
        guard isOn else { return .secondary }
        return isArmedOnBattery ? .orange : .green
    }

    var statusText: String {
        guard isOn else { return "Off" }
        if isSettingsOpen, let cd = countdownText { return "Awake · \(cd)" }
        if isArmedOnBattery { return "Awake · \(batteryPercent)% battery" }
        return "Awake · On power"
    }

    var mainSubtitle: String {
        if !isOn { return "Lid closed" }
        if isArmedOnBattery { return "Lid closed · Cutoff \(batteryFloorPercent)%" }
        return "Lid closed · Active"
    }

    func setKeepAwake(_ wantOn: Bool) {
        var result = setDisableSleep(wantOn)
        if wantOn, result == .grantMissing {
            if installGrantViaAuth() { result = setDisableSleep(true) }
            if result != .ok {
                notify("Couldn't keep awake. Permission isn't set up yet.")
                refresh()
                return
            }
        }
        userForcedOn = wantOn && result == .ok
        refresh()
        if isOn, autoOffPreset != .off {
            startKeepAwakeTimer(minutes: autoOffPreset.rawValue)
        }
    }

    func selectAutoOff(_ preset: AutoOffPreset) {
        autoOffPreset = preset
        if isOn, preset != .off {
            startKeepAwakeTimer(minutes: preset.rawValue)
        } else {
            cancelKeepAwakeTimer()
            updateCountdownText()
        }
    }

    func setBatteryFloor(_ percent: Int) {
        let clamped = min(max(percent, floorMin), floorMax)
        if clamped != batteryFloorPercent {
            batteryFloorPercent = clamped
            UserDefaults.standard.set(clamped, forKey: floorKey)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Awake: login item update failed: %@", error.localizedDescription)
            notify("Couldn't update Launch at Login.")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func refresh() {
        let snap = Self.readSystemSnapshot()
        applyState(on: snap.on, batt: snap.batt)
        if snap.on { enforceSafetyNets(batt: snap.batt) }
    }

    func refreshAsync() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let snap = Self.readSystemSnapshot()
            await MainActor.run {
                guard let self else { return }
                self.applyState(on: snap.on, batt: snap.batt)
                if snap.on { self.enforceSafetyNets(batt: snap.batt) }
            }
        }
    }

    private func applyState(on: Bool, batt: (onBattery: Bool, discharging: Bool, percent: Int)? = nil) {
        if isOn != on { isOn = on }
        if !on { cancelKeepAwakeTimer() }
        let batt = batt ?? Self.readBatteryStatus()
        if batteryPercent != batt.percent { batteryPercent = batt.percent }
        let armed = on && batt.onBattery && batt.discharging
        if isArmedOnBattery != armed { isArmedOnBattery = armed }
        let glyph: SleepGlyph = on ? (armed ? .armed : .on) : .off
        let tip: String
        if on {
            tip = armed
                ? "Awake: on (battery). Cutoff at \(batteryFloorPercent)% or Low Power Mode."
                : "Awake: on. Stays awake with lid closed."
        } else {
            tip = "Awake: off."
        }
        onGlyphChanged?(glyph, tip)
        updateCountdownText()
    }

    private func startKeepAwakeTimer(minutes: Int) {
        cancelKeepAwakeTimer()
        guard minutes > 0, isOn else { updateCountdownText(); return }
        let seconds = TimeInterval(minutes * 60)
        timerEndDate = Date().addingTimeInterval(seconds)
        keepAwakeTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.keepAwakeTimerFired() }
        }
        if isPopoverOpen { startCountdownTicker() }
        updateCountdownText()
    }

    private func cancelKeepAwakeTimer() {
        keepAwakeTimer?.invalidate(); keepAwakeTimer = nil
        countdownTicker?.invalidate(); countdownTicker = nil
        timerEndDate = nil
    }

    private func keepAwakeTimerFired() {
        setDisableSleep(false)
        cancelKeepAwakeTimer()
        autoOffPreset = .off
        applyState(on: readSleepDisabled())
        notify("Auto-off timer ended. Awake turned off.")
    }

    private func startCountdownTicker() {
        countdownTicker?.invalidate()
        countdownTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateCountdownText() }
        }
    }

    private func updateCountdownText() {
        guard let end = timerEndDate, isOn else {
            if countdownText != nil { countdownText = nil }
            return
        }
        let remaining = Int(end.timeIntervalSinceNow.rounded())
        guard remaining > 0 else {
            if countdownText != nil { countdownText = nil }
            return
        }
        let h = remaining / 3600, m = (remaining % 3600) / 60, s = remaining % 60
        countdownText = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func enforceSafetyNets(batt: (onBattery: Bool, discharging: Bool, percent: Int)? = nil) {
        let batt = batt ?? Self.readBatteryStatus()
        if batteryPercent != batt.percent { batteryPercent = batt.percent }
        guard batt.onBattery, batt.discharging else { return }
        if batt.percent <= batteryFloorPercent {
            setDisableSleep(false)
            userForcedOn = false
            applyState(on: Self.readSleepDisabled())
            notify("Battery low (\(batt.percent)%). Awake turned off.")
            return
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled && !userForcedOn {
            setDisableSleep(false)
            applyState(on: Self.readSleepDisabled())
            notify("Low Power Mode on. Awake turned off.")
        }
    }

    @discardableResult
    private func setDisableSleep(_ on: Bool) -> ToggleResult {
        let (exit, _, err) = runPrivileged(["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
        if exit == 0 { return .ok }
        if err.range(of: "a password is required", options: .caseInsensitive) != nil
            || err.range(of: "not allowed", options: .caseInsensitive) != nil
            || err.range(of: "may not run", options: .caseInsensitive) != nil {
            return .grantMissing
        }
        return .failed(err.isEmpty ? "exit \(exit)" : err.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @discardableResult
    private func installGrantViaAuth() -> Bool {
        let intro = NSAlert()
        intro.alertStyle = .informational
        intro.messageText = "Enable Awake"
        intro.informativeText = "Awake changes a protected macOS setting (pmset disablesleep) and needs your permission once. Authenticate with Touch ID or your password; after that the toggle works without prompts."
        intro.addButton(withTitle: "Enable")
        intro.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        guard intro.runModal() == .alertFirstButtonReturn else { return false }

        guard let res = Bundle.main.resourcePath else { return false }
        let grant = res + "/grant.sh"
        let shellCmd = "AWAKE_USER='\(NSUserName())' /bin/bash '\(grant)' --yes"
        let escaped = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "do shell script \"\(escaped)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", osa]
        proc.standardOutput = Pipe(); proc.standardError = Pipe()
        do { try proc.run(); proc.waitUntilExit() }
        catch { notify("Couldn't start setup."); return false }
        if proc.terminationStatus == 0 { return true }
        if proc.terminationStatus != 128 {
            notify("Setup didn't complete. Try again or run grant.sh.")
        }
        return false
    }

    private func runPrivileged(_ args: [String]) -> (exit: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() }
        catch {
            NSLog("Awake: failed to launch sudo: %@", error.localizedDescription)
            return (-1, "", "launch failed: \(error.localizedDescription)")
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? "")
    }

    nonisolated static func readSystemSnapshot() -> (on: Bool, batt: (onBattery: Bool, discharging: Bool, percent: Int)) {
        (readSleepDisabled(), readBatteryStatus())
    }

    nonisolated static func readSleepDisabled() -> Bool {
        let out = runCaptureStatic("/usr/bin/pmset", ["-g"])
        for line in out.split(whereSeparator: { $0 == "\n" }) {
            if line.range(of: "SleepDisabled", options: .caseInsensitive) != nil {
                let toks = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if let last = toks.last { return last == "1" }
            }
        }
        return false
    }

    nonisolated static func readBatteryStatus() -> (onBattery: Bool, discharging: Bool, percent: Int) {
        let out = runCaptureStatic("/usr/bin/pmset", ["-g", "batt"])
        let onBattery = out.contains("Battery Power")
        let discharging = out.range(of: "discharging", options: .caseInsensitive) != nil
        var percent = 100
        for tok in out.split(whereSeparator: { " \t\n;".contains($0) }) {
            if tok.hasSuffix("%"), let v = Int(tok.dropLast()) { percent = v; break }
        }
        return (onBattery, discharging, percent)
    }

    private func readSleepDisabled() -> Bool { Self.readSleepDisabled() }
    private func batteryStatus() -> (onBattery: Bool, discharging: Bool, percent: Int) { Self.readBatteryStatus() }

    private func notify(_ message: String) {
        let safe = message.replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(safe)\" with title \"Awake\" sound name \"Tink\""
        _ = Self.runCaptureStatic("/usr/bin/osascript", ["-e", script])
    }

    @discardableResult
    nonisolated static func runCaptureStatic(_ launchPath: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() }
        catch { NSLog("Awake: failed to launch %@: %@", launchPath, error.localizedDescription); return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - Apple HIG Control-Layer Liquid Glass Helpers (Folder Link Style)

@available(macOS 26.0, *)
private struct NativeControlGlass: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSGlassEffectView {
        let v = NSGlassEffectView()
        v.style = .regular
        v.cornerRadius = cornerRadius
        if #available(macOS 27.0, *) { v.effectIsInteractive = true }
        return v
    }

    func updateNSView(_ v: NSGlassEffectView, context: Context) {
        v.cornerRadius = cornerRadius
    }
}

private extension View {
    @ViewBuilder
    func controlGlassCapsule(height: CGFloat = 28, tint: Color? = nil) -> some View {
        if let tint {
            background(tint, in: Capsule())
        } else if #available(macOS 26.0, *) {
            background {
                ZStack {
                    Capsule().fill(Color.primary.opacity(0.05))
                    NativeControlGlass(cornerRadius: height / 2)
                }.allowsHitTesting(false)
            }
        } else {
            background(Color.primary.opacity(0.08), in: Capsule())
        }
    }

    @ViewBuilder
    func controlGlassCircle(size: CGFloat = 28, tint: Color? = nil) -> some View {
        if let tint {
            background(tint, in: Circle())
        } else if #available(macOS 26.0, *) {
            background {
                ZStack {
                    Circle().fill(Color.primary.opacity(0.05))
                    NativeControlGlass(cornerRadius: size / 2)
                }.allowsHitTesting(false)
            }
        } else {
            background(Color.primary.opacity(0.08), in: Circle())
        }
    }
}

// MARK: - Apple HIG Two-Layer Menu Bar Panel

struct AwakePanelView: View {
    @ObservedObject var vm: AwakeViewModel

    var body: some View {
        VStack(spacing: 0) {
            topControlLayer
            Group {
                if vm.isSettingsOpen {
                    settingsContentLayer.transition(.opacity)
                } else {
                    mainContentLayer.transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            bottomControlLayer
        }
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var topControlLayer: some View {
        if vm.isSettingsOpen {
            HStack(spacing: 8) {
                Text("Settings").font(.headline).padding(.leading, 4)
                Spacer()
                Button {
                    withAnimation(.snappy(duration: 0.16)) { vm.isSettingsOpen = false }
                } label: {
                    Text("Done")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .controlGlassCapsule(height: 28)
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)
        } else {
            HStack(spacing: 8) {
                Text("Awake").font(.headline).padding(.leading, 4)
                Spacer()
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
    }

    private var mainContentLayer: some View {
        VStack(spacing: 10) {
            // Primary Toggle Card
            HStack(spacing: 10) {
                Image(systemName: vm.isOn ? "eye.fill" : "eye")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(vm.isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Awake").font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    Text(vm.mainSubtitle).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }

                Spacer(minLength: 8)

                Toggle("", isOn: Binding(
                    get: { vm.isOn },
                    set: { newValue in withAnimation(.snappy(duration: 0.16)) { vm.setKeepAwake(newValue) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(
                vm.isOn
                    ? Color.accentColor.opacity(vm.isHoveringMainCard ? 0.18 : 0.14)
                    : Color.primary.opacity(vm.isHoveringMainCard ? 0.085 : 0.055),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onTapGesture {
                withAnimation(.snappy(duration: 0.16)) { vm.setKeepAwake(!vm.isOn) }
            }
            .onHover { vm.isHoveringMainCard = $0 }

            // Auto-Off Timer Card
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Auto-Off").font(.subheadline).foregroundStyle(.primary)
                    Spacer(minLength: 6)
                    HStack(spacing: 2) {
                        ForEach(AutoOffPreset.allCases) { preset in
                            let selected = vm.autoOffPreset == preset
                            Button {
                                withAnimation(.snappy(duration: 0.16)) { vm.selectAutoOff(preset) }
                            } label: {
                                Text(preset.label)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.85))
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(selected ? Color.accentColor : Color.clear, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                if let cd = vm.countdownText {
                    Divider().opacity(0.45).padding(.leading, 12)
                    HStack(spacing: 6) {
                        Image(systemName: "timer")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Ends in \(cd)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                        Button {
                            withAnimation(.snappy(duration: 0.16)) { vm.selectAutoOff(.off) }
                        } label: {
                            Text("Cancel")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.09), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var settingsContentLayer: some View {
        VStack(spacing: 10) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Battery Cutoff").font(.subheadline)
                        Spacer()
                        Text("\(vm.batteryFloorPercent)%")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(vm.batteryFloorPercent) },
                            set: { vm.setBatteryFloor(Int($0.rounded())) }
                        ),
                        in: Double(floorMin)...Double(floorMax)
                    )
                    .controlSize(.small)
                    HStack {
                        Text("\(floorMin)%").font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                        Spacer()
                        Text("\(floorMax)%").font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                Divider().opacity(0.45).padding(.leading, 12)

                HStack {
                    Text("Launch at Login").font(.subheadline)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { vm.launchAtLogin },
                        set: { vm.setLaunchAtLogin($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                HStack {
                    Text("Quit Awake")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(vm.isHoveringQuit ? Color.red : Color.primary)
                    Spacer()
                    Text("⌘Q").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    vm.isHoveringQuit ? Color.red.opacity(0.12) : Color.primary.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { vm.isHoveringQuit = $0 }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var bottomControlLayer: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(vm.statusColor).frame(width: 6, height: 6)
                Text(vm.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Button {
                withAnimation(.snappy(duration: 0.16)) { vm.isSettingsOpen.toggle() }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(vm.isSettingsOpen ? .white : .primary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .controlGlassCircle(size: 28, tint: vm.isSettingsOpen ? .accentColor : nil)
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
}

// MARK: - App Lifecycle & Popover

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let viewModel = AwakeViewModel()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var localKeyMonitor: Any?
    private var lastClosedAt: Date = .distantPast
    private var lastOpenedAt: Date = .distantPast
    private var showGeneration: Int = 0
    private var isExplicitlyClosing: Bool = false

    private let offGlyph = makeAwakeGlyph(.off)
    private let onGlyph = makeAwakeGlyph(.on)
    private let armedGlyph = makeAwakeGlyph(.armed)
    private var currentGlyph: SleepGlyph = .off

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--snapshot"), idx + 1 < args.count {
            renderSnapshotsAndExit(to: URL(fileURLWithPath: args[idx + 1], isDirectory: true))
            return
        }
        if args.contains("--enable-login") {
            viewModel.setLaunchAtLogin(true)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = offGlyph
            button.target = self
            button.action = #selector(togglePopoverFromStatusItem(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.toolTip = "Awake"
        }
        statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        let hosting = NSHostingController(rootView: AwakePanelView(vm: viewModel))
        hosting.sizingOptions = [.preferredContentSize]
        pop.contentViewController = hosting
        popover = pop

        viewModel.onGlyphChanged = { [weak self] glyph, tip in
            self?.updateStatusItem(glyph: glyph, toolTip: tip)
        }
        viewModel.startMonitoring()
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeKeyMonitor()
        viewModel.stopMonitoring()
    }

    private func updateStatusItem(glyph: SleepGlyph, toolTip: String) {
        guard let button = statusItem?.button else { return }
        let targetImage: NSImage
        switch glyph {
        case .off: targetImage = offGlyph
        case .on: targetImage = onGlyph
        case .armed: targetImage = armedGlyph
        }
        if glyph != currentGlyph {
            currentGlyph = glyph
            button.image = targetImage
            pulseStatusItem()
        }
        button.toolTip = toolTip
    }

    private func pulseStatusItem() {
        guard let b = statusItem?.button else { return }
        b.wantsLayer = true
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.3
        pulse.toValue = 1.0
        pulse.duration = 0.34
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        b.layer?.add(pulse, forKey: "statePulse")
    }

    @objc private func togglePopoverFromStatusItem(_ sender: Any?) {
        guard let pop = popover else { return }
        if pop.isShown {
            isExplicitlyClosing = true
            pop.behavior = .transient
            pop.performClose(sender)
        } else if Date().timeIntervalSince(lastClosedAt) > 0.25 {
            showPopover()
        }
    }

    private func showPopover() {
        guard let pop = popover, let button = statusItem?.button, !pop.isShown else { return }
        showGeneration &+= 1
        let gen = showGeneration
        lastOpenedAt = Date()
        isExplicitlyClosing = false

        // Pre-measure SwiftUI view so the popover opens at exact final height with zero resize flicker.
        if let v = pop.contentViewController?.view {
            v.layoutSubtreeIfNeeded()
            let fit = v.fittingSize
            if fit.width > 0, fit.height > 0 {
                pop.contentSize = fit
            }
        }

        // Guard against macOS transient auto-dismiss during async app activation / mouseUp settle.
        pop.behavior = .applicationDefined
        NSApplication.shared.activate(ignoringOtherApps: true)
        let anchor = button.window?.contentView ?? button
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKeyAndOrderFront(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.showGeneration == gen, self.popover?.isShown == true else { return }
            self.popover?.behavior = .transient
        }
    }

    func popoverWillShow(_ notification: Notification) {
        statusItem?.button?.highlight(true)
        viewModel.popoverOpened()
        installKeyMonitor()
    }

    func popoverDidShow(_ notification: Notification) {
        // Re-assert highlight after AppKit's mouseUp button tracking clears it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover?.isShown == true else { return }
            self.statusItem?.button?.highlight(true)
        }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        if !isExplicitlyClosing && Date().timeIntervalSince(lastOpenedAt) < 0.25 {
            return false
        }
        return true
    }

    func popoverDidClose(_ notification: Notification) {
        isExplicitlyClosing = false
        showGeneration &+= 1
        lastClosedAt = Date()
        removeKeyMonitor()
        statusItem?.button?.highlight(false)
        viewModel.popoverClosed()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased(), chars == "q" {
                NSApplication.shared.terminate(nil)
                return nil
            }
            if event.keyCode == 53 {
                if viewModel.isSettingsOpen {
                    withAnimation(.snappy(duration: 0.16)) { self.viewModel.isSettingsOpen = false }
                    return nil
                }
                popover?.performClose(nil)
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    private func renderSnapshotsAndExit(to outDir: URL) {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        func capture(name: String, appearanceName: NSAppearance.Name) {
            let appearance = NSAppearance(named: appearanceName)
            let isDark = (appearanceName == .darkAqua)
            let root = ZStack {
                (isDark ? Color(white: 0.06) : Color(white: 0.88))
                AwakePanelView(vm: viewModel)
                    .background(
                        isDark ? Color(white: 0.14).opacity(0.95) : Color(white: 0.97).opacity(0.96),
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                    )
                    .shadow(color: .black.opacity(isDark ? 0.45 : 0.16), radius: 18, y: 8)
                    .padding(20)
            }
            .environment(\.colorScheme, isDark ? .dark : .light)
            .fixedSize()

            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            let fitting = host.fittingSize
            host.frame = NSRect(origin: .zero, size: fitting)
            host.layoutSubtreeIfNeeded()
            let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = appearance
            win.contentView = host
            win.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: outDir.appendingPathComponent("\(name).png"))
            }
        }

        // 1. Main OFF
        viewModel.isSettingsOpen = false
        viewModel.isOn = false
        viewModel.isArmedOnBattery = false
        viewModel.autoOffPreset = .off
        viewModel.countdownText = nil
        capture(name: "main-off-dark", appearanceName: .darkAqua)
        capture(name: "main-off-light", appearanceName: .aqua)

        // 2. Main ON (on battery with timer countdown active)
        viewModel.isOn = true
        viewModel.isArmedOnBattery = true
        viewModel.batteryPercent = 84
        viewModel.batteryFloorPercent = 10
        viewModel.autoOffPreset = .twoHours
        viewModel.countdownText = "1:59:42"
        capture(name: "main-on-dark", appearanceName: .darkAqua)
        capture(name: "main-on-light", appearanceName: .aqua)

        // 3. Settings
        viewModel.isSettingsOpen = true
        viewModel.launchAtLogin = true
        capture(name: "settings-dark", appearanceName: .darkAqua)
        capture(name: "settings-light", appearanceName: .aqua)

        NSApplication.shared.terminate(nil)
    }
}

nonisolated(unsafe) private var delegateKey: UInt8 = 0

@main
enum AwakeApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        objc_setAssociatedObject(app, &delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }
}
