// SPDX-License-Identifier: GPL-3.0-or-later

// The other end of the assistant's voice, for faults.py: takes the app's WebRTC offer (a JSON line
// {"sdp", "heard"}), answers it, listens, and once sound has come and gone hands over "heard" as a
// task, the way OpenAI's service does. It prints JSON lines: the answer, and what it noticed.

import AppKit
import WebKit

final class Peer: NSObject, WKScriptMessageHandler {
    var web: WKWebView!
    let asked: [String: Any]
    init(_ asked: [String: Any]) {
        self.asked = asked
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(self, name: "peer")
        let hidden = NSSelectorFromString("_setICECandidateFilteringEnabled:")
        if configuration.preferences.responds(to: hidden) {
            typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(configuration.preferences.method(for: hidden), to: Set.self)(configuration.preferences, hidden, false)
        }
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        web.loadHTMLString(Self.page, baseURL: URL(string: "https://peer.carryseed.invalid/"))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "loaded" {
            let data = try! JSONSerialization.data(withJSONObject: asked)
            web.evaluateJavaScript("start(\(String(decoding: data, as: UTF8.self)))", completionHandler: nil)
            return
        }
        print(message.body as? String ?? "{}")
        fflush(stdout)
    }

    static let page = """
    <!doctype html><meta charset="utf-8"><script>
    const tell = m => webkit.messageHandlers.peer.postMessage(JSON.stringify(m));
    let channel, loud = 0, last = 0, over = false;
    async function start(asked) {
      const link = new RTCPeerConnection(), sound = new AudioContext();
      await sound.resume();
      const out = sound.createMediaStreamDestination();
      out.stream.getTracks().forEach(t => link.addTrack(t, out.stream));
      link.onconnectionstatechange = () => tell({state: link.connectionState});
      link.ondatachannel = e => { channel = e.channel; };
      link.ontrack = e => {
        const a = new Audio(); a.srcObject = e.streams[0]; a.muted = true; a.play();
        const look = sound.createAnalyser(), samples = new Float32Array(look.fftSize);
        sound.createMediaStreamSource(e.streams[0]).connect(look);
        setInterval(() => {
          look.getFloatTimeDomainData(samples);
          let sum = 0; for (const s of samples) sum += s * s;
          const now = performance.now();
          if (Math.sqrt(sum / samples.length) > 0.01) { loud++; last = now; }
          if (loud > 0 && now - last > 700 && !over && channel) {
            over = true; tell({sound: loud});
            const send = m => channel.send(JSON.stringify(m));
            send({type: 'turn.created', turn: {id: 'u1', role: 'user', transcript: asked.heard}});
            send({type: 'delegation.created', item: {user_bidi_turn_id: 'u1', content: [{text: asked.heard}]}});
            send({type: 'turn.created', turn: {id: 'a1', role: 'assistant', transcript: 'On it.'}});
          }
        }, 50);
      };
      await link.setRemoteDescription({type: 'offer', sdp: asked.sdp});
      await link.setLocalDescription(await link.createAnswer());
      await new Promise(done => {
        if (link.iceGatheringState === 'complete') return done();
        link.onicegatheringstatechange = () => { if (link.iceGatheringState === 'complete') done(); };
        setTimeout(done, 1500);
      });
      tell({sdp: link.localDescription.sdp});
    }
    webkit.messageHandlers.peer.postMessage('loaded');
    </script>
    """
}

let asked = (try? JSONSerialization.jsonObject(with: Data((readLine() ?? "").utf8))) as? [String: Any] ?? [:]
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// (Or WebKit puts the page of a program nobody sees to sleep.)
let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "a test's voice")
let window = NSWindow(contentRect: NSRect(x: -100, y: -100, width: 10, height: 10), styleMask: [], backing: .buffered, defer: false)
let peer = Peer(asked)
window.contentView = peer.web
window.alphaValue = 0.01
window.orderBack(nil)
app.run()
