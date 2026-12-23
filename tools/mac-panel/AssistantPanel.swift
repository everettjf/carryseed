// SPDX-License-Identifier: GPL-3.0-or-later

// What the user sees of the assistant (Assistant.swift): a small window beside the device's, where
// they say what to do, aloud (AssistantVoice.swift) or typed, see each step, change their mind, and
// stop it. The first time it says what it sends, and to
// whom, and nothing is sent, nor Codex started, before they agree.

import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class AssistantModel: ObservableObject {
    static let consentKey = "AssistantConsent"
    /// Settings turned the assistant on or off.
    static let consentChanged = Notification.Name("dev.carryseed.assistant.consent")
    static var consented: Bool { UserDefaults.standard.bool(forKey: consentKey) }

    enum Phase: Equatable {
        case consent, checking, missing, signedOut, signingIn, ready
        case failed(String)
    }

    struct Entry: Identifiable {
        enum Kind { case task, step, answer, problem, note, voice }
        let id: Int
        let kind: Kind
        var text: String
        var fix: AssistantError.Fix?
        let at = ProcessInfo.processInfo.systemUptime
    }

    @Published var phase: Phase
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    /// iOS runs on the device, so there is something to work with.
    @Published var deviceUp = false
    @Published var draft = ""
    /// The plan's allowance; where it is used up, OpenAI takes the account's credits, and the
    /// assistant spends none of those before the user has said so (`useCredits`).
    @Published private(set) var allowance = CodexServer.Allowance.left
    static let creditsKey = "AssistantCreditsUntil"
    /// The last task's record, where records are on (AssistantRecord.swift).
    @Published private(set) var record: URL?
    /// The page to sign in on, while that is waited for.
    @Published private(set) var signInPage: URL?

    enum Voice: Equatable { case off, connecting, on }
    @Published private(set) var voice = Voice.off
    @Published private(set) var level = 0.0     // of the microphone
    @Published private(set) var hearing = ""    // what the user is saying
    /// Where the voice's web view can be (AssistantPanel gives it its window).
    weak var place: NSView?
    private var talk: AssistantVoice?
    private var lastSound = ProcessInfo.processInfo.systemUptime
    private var quiet: Timer?
    private var spoken: Int?                    // the entry of what the voice is saying

    let name: String
    let family: String
    let system: String
    private let runner: AssistantRunner
    private var count = 0
    private var warming = false
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init(device: String, name: String, family: String, system: String) {
        self.name = name
        self.family = family
        self.system = system
        runner = AssistantRunner(device: device, family: family)
        phase = Self.consented ? .checking : .consent
        observer = NotificationCenter.default.addObserver(forName: Self.consentChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Self.consented { if self.phase == .consent { self.check() } } else { self.stop(); self.endVoice(); self.phase = .consent }
            }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    var examples: [String] {
        switch family {
        case "tv": return ["Open Photos", "Turn on Dark Mode", "Which tvOS version is this?"]
        case "home": return ["Set a timer for 5 minutes", "Open Safari and go to example.com", "Turn on Dark Mode"]
        case "watch": return ["Set a timer for 5 minutes", "Which watchOS version is this?"]
        default: return ["Turn on Dark Mode", "Set an alarm for 7:30", "Make a note of what 86 × 57 is"]
        }
    }

    /// CARRYSEED_ASSISTANT_DEMO=NAME: a state to look at while designing, with no Codex behind it
    /// ("open": the window as it is, opened with the device's).
    func demo(_ name: String) {
        phase = name == "consent" ? .consent : name == "signin" ? .signedOut : .ready
        deviceUp = true
        switch name {
        case "listening": voice = .on; level = 0.6; hearing = "Turn on Dark Mode, then set an"
        case "working":
            voice = .on; running = true; level = 0.3
            add(.task, "Turn on Dark Mode, then set an alarm for 7:30"); add(.voice, "Sure, on it.")
            add(.step, "Open Settings"); add(.step, "Tap \u{201C}Appearance\u{201D}"); add(.step, "Tap \u{201C}Dark\u{201D}")
        case "done":
            voice = .on; level = 0.3
            add(.task, "Turn on Dark Mode, then set an alarm for 7:30"); add(.voice, "Sure, on it.")
            for step in ["Open Settings", "Tap \u{201C}Appearance\u{201D}", "Tap \u{201C}Dark\u{201D}", "Open Clock", "Tap \u{201C}Alarms\u{201D}", "Tap \u{201C}+\u{201D}", "Type \u{201C}7:30\u{201D}"] { add(.step, step) }
            add(.voice, "Dark Mode is on, and your alarm is set for 7:30.")
        default: break
        }
    }

    private func add(_ kind: Entry.Kind, _ text: String, fix: AssistantError.Fix? = nil) {
        count += 1
        entries.append(Entry(id: count, kind: kind, text: text, fix: fix))
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
    }

    /// The panel was opened, or something was settled: finds out where things stand.
    func check() {
        guard Self.consented else { phase = .consent; return }
        ControlService.shared.warmUp()
        guard phase != .ready, phase != .signingIn, !running else {
            if allowance != .left { readAllowance() }  // (it may be there again)
            warm()
            return
        }
        phase = .checking
        DispatchQueue.global(qos: .userInitiated).async {
            let account = CodexServer.shared.account()
            var allowance = CodexServer.Allowance.left
            if case .signedIn = account { allowance = CodexServer.shared.allowance() }
            DispatchQueue.main.async {
                self.allowance = allowance
                switch account {
                case .missing: self.phase = .missing
                case .signedOut: self.phase = .signedOut
                case .failed(let why): self.phase = .failed(why)
                case .signedIn: self.phase = .ready; self.warm()
                }
            }
        }
    }

    func agree() {
        UserDefaults.standard.set(true, forKey: Self.consentKey)
        shareSignIn()
    }

    /// The Codex command's and the ChatGPT app's sign-in is the assistant's too.
    func shareSignIn() {
        UserDefaults.standard.set(true, forKey: CodexServer.shareKey)
        CodexServer.lookAgain()
        phase = .checking
        check()
    }

    /// The next task would be paid with credits, and the user has not agreed to that.
    var asksForCredits: Bool {
        guard case .used(let until, true) = allowance else { return false }
        if let until, until <= Date() { return false }
        return UserDefaults.standard.double(forKey: Self.creditsKey) < Date().timeIntervalSince1970
    }

    /// The user agrees, until the plan's allowance is there again (a day, where that is not known).
    func useCredits() {
        guard case .used(let until, _) = allowance else { return }
        UserDefaults.standard.set((until ?? Date().addingTimeInterval(86400)).timeIntervalSince1970, forKey: Self.creditsKey)
        objectWillChange.send()
        warm()
    }

    private func readAllowance() {
        DispatchQueue.global(qos: .utility).async {
            let allowance = CodexServer.shared.allowance()
            DispatchQueue.main.async { if self.allowance != allowance { self.allowance = allowance } }
        }
    }

    /// The model's thread is made ready while the user still types. It is shown nothing yet.
    private func warm() {
        guard phase == .ready, deviceUp, !warming, !running, !asksForCredits else { return }
        warming = true
        let runner = runner
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? runner.warmUp()
            DispatchQueue.main.async { self.warming = false }
        }
    }

    func deviceChanged(up: Bool) {
        guard deviceUp != up else { return }
        deviceUp = up
        if !up { stop(); endVoice() }
    }

    func signIn() {
        phase = .signingIn
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let page = try CodexServer.shared.signIn { problem in
                    DispatchQueue.main.async {
                        guard self.phase == .signingIn else { return }
                        self.signInPage = nil
                        self.phase = problem.map { .failed($0) } ?? .checking
                        if problem == nil { self.check() }
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                DispatchQueue.main.async {
                    guard self.phase == .signingIn else { CodexServer.shared.cancelSignInSoon(); return }
                    self.signInPage = page
                    NSWorkspace.shared.open(page)
                }
            } catch {
                DispatchQueue.main.async { self.phase = .failed((error as? AssistantError)?.message ?? error.localizedDescription) }
            }
        }
    }

    func cancelSignIn() {
        phase = .signedOut
        signInPage = nil
        CodexServer.shared.cancelSignInSoon()
    }

    func send() {
        let task = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, phase == .ready, deviceUp, !asksForCredits || Self.isStop(task) else { return }
        draft = ""
        asked(task)
    }

    /// Words that end a task by themselves, whichever way they came.
    private static func isStop(_ text: String) -> Bool {
        let plain = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(CharacterSet(charactersIn: "\u{3002}\u{FF0C}\u{FF01}")))
        return ["stop", "stop it", "cancel", "never mind", "停", "停下", "停止", "停一下", "取消", "算了", "別做了", "别做了", "やめて", "止めて", "그만"].contains(plain)
    }

    /// A task, or while one runs, a change to it.
    private func asked(_ text: String) {
        if Self.isStop(text) {
            if running { add(.task, text); stop() }
            return
        }
        guard running else { run(text); return }
        guard !stopping else { return }
        add(.task, text)
        runner.steer(text)
    }

    // MARK: Voice

    func toggleVoice() { if voice == .off { startVoice() } else { endVoice() } }

    private func startVoice() {
        guard phase == .ready, deviceUp, voice == .off, !asksForCredits, let place else { return }
        // macOS does not ask twice: where the user said no, its settings are the only way.
        if AssistantVoice.testSound == nil, [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio)) {
            add(.problem, "Carryseed may not use the microphone. Allow it in System Settings, then click the microphone again. Typing works without it.", fix: .microphone)
            return
        }
        voice = .connecting
        hearing = ""
        lastSound = ProcessInfo.processInfo.systemUptime
        talk = AssistantVoice(in: place) { [weak self] in self?.voiced($0) }
        quiet = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Listening counts against the user's plan: a minute with nobody talking ends it.
                guard let self, self.voice == .on, !self.running else { return }
                if ProcessInfo.processInfo.systemUptime - self.lastSound > 60 {
                    self.add(.note, "Nobody spoke for a minute: the microphone is off")
                    self.endVoice()
                }
            }
        }
    }

    func endVoice() { talk?.stop() }

    /// Tests: what was said and done since `since`, with the seconds from it.
    func record(since: Double) -> [[String: Any]] {
        entries.filter { $0.at >= since }.map { ["at": (($0.at - since) * 100).rounded() / 100, "kind": "\($0.kind)", "text": $0.text] }
    }

    private func voiced(_ event: AssistantVoice.Event) {
        switch event {
        case .connected: voice = .on
        case .level(let value): level = value
        case .heard(let words):
            lastSound = ProcessInfo.processInfo.systemUptime
            hearing = words
            spoken = nil
            // (Not left to the round trip of a handover.)
            if running, !stopping, Self.isStop(words) { add(.task, words); hearing = ""; stop() }
        case .said(let words, let new):
            if new { spoken = nil }
            lastSound = ProcessInfo.processInfo.systemUptime
            guard !words.isEmpty else { return }
            if let spoken, let at = entries.firstIndex(where: { $0.id == spoken }) { entries[at].text = words }
            else { add(.voice, words); spoken = count }
        case .task(let text):
            lastSound = ProcessInfo.processInfo.systemUptime
            hearing = ""
            if text.uppercased() == "STOP" { stop() } else { asked(text) }
        case .ended(let why, let fix):
            talk = nil
            voice = .off
            level = 0
            hearing = ""
            quiet?.invalidate()
            quiet = nil
            if let why { add(.problem, why, fix: fix); readAllowance() }
        }
    }

    /// `done`: for tests (ControlService's `ask`).
    func run(_ task: String, done: ((AssistantRunner.Event, AssistantRunner.Stats) -> Void)? = nil) {
        guard !running else { return }
        guard !asksForCredits else {
            done?(.problem("The plan\u{2019}s allowance is used up, and the user has not agreed to use credits.", nil), AssistantRunner.Stats())
            return
        }
        running = true
        record = nil
        stopping = false
        add(.task, task)
        let runner = runner
        Thread.detachNewThread {
            Thread.current.name = "mac-panel.assistant"
            var last = AssistantRunner.Event.stopped
            runner.run(task) { event in
                last = event
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch event {
                        case .step(let text): self.add(.step, text)
                        case .answer(let text):
                            self.add(.answer, text)
                            self.lastSound = ProcessInfo.processInfo.systemUptime
                            self.talk?.report(text)
                        case .note(let text): self.add(.note, text)
                        case .problem(let text, let fix):
                            self.lastTask = task
                            self.add(.problem, text, fix: fix)
                            self.talk?.report(text)
                            if text == CodexServer.signedOutWords { self.phase = .signedOut }
                        case .stopped: self.add(.note, "Stopped")
                        }
                    }
                }
            }
            let stats = runner.stats, how = last, record = runner.recorded
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.running = false
                    self.record = record
                    self.stopping = false
                    self.readAllowance()
                    if case .problem = how {} else { self.warm() }
                    done?(how, stats)
                }
            }
        }
    }

    private var lastTask: String?

    /// The button under a problem.
    func fix(_ entry: Entry) {
        switch entry.fix {
        case .again: if let lastTask, !running { run(lastTask) }
        case .microphone: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        case nil: break
        }
    }

    func stop() {
        guard running, !stopping else { return }
        stopping = true
        runner.stop()
    }

    func startOver() {
        guard !running else { return }
        entries = []
        record = nil
        runner.startOver()
        warm()
    }
}

