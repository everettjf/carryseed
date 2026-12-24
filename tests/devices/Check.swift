// SPDX-License-Identifier: GPL-3.0-or-later
// The app tests/devices/check.py installs on every device: one source for iOS, visionOS, tvOS
// and watchOS. It says hello on the screen and in the log, answers a press, and takes text.
import SwiftUI

@main struct Check: App {
    init() { NSLog("CarryseedCheck started") }
    var body: some Scene { WindowGroup { Page() } }
}

struct Page: View {
    @State private var pressed = false
    @State private var text = ""
    var body: some View {
        VStack(spacing: 12) {
            Text("Checking")
            Button(pressed ? "Pressed" : "Press me") {
                pressed = true
                NSLog("CarryseedCheck pressed")
            }
            #if !os(watchOS)
            TextField("Write here", text: $text)
                .frame(maxWidth: 400)
                .autocorrectionDisabled()
                .onChange(of: text) { NSLog("CarryseedCheck text %@", text) }
            #endif
        }
        .padding()
    }
}
