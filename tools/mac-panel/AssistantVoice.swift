// SPDX-License-Identifier: GPL-3.0-or-later

// Talking with the assistant: OpenAI's live voice (GPT-Live), through the same Codex as the
// assistant's tasks (`thread/realtime`, an interface Codex calls experimental). It hears the user
// and speaks to them; what is to be done on the device it hands over as text ("delegation"), and
// Assistant.swift does it.
//
// The sound goes over WebRTC, which macOS has in its web views: a small one with a page of our own
// holds the connection, the microphone and the speaker. It loads nothing from anywhere; the only
// address it talks to is the one in OpenAI's answer to its offer.

import AppKit
import WebKit

@MainActor
final class AssistantVoice: NSObject, WKScriptMessageHandler, WKUIDelegate {
    enum Event {
        case connected
        case heard(String)               // what the user says, so far
        case said(String, new: Bool)     // what the voice says, so far; `new`: it begins
        case task(String)                // something to do on the device
        case level(Double)               // of the microphone, 0 to 1
        case ended(String?, AssistantError.Fix?)  // over; why, where it failed, and what to do
    }

    /// A sound file in place of the microphone, for tests (ControlService's `talk`).
    static var testSound: String?

    private var web: WKWebView?
    private var thread: String?
    private let tell: (Event) -> Void
    private var over = false
    private var turns = Set<String>()    // the user's turns that gave a task: one can be handed over twice
    private var heard = "", said = ""

    /// The view must be in a window for the web view to run: a point of it, in `host`.
    init(in host: NSView, tell: @escaping (Event) -> Void) {
        self.tell = tell
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(Relay(self), name: "voice")
        // A test's sound file stands in for the microphone, which is not asked for. WebKit then hides
        // the Mac's addresses from the page, and it would not connect: not hidden, for the test.
        let hidden = NSSelectorFromString("_setICECandidateFilteringEnabled:")
        if Self.testSound != nil, configuration.preferences.responds(to: hidden) {
            typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(configuration.preferences.method(for: hidden), to: Set.self)(configuration.preferences, hidden, false)
        }
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        web.uiDelegate = self
        web.alphaValue = 0.01
        web.setAccessibilityElement(false)
        host.addSubview(web)
        self.web = web
        // (A page is given the microphone only on a secure address; this one is never fetched.)
        web.loadHTMLString(Self.page, baseURL: URL(string: "https://assistant.carryseed.invalid/"))
    }