// MARK: Views

private struct AssistantView: View {
    @ObservedObject var model: AssistantModel
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .ready: conversation
            default: ScrollView { setup.padding(16).frame(maxWidth: .infinity, alignment: .leading) }
            }
        }
        .frame(minWidth: 260, minHeight: 320)
        .onAppear { typing = true }
        .onChange(of: model.phase) { typing = true }
    }

    // The first time, and whenever something is missing.
    @ViewBuilder private var setup: some View {
        switch model.phase {
        case .consent:
            VStack(alignment: .leading, spacing: 12) {
                heading("Say it, and it is done", "Tell the assistant what you want on \(model.name). It looks at the screen, taps and types, and you see every step.")
                fact("arrow.up.forward.app", "While a task runs, what is on this device\u{2019}s screen and what you ask go to OpenAI. So does your voice while the microphone is on.")
                fact("person.crop.circle", CodexServer.macHasSignIn
                    ? "No sign-in needed: it uses the ChatGPT sign-in of Codex and the ChatGPT app on this Mac, and your plan\u{2019}s allowance. Carryseed does not read it."
                    : "It needs ChatGPT, and uses your plan\u{2019}s allowance. Sign in to the ChatGPT app or Codex on this Mac first, or in the next step.")
                fact("hand.raised", "It can get things wrong. You are asked before what looks like paying, sending or deleting. Stop ends a task at once. Passwords and Wallet are kept from it.")
                fact("testtube.2", "It is a beta, and off until you continue. Turn it off again in Settings > Agents.")
                Button("Continue") { model.agree() }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        case .checking:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for Codex\u{2026}").foregroundStyle(.secondary) }
        case .missing:
            VStack(alignment: .leading, spacing: 12) {
                heading("Codex is needed", "The assistant works through OpenAI\u{2019}s Codex. The ChatGPT app for the Mac has it; so has the Codex command.")
                HStack {
                    Link("Get the ChatGPT App", destination: URL(string: "https://chatgpt.com/download")!).buttonStyle(.borderedProminent)
                    Button("Check Again") { model.check() }
                }
                Text("Or in Terminal: brew install --cask codex").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        case .signedOut:
            VStack(alignment: .leading, spacing: 12) {
                if CodexServer.macHasSignIn && CodexServer.signIn == .none {
                    heading("Use this Mac\u{2019}s sign-in", "Codex or the ChatGPT app is signed in on this Mac. The assistant can use that sign-in. Carryseed does not read it, and takes nothing else of theirs, such as plugins.")
                    Button("Use It") { model.shareSignIn() }.buttonStyle(.borderedProminent)
                    Button("Sign In Separately\u{2026}") { model.signIn() }
                } else {
                    heading("Sign in to ChatGPT", "Sign in to the ChatGPT app or Codex on this Mac, then check again. Or sign in for the assistant alone: your browser opens OpenAI\u{2019}s page, and Carryseed does not see your password.")
                    Button("Check Again") { model.shareSignIn() }.buttonStyle(.borderedProminent)
                    Button("Sign In in Browser\u{2026}") { model.signIn() }
                }
            }
        case .signingIn:
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Finish signing in in your browser.") }
                HStack {
                    if let page = model.signInPage { Button("Open the Page Again") { NSWorkspace.shared.open(page) } }
                    Button("Cancel") { model.cancelSignIn() }
                }
            }
        case .failed(let why):
            VStack(alignment: .leading, spacing: 12) {
                heading("That did not work", why)
                Button("Try Again") { model.check() }.buttonStyle(.borderedProminent)
            }
        case .ready: EmptyView()
        }
    }

    private func heading(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fact(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 18).accessibilityHidden(true)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if model.entries.isEmpty { welcome }
                        ForEach(model.entries) { row($0).id($0.id) }
                        if !model.hearing.isEmpty { Text(model.hearing).font(.title3).foregroundStyle(.secondary).padding(.top, 8) }
                        if model.running { ProgressView().controlSize(.mini) }
                        if let record = model.record {
                            Button("Show Record") { NSWorkspace.shared.open(record) }.controlSize(.small)
                                .help("Each step of this task, with the screen before it")
                        }
                        Color.clear.frame(height: 1).id(-1)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.entries.count) { scroller.scrollTo(-1, anchor: .bottom) }
                .onChange(of: model.allowance) { scroller.scrollTo(-1, anchor: .bottom) }
                .onChange(of: model.hearing) { scroller.scrollTo(-1, anchor: .bottom) }
                .onChange(of: model.record) { scroller.scrollTo(-1, anchor: .bottom) }
                .onChange(of: model.running) { scroller.scrollTo(-1, anchor: .bottom) }
            }
            Divider()
            if case .used(let until, let credits) = model.allowance { usedUp(until, credits) }
            input
        }
    }

    /// The plan's allowance is used up: what that means, before anything is spent.
    private func usedUp(_ until: Date?, _ credits: Bool) -> some View {
        let when = until.map { " until \($0.formatted(.dateTime.weekday().month().day().hour().minute()))" } ?? " for now"
        return VStack(alignment: .leading, spacing: 6) {
            Text("Your ChatGPT plan\u{2019}s Codex allowance is used up\(when).").fixedSize(horizontal: false, vertical: true)
            if model.asksForCredits {
                Text("Going on takes credits from your OpenAI account.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Use Credits") { model.useCredits() }
            } else if credits {
                Text("The assistant uses your credits.").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.top, 10)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.deviceUp ? "What should be done on \(model.name)?" : "Start \(model.system) first.").foregroundStyle(.secondary)
            if model.deviceUp {
                ForEach(model.examples, id: \.self) { example in
                    Button { model.draft = example; model.send() } label: {
                        Text(example).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: AssistantModel.Entry) -> some View {
        switch entry.kind {
        case .task:
            Text(entry.text).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 8)
                .accessibilityLabel("You: \(entry.text)")
        case .step:
            Text(entry.text).font(.callout).foregroundStyle(.secondary).lineLimit(2)
        case .answer:
            Text(entry.text).textSelection(.enabled).padding(.top, 2)
        case .problem:
            VStack(alignment: .leading, spacing: 6) {
                Label(entry.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                // (Only under the last one: an older one is behind the user.)
                if let fix = entry.fix, entry.id == model.entries.last?.id, !model.running {
                    Button(fix == .again ? "Try Again" : "Open System Settings") { model.fix(entry) }.controlSize(.small)
                }
            }
        case .voice:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "speaker.wave.2").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(entry.text).textSelection(.enabled)
            }.accessibilityElement(children: .combine).accessibilityLabel("Assistant said: \(entry.text)")
        case .note:
            Text(entry.text).font(.callout).italic().foregroundStyle(.secondary)
        }
    }

    // The microphone first; typing beside it.
    private var input: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button { model.running ? model.stop() : model.toggleVoice() } label: {
                    ZStack {
                        Circle().fill((model.running ? Color.red : Color.accentColor).opacity(model.voice == .on || model.running ? 0.25 : 0.14))
                        if model.voice == .connecting && !model.running { ProgressView().controlSize(.small) }
                        else { Image(systemName: model.running ? "stop.fill" : "mic.fill").font(.title2).foregroundStyle(model.running ? Color.red : Color.accentColor) }
                    }
                    .frame(width: 52, height: 52)
                    .overlay(Circle().stroke(Color.accentColor, lineWidth: 2).scaleEffect(1 + 0.25 * model.level).opacity(model.voice == .on ? 0.7 : 0))
                    .animation(.easeOut(duration: 0.12), value: model.level)
                }
                .buttonStyle(.plain).disabled(!model.deviceUp || model.stopping || model.asksForCredits && !model.running)
                .help(model.running ? "Stop" : model.voice == .off ? "Start talking" : "Turn the microphone off")
                .accessibilityLabel(model.running ? "Stop" : model.voice == .off ? "Start talking" : "Turn the microphone off")
                VStack(alignment: .leading, spacing: 2) {
                    Text(status).font(.callout)
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if model.running && model.voice == .on {
                    Button { model.endVoice() } label: { Image(systemName: "mic.slash") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Turn the microphone off").accessibilityLabel("Turn the microphone off")
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(model.running ? "Change it" : "Or type", text: $model.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...5).focused($typing)
                    .onSubmit { model.send(); typing = true }
                    .disabled(!model.deviceUp || model.asksForCredits && !model.running)
                    .accessibilityLabel("What to do on \(model.name)")
                if !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button { model.send() } label: { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                        .buttonStyle(.plain).foregroundStyle(.tint).help("Send").accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(12)
    }

    private var status: String {
        if !model.deviceUp { return "\(model.name) is not running" }
        if model.stopping { return "Stopping\u{2026}" }
        switch (model.running, model.voice) {
        case (true, .on): return "Working, still listening"
        case (true, _): return "Working"
        case (false, .on): return "Listening"
        case (false, .connecting): return "Connecting\u{2026}"
        case (false, .off): return "Start talking"
        }
    }

    private var hint: String {
        if !model.deviceUp { return "Start \(model.system) first" }
        if model.running { return model.voice == .on ? "Say a change, or \u{201C}stop\u{201D}" : "Type a change below" }
        return model.voice == .on ? "Say what to do" : "Your voice goes to OpenAI while it is on"
    }
}

// MARK: The window

/// Beside the device's window, and moved with it.
@MainActor
final class AssistantPanel: NSObject, NSWindowDelegate {
    let model: AssistantModel
    private let panel: NSPanel
    private weak var parent: NSWindow?
    private var resized: NSObjectProtocol?

    init(model: AssistantModel, parent: NSWindow) {
        self.model = model
        self.parent = parent
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 480),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        super.init()
        panel.title = "Assistant (Beta)"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.contentMinSize = NSSize(width: 260, height: 320)
        panel.contentView = NSHostingView(rootView: AssistantView(model: model))
        panel.delegate = self
        model.place = panel.contentView
        // The device's window grows when a Duo unfolds or a device turns: the panel then goes
        // beside it again, where it would cover the screen.
        resized = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let parent = self.parent, self.panel.isVisible, self.panel.frame.intersects(parent.frame) else { return }
                self.place(beside: parent)
            }
        }
        let bar = NSTitlebarAccessoryViewController()
        let over = NSButton(image: NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New Conversation") ?? NSImage(),
                            target: self, action: #selector(startOver))
        over.isBordered = false
        over.toolTip = "New conversation"
        over.setAccessibilityLabel("New Conversation")
        over.setFrameSize(NSSize(width: 26, height: 18))
        bar.view = over
        bar.layoutAttribute = .trailing
        panel.addTitlebarAccessoryViewController(bar)
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() { if panel.isVisible { close() } else { open() } }

    func open() {
        guard let parent else { return }
        if !panel.isVisible {
            place(beside: parent)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.makeKeyAndOrderFront(nil)
        if let demo = ProcessInfo.processInfo.environment["CARRYSEED_ASSISTANT_DEMO"], demo != "open" { model.demo(demo) } else { model.check() }
    }

    func close() {
        model.endVoice()
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        parent?.makeKey()
    }

    /// At the right of the device, else at its left; over it where neither has room.
    private func place(beside parent: NSWindow) {
        let device = parent.frame, size = panel.frame.size
        let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? device
        var x = device.maxX + 8
        if x + size.width > screen.maxX { x = device.minX - 8 - size.width }
        if x < screen.minX { x = screen.maxX - size.width - 8 }
        let y = min(max(device.maxY - size.height, screen.minY), screen.maxY - size.height)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    @objc private func startOver() { model.startOver() }

    isolated deinit { if let resized { NotificationCenter.default.removeObserver(resized) } }

    // Its close button: a task goes on, with its Stop on the device's window.
    func windowWillClose(_ notification: Notification) {
        model.endVoice()
        parent?.removeChildWindow(panel)
    }
}
