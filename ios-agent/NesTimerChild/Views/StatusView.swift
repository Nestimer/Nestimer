import FamilyControls
import NesTimerCore
import SwiftUI

/// What the child sees: time left, state, and where to type the parent's code.
struct StatusView: View {
    let onUnpair: () -> Void

    @Environment(\.scenePhase) private var phase
    @State private var decision: Decision?
    @State private var code = ""
    @State private var codeMessage: String?
    @State private var lastSync: Date?
    @State private var refreshing = false
    @FocusState private var codeFocused: Bool
    @State private var tzCode = ""
    @State private var tzMessage: String?
    @State private var homeTZ = AppGroup.homeTimeZone
    // "What counts": changed by a parent, after their code.
    @State private var counted = Selections.load().counted
    @State private var countedCode = ""
    @State private var countedMessage: String?
    @State private var showCountedPicker = false
    @State private var countedLocked = AppGroup.read(Bool.self, from: AppGroup.countedLockedURL) ?? false

    /// The phone's own time zone differs from the one NesTimer follows (travel).
    private var travelling: Bool { TimeZone.current.identifier != homeTZ.identifier }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TimelineView(.everyMinute) { _ in hero }   // the bonus countdown ticks
                } footer: {
                    if let lastSync {
                        Text("Updated \(lastSync.formatted(date: .omitted, time: .shortened)) \u{00B7} pull down to refresh")
                            .frame(maxWidth: .infinity)
                    }
                }
                if travelling {
                    Section {
                        Text("Your time zone changed to \(TimeZone.current.identifier). NesTimer still uses \(homeTZ.identifier) time until a parent confirms.")
                            .font(.callout)
                        TextField("Parent's code to switch", text: $tzCode)
                            .keyboardType(.numberPad)
                            .font(.system(.title3, design: .monospaced))
                            .onChange(of: tzCode) { _, v in
                                tzCode = String(v.filter(\.isNumber).prefix(6))
                                if tzCode.count == 6 { Task { await confirmTimeZone() } }
                            }
                        if let tzMessage { Text(tzMessage).font(.footnote) }
                    } header: {
                        Text("Travelling?")
                    }
                }
                Section {
                    TextField("6-digit code", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .multilineTextAlignment(.center)
                        .font(.system(.title, design: .rounded).monospacedDigit().weight(.semibold))
                        .padding(.vertical, 4)
                        .focused($codeFocused)
                        .onChange(of: code) { _, v in
                            code = String(v.filter(\.isNumber).prefix(6))
                            if code.count == 6 { Task { await submit() } }
                        }
                    if let codeMessage {
                        Text(codeMessage).font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                } header: {
                    Label("Code from your parent", systemImage: "key.fill")
                } footer: {
                    Text("Your parent can open it from the NesTimer app or dashboard.")
                }
                whatCountsSection
                #if DEBUG
                Section("Debug") {
                    Button("Refresh") { Task { await refresh() } }
                    Button("Copy debug log") { UIPasteboard.general.string = DebugLog.read() }
                    Button("Reset today's count") {
                        // Back to what the server holds for this device today.
                        FileStateStore().update { s in
                            let floor = s.snapshot?.deviceUsedMinutes ?? 0
                            s.observedMinutes = floor
                            s.pausedMinutes = 0
                            s.serverFloorMinutes = floor
                            s.reportedMinutes = floor
                            s.lastObservedAt = Date()
                            s.armedEvents = nil   // re-arm from the new base
                        }
                        try? FileManager.default.removeItem(at: DebugLog.url)
                        Task { await refresh() }
                    }
                    Button("Reset pairing", role: .destructive) {
                        Keychain.delete(.apiToken); Keychain.delete(.serverURL); Keychain.delete(.totpSecret)
                        onUnpair()
                    }
                }
                #endif
            }
            .navigationTitle("NesTimer")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await refresh() }
            .familyActivityPicker(isPresented: $showCountedPicker, selection: $counted)
            .onChange(of: showCountedPicker) { _, open in
                if !open { Task { await countedPickerClosed() } }
            }
        }
        .task { await autoRefresh() }
        .onChange(of: phase) { _, p in if p == .active { Task { await autoRefresh() } } }
    }

    private static func summary(_ s: FamilyActivitySelection) -> String {
        "\(s.categoryTokens.count) categories, \(s.applicationTokens.count) apps, \(s.webDomainTokens.count) sites"
    }

    private var whatCountsSection: some View {
        Section {
            Text(Self.summary(Selections.load().counted)).font(.callout)
            if !countedLocked {
                TextField("Parent's code to change (once)", text: $countedCode)
                    .keyboardType(.numberPad)
                    .font(.system(.title3, design: .monospaced))
                    .onChange(of: countedCode) { _, v in
                        countedCode = String(v.filter(\.isNumber).prefix(6))
                        if countedCode.count == 6 { Task { await unlockCountedPicker() } }
                    }
            }
            if let countedMessage { Text(countedMessage).font(.footnote) }
        } header: {
            Text("What counts")
        } footer: {
            Text("Time in these apps and categories uses up the daily limit. When time is up everything except Phone and Messages is blocked.")
        }
    }

    private func unlockCountedPicker() async {
        guard !countedLocked else { return }
        let ok = await Engine.make().verifyParentCode(countedCode)
        countedCode = ""
        if ok {
            counted = Selections.load().counted
            countedMessage = nil
            showCountedPicker = true
        } else {
            countedMessage = "That code didn't work, or it was already used."
        }
    }

    /// Saves the new selection and re-arms monitoring with it. An empty selection would
    /// count nothing: refused.
    private func countedPickerClosed() async {
        var selections = Selections.load()
        guard !countedLocked, counted != selections.counted else { return }
        // At least one category, as at setup: with apps only, any other app is free time.
        guard !counted.categoryTokens.isEmpty else {
            counted = selections.counted
            countedMessage = "Pick at least one category. Nothing was changed."
            return
        }
        selections.counted = counted
        selections.save()
        AppGroup.write(true, to: AppGroup.countedLockedURL)
        countedLocked = true
        countedMessage = "Saved. Counting \(Self.summary(counted)) from now on."
        decision = await Engine.make().countedSelectionChanged(summary: Self.summary(counted))
        lastSync = Date()
    }

    private var hero: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(tint.opacity(0.15)).frame(width: 84, height: 84)
                Image(systemName: symbol)
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(tint)
            }
            Text(headline)
                .font(.system(.largeTitle, design: .rounded).weight(.bold).monospacedDigit())
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .lineLimit(2)
            if let caption {
                Text(caption).font(.headline).foregroundStyle(tint)
            }
            if !detail.isEmpty {
                Text(detail)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private var symbol: String {
        switch decision {
        case .none: return "hourglass"
        case .shield(.downtime): return "moon.zzz.fill"
        case .shield(.clockChanged): return "clock.badge.exclamationmark.fill"
        case .shield(.agentError): return "exclamationmark.triangle.fill"
        case .shield: return "lock.fill"
        case .open(_, .activity): return "figure.run"
        case .open(_, .temporaryUnlock): return "lock.open.fill"
        case .open(_, .bonus): return "gift.fill"
        case .open(nil, _): return "infinity"
        case .open: return "hourglass"
        }
    }

    private var tint: Color {
        switch decision {
        case .none: return .secondary
        case .shield(.downtime): return .indigo
        case .shield(.clockChanged), .shield(.agentError): return .orange
        case .shield: return .red
        case .open(_, .activity), .open(_, .temporaryUnlock), .open(_, .bonus): return .blue
        case .open(let r?, _) where r <= 15: return .orange
        case .open: return .green
        }
    }

    /// Small line under the big time ("left today").
    private var caption: String? {
        if case .open(_, .bonus) = decision { return "bonus left" }
        if case .open(_?, _) = decision { return "left today" }
        return nil
    }

    private var headline: String {
        switch decision {
        case .none: return "Checking…"
        case .shield(.downtime): return "Downtime"
        case .shield(.deviceCapReached): return "Limit reached"
        case .shield(.timeExpired): return "Time's up"
        case .shield(.clockChanged): return "Clock changed"
        case .shield(.agentError): return "Needs attention"
        case .open(_, .bonus(let until)):
            return Self.minutesText(max(0, until.timeIntervalSinceNow / 60))
        case .open(let r, _):
            guard let r else { return "No limit today" }
            return Self.minutesText(r)
        }
    }

    private static func minutesText(_ minutes: Double) -> String {
        let m = Int(minutes)
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
    }

    private var detail: String {
        switch decision {
        case .open(_, .activity(let endsAt)): return "Scheduled activity until \(endsAt)"
        case .open(_, .temporaryUnlock): return "Unlocked with a code for 5 minutes"
        case .open(let r, .bonus(let until)):
            let end = "Bonus from your parent until \(until.formatted(date: .omitted, time: .shortened))."
            guard let r else { return end }
            return r < 1 ? "\(end) Then today's time is used up."
                         : "\(end) Then \(Self.minutesText(r)) of today's time left."
        case .open: return "Phone and Messages always work."
        case .shield(.clockChanged): return "Turn on Settings \u{2192} General \u{2192} Date & Time \u{2192} Set Automatically. Phone and Messages still work."
        case .shield(.agentError): return "Screen Time monitoring couldn't start. Ask your parent to check the app. Phone and Messages still work."
        case .shield(.downtime(let until)): return "Until \(until). Phone and Messages still work."
        case .shield(.deviceCapReached): return "This iPhone's daily limit is used up. Phone and Messages still work."
        case .shield: return "Today's screen time is used up. Phone and Messages still work."
        case .none: return ""
        }
    }

    /// Opening the app fires both `.task` and the scene-phase change (and the phase can
    /// flicker); one refresh is enough. Manual refreshes always run.
    private func autoRefresh() async {
        if refreshing { return }
        if let lastSync, Date().timeIntervalSince(lastSync) < 3 { return }
        await refresh()
    }

    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
        let started = Date()
        decision = await Engine.make().onForeground()
        DebugLog.write("app refresh → \(String(describing: decision))")
        lastSync = Date()
        let took = Date().timeIntervalSince(started)
        if took > 3 { DebugLog.write(String(format: "app refresh took %.1fs", took)) }
    }

    private func confirmTimeZone() async {
        let ok = await Engine.make().verifyParentCode(tzCode)
        tzCode = ""
        if ok {
            AppGroup.write(TimeZone.current.identifier, to: AppGroup.homeTimeZoneURL)
            homeTZ = AppGroup.homeTimeZone
            tzMessage = "NesTimer now uses local time."
            await refresh()
        } else {
            tzMessage = "That code didn't work."
        }
    }

    private func submit() async {
        let ok = await Engine.make().submitCode(code)
        code = ""
        codeFocused = false
        codeMessage = ok ? "Unlocked for 5 minutes." : "That code didn't work, or it was already used. A new code comes every 5 minutes."
        await refresh()
    }
}