    // The content controller keeps its handlers: this one does not keep the voice.
    private final class Relay: NSObject, WKScriptMessageHandler {
        weak var to: AssistantVoice?
        init(_ to: AssistantVoice) { self.to = to }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            to?.userContentController(controller, didReceive: message)
        }
    }

    /// The page's own request, and no other's: macOS asks the user for Carryseed itself.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(type == .microphone && origin.host == "assistant.carryseed.invalid" ? .grant : .deny)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !over, let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        switch kind {
        case "loaded":
            let file = Self.testSound.flatMap { FileManager.default.contents(atPath: $0) }
            run("start(\(file.map { "\"\($0.base64EncodedString())\"" } ?? "null"))")
        case "offer":
            guard let sdp = body["sdp"] as? String else { return }
            connect(sdp)
        case "connected": tell(.connected)
        case "level": tell(.level(body["level"] as? Double ?? 0))
        case "failed": end(body["why"] as? String ?? "The voice connection failed.", body["fix"] as? String == "microphone" ? .microphone : nil)
        case "event":
            guard let text = body["event"] as? String,
                  let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
            took(event)
        default: break
        }
    }

    private func took(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "turn.created", "turn.delta", "turn.done":
            // The words of each side as they come: a turn is one side's.
            if let turn = event["turn"] as? [String: Any] {
                let words = (turn["transcript"] as? String ?? "").trimmingCharacters(in: .whitespaces), id = turn["id"] as? String
                if turn["role"] as? String == "user" { heard = words; hearing = id; tell(.heard(words)) }
                else { let new = saying != id; said = words; saying = id; tell(.said(words, new: new)) }
            } else if let id = event["turn_id"] as? String, let more = event["delta"] as? String {
                if id == hearing { heard += more; tell(.heard(heard)) } else if id == saying { said += more; tell(.said(said, new: false)) }
            }
        case "delegation.created":
            guard let item = event["item"] as? [String: Any] else { return }
            if let turn = item["user_bidi_turn_id"] as? String, !turns.insert(turn).inserted { return }
            let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
            if !text.isEmpty { tell(.task(text)) }
        case "error":
            end(CodexServer.voiceWords((event["error"] as? [String: Any])?["message"] as? String))
        default: break
        }
    }
    private var hearing: String?, saying: String?

    private static let prompt = """
    You are the voice of the assistant in Carryseed, a Mac app that runs a device's system (iOS, iPadOS and others) in a window. The user talks to you; another model sees the device's screen and does the work there.
    - When the user asks for anything on the device, or about what is on it, hand it over at once, with everything they said that matters, in their words. Do not ask back unless you truly cannot tell what they want.
    - A change of mind or a correction while the work goes on is handed over too, as they said it.
    - When they want it stopped (stop, cancel, never mind, 停, 停下, 取消), hand over exactly: STOP
    - Never say that something is done, or what the screen shows, until you are told the result. When you are, say it in one short sentence.
    - Speak the user's language, briefly and naturally. No lists, no filler. Stay silent when they are not talking to you.
    """

    private func connect(_ offer: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (thread, answer) = try CodexServer.shared.startVoice(offer: offer, prompt: Self.prompt) { [weak self] why in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.end(why) } }
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard !self.over else { CodexServer.shared.stopVoice(thread); return }
                        self.thread = thread
                        guard let quoted = (try? JSONSerialization.data(withJSONObject: [answer])).map({ String(decoding: $0, as: UTF8.self) }) else { return }
                        self.run("answer(\(quoted)[0])")
                    }
                }
            } catch {
                let why = (error as? AssistantError)?.message ?? error.localizedDescription
                DispatchQueue.main.async { MainActor.assumeIsolated { self.end(why) } }
            }
        }
    }

    /// How a task went, for the voice to say.
    func report(_ text: String) {
        guard let thread, !over else { return }
        CodexServer.shared.tellVoice(thread, text)
    }

    func stop() { end(nil) }

    private func end(_ why: String?, _ fix: AssistantError.Fix? = nil) {
        guard !over else { return }
        over = true
        run("stop()")
        if let thread { CodexServer.shared.stopVoice(thread) }
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "voice")
        web?.removeFromSuperview()
        web = nil
        tell(.ended(why, fix))
    }

    private func run(_ script: String) { web?.evaluateJavaScript(script, completionHandler: nil) }

    private static let page = """
    <!doctype html><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; media-src blob: mediastream:">
    <script>
    const tell = (kind, more) => webkit.messageHandlers.voice.postMessage({kind, ...more});
    let link, sound, taken, meter, joined = false;
    async function start(file) {
      try {
        sound = new AudioContext();
        await sound.resume();
        let stream;
        const mic = file ? null : await navigator.mediaDevices.getUserMedia({audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true}});
        if (file) {
          const bytes = Uint8Array.from(atob(file), c => c.charCodeAt(0));
          const source = sound.createBufferSource(), out = sound.createMediaStreamDestination();
          source.buffer = await sound.decodeAudioData(bytes.buffer);
          source.connect(out);
          stream = out.stream;
          window.speak = () => source.start();
        } else {
          stream = mic;
        }
        taken = stream;
        const look = sound.createAnalyser(), samples = new Float32Array(look.fftSize);
        sound.createMediaStreamSource(stream).connect(look);
        meter = setInterval(() => {
          look.getFloatTimeDomainData(samples);
          let sum = 0;
          for (const s of samples) sum += s * s;
          tell('level', {level: Math.min(1, Math.sqrt(sum / samples.length) * 8)});
        }, 100);
        link = new RTCPeerConnection();
        link.addTrack(stream.getAudioTracks()[0], stream);
        link.ontrack = e => { const a = new Audio(); a.srcObject = e.streams[0]; a.play(); window.voice = a; };
        link.onconnectionstatechange = () => {
          if (link.connectionState === 'connected') { joined = true; tell('connected'); if (window.speak) setTimeout(window.speak, 500); }
          if (link.connectionState === 'failed') tell('failed', {why: 'The voice connection was lost. Turn the microphone on again, or type.'});
        };
        const events = link.createDataChannel('oai-events');
        events.onmessage = e => tell('event', {event: String(e.data)});
        await link.setLocalDescription(await link.createOffer());
        await new Promise(done => {
          if (link.iceGatheringState === 'complete') return done();
          link.onicegatheringstatechange = () => { if (link.iceGatheringState === 'complete') done(); };
          setTimeout(done, 1500);
        });
        tell('offer', {sdp: link.localDescription.sdp});
      } catch (e) {
        tell('failed', {fix: e.name === 'NotAllowedError' ? 'microphone' : '', why: e.name === 'NotAllowedError'
          ? 'Carryseed may not use the microphone. Allow it in System Settings > Privacy & Security > Microphone. Typing works without it.'
          : e.name === 'NotFoundError' ? 'This Mac has no microphone. Typing works without one.' : 'The microphone could not be opened (' + e.message + ').'});
      }
    }
    async function answer(sdp) {
      try {
        await link.setRemoteDescription({type: 'answer', sdp});
      } catch (e) { tell('failed', {why: 'The voice connection was refused. Typing still works.'}); return; }
      // (A network that lets no such connection through says nothing at all.)
      setTimeout(() => {
        if (!joined && link.connectionState !== 'closed') tell('failed', {why: 'The voice could not connect: this network, a VPN or a firewall may block it. Typing still works.'});
      }, 15000);
    }
    function stop() {
      clearInterval(meter);
      if (taken) taken.getTracks().forEach(t => t.stop());
      if (link) link.close();
      if (sound) sound.close();
    }
    tell('loaded');
    </script>
    """
}
