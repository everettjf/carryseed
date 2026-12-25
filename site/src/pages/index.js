// SPDX-License-Identifier: GPL-3.0-or-later
import React from 'react';
import Link from '@docusaurus/Link';
import Layout from '@theme/Layout';
import CodeBlock from '@theme/CodeBlock';
import YouTube from '@site/src/components/YouTube';
import videos from '@site/src/data/videos';
import styles from './index.module.css';

const github = 'https://github.com/everettjf/carryseed';

const features = [
  {
    title: 'The real firmware',
    text: 'SpringBoard, the Lock Screen, system daemons and all 49 built-in apps, from Apple’s unmodified iOS 27.2.1, running natively on Apple Silicon. In an ordinary Mac app, signed and notarized: no SIP changes, no kernel extensions, no administrator password.',
  },
  {
    title: 'On your Mac’s GPU',
    text: 'iOS’s Metal runs on the Mac’s own Metal with nothing in between. Video plays and records through the Mac’s media engines.',
  },
  {
    title: 'Your own apps',
    text: 'Drop an unencrypted .ipa on the window to install it. A Mac window with touch, pinch, keyboard, buttons, sound and landscape.',
  },
  {
    title: 'Online, and offline when you want',
    text: 'iOS is joined to a Wi-Fi network that is your Mac’s own connection. Turn it off, or Airplane Mode on, and see what an app does without a network. Your Mac stays online.',
  },
];

const compare = [
  ['', 'Carryseed', 'Xcode Simulator', 'vphone-cli'],
  ['Runs', 'iPhone firmware binaries', 'iOS built for macOS', 'the whole iPhone, its kernel too'],
  ['Installs iPhone .ipa builds', 'Yes', 'No, Simulator builds', 'Yes'],
  ['Mac protections (SIP, AMFI)', 'Stay on', 'Stay on', 'Loosened'],
  ['Kernel', 'Clean-room stand-in for XNU', 'macOS', 'Apple’s iOS kernel'],
];

const roadmap = [
  ['0.1.x', 'iOS boots on the Mac, the built-in apps work, your own .ipa apps install.'],
  ['0.2.x', 'The Mac’s GPU: Metal and OpenGL ES on the Mac’s GPU, video through VideoToolbox; app installing with a queue, uninstall and update.'],
  ['0.3.x', 'Metal straight to Metal: apps open about a quarter sooner and use less CPU; Safari videos play, camera recordings save.'],
  ['0.4', 'Packages and tweaks, the rootless way, off until you turn them on: Sileo with Procursus packages, tweaks in SpringBoard and apps, and a safe mode.'],
  ['0.5', 'RootHide packages, as a choice beside rootless, one at a time with a remove: tweaks go only into the apps you pick.'],
  ['0.6', 'Hardware and system interfaces: turn the phone to landscape, background apps closed when memory runs low, the network calls apps still missed, several iPhones side by side (0.6.3), an Apple Watch (0.6.4), the iPhone Duo, folded (0.6.6) and an iPad (0.6.7), with a faster boot and 120 Hz, a home window that lists them all (0.6.8), fixes from upstream iDroid (0.6.9), and a model list with the iPhone 14 Plus, iPhone 18 Pro and Pro Max (0.6.10), and an iPad Air (0.6.11).'],
  ['0.7', 'An AI that works your iPhone for you: through a local MCP server, off until you turn it on, an agent such as Claude Code sees a device’s screen, reads its text, and taps, swipes, types and opens apps.'],
  ['0.8', 'Visible and safe: the device’s window shows what the AI does and has a Stop button, Carryseed asks you before the AI pays, sends or deletes, you can keep apps from it, and it types in any language.'],
  ['0.9', 'A place to develop tweaks, without a jailbroken phone: build one on the Mac, one command puts it into a device and says whether SpringBoard loaded it, a crashing tweak is taken out again, and the logs and crash reports come to the Mac.'],
  ['0.10', 'Developer tools on the device itself: Irisin is the package manager for new setups, the on-device IDE Apelin builds a tweak, a terminal, a process viewer and a file manager work, carryseed forward joins a port of the Mac to one in the device, ssh reaches the OpenSSH package’s server, sudo works, the calls these tools make most are answered as XNU does, a program’s own crash-signal handler is called (0.10.16), carryseed stacks shows where a process hangs (0.10.30), and an Apple Vision Pro with its Environments, an Apple TV 4K and an Apple HomeView run beside the iPhones and iPads.'],
  ['0.11', 'Say it, and it is done: a beta of an assistant beside the device’s window. You talk or type; it looks at the screen, taps and types, answers aloud, and can be corrected or stopped midway, on your own ChatGPT account.'],
  ['0.12', 'Go back: snapshots of a device as a tree. Save it while it runs, go back to any moment, branch off from there or make a new device of it; agents can save one before they try something.'],
  ['0.13', 'Your agent writes the tweak: say what should change, and your own coding agent finds the view on the screen, writes the hook, builds and installs it, and looks at the result. The device is saved as a snapshot before.'],
  ['0.14', 'Develop apps: one command builds your Xcode project, installs and opens the app on a device, shows its log as it comes, and names the line that crashed. No Apple Account.'],
  ['0.15', 'Files and photos, in and out: drop them on a device’s window and they are in Files or Photos; the Files window brings them back to the Mac; your agent does both with one command.'],
  ['0.16', 'Wi-Fi that is on (current): iOS shows itself joined to a network, which is the Mac’s. Turn it off, or Airplane Mode on, and see what an app does offline. Every model goes through one list of checks. Since 0.16.5 an iPhone’s or iPad’s window is only its display, and the controls come when you point at the top.', true],
  ['1.0', 'Stable: the known issues that can be fixed, fixed.'],
];

export default function Home() {
  return (
    <Layout description="Run unmodified iOS user space on an Apple Silicon Mac without CPU emulation.">
      <header className={styles.hero}>
        <div className={`${styles.container} ${styles.heroGrid}`}>
          <div>
          <h1 className={styles.title}>
            <img src="/favicon.svg" alt="" />
            Carryseed
          </h1>
          <p className={styles.tagline}>
            Apple’s unmodified iOS, iPadOS, tvOS and visionOS on an Apple Silicon Mac, each device in a window. No CPU
            emulation.
          </p>
          <ul className={styles.three}>
            <li>
              <a href="#devices">
                <strong>Every Apple device</strong>
                <span>iPhone, iPad, Apple TV, Vision Pro, Watch</span>
              </a>
            </li>
            <li>
              <a href="#tweaks">
                <strong>Develop tweaks</strong>
                <span>without a jailbroken phone</span>
              </a>
            </li>
            <li>
              <a href="#ai">
                <strong>Say it, AI does it</strong>
                <span>Skydive-style, on your Mac</span>
              </a>
            </li>
          </ul>
          <div className={styles.actions}>
            <Link className="button button--primary button--lg" href={`${github}/releases/latest`}>
              Download for Mac
            </Link>
            <Link className="button button--secondary button--outline button--lg" to="/docs/">
              Read the guide
            </Link>
            <Link className={styles.star} href={github}>
              ★ Star on GitHub
            </Link>
          </div>
          <div className={styles.install}>
            <CodeBlock language="bash">brew install --cask everettjf/tap/carryseed</CodeBlock>
            <p>
              macOS 27 or later on Apple Silicon, 16 GB of memory recommended, about 40 GB of free disk. The first start
              downloads about 11 GB of firmware directly from Apple; later starts take seconds.
            </p>
          </div>
          </div>
          <YouTube {...videos.hero} />
        </div>
      </header>
      <main className={styles.container}>
        <section className={styles.section} id="devices">
          <h2>Every Apple device, in a window on your Mac</h2>
          <p>
            An iPhone 14, an iPhone 18 Pro, an iPhone Duo that folds, iPads, an Apple Watch, an Apple TV 4K, an Apple
            Vision Pro and an Apple HomeView, each from Apple’s own firmware and in a window of its own, several at a
            time as far as your Mac’s memory goes. Touch with the mouse and trackpad, type with the keyboard, turn it,
            fold it, use the TV’s remote or the Vision Pro’s Digital Crown.
          </p>
          <p>
            Drop a file on the window and it is in the Files app; a picture goes to Photos, an .ipa is installed. Device
            &gt; Files… brings them back to the Mac. (<Link to="/docs/#files-and-photos">Files and photos</Link>, new in 0.15)
          </p>
          <p>
            An iPhone’s or iPad’s window is only its display, with the corners of the real one. Move the pointer to the
            top and the controls open around it; the display stays where it is. (<Link to="/docs/#use-it">The
            controls</Link>, new in 0.16.5)
          </p>
          <img
            className={styles.window}
            src="/img/window.jpg"
            style={{borderRadius: '0.8rem'}}
            width="1440"
            height="1140"
            loading="lazy"
            alt="An iPhone 18 Pro in Carryseed twice: only its display most of the time, and with the controls open around it when you point at the top"
          />
          <div className={styles.pair}>
            <figure>
              <img src="/img/blog/tv-home.jpg" width="1100" height="618" loading="lazy" alt="The tvOS Home Screen of an Apple TV 4K in Carryseed" />
              Apple TV 4K
            </figure>
            <figure>
              <img src="/img/blog/vision-home.jpg" width="1000" height="645" loading="lazy" alt="The visionOS Home View of an Apple Vision Pro in Carryseed" />
              Apple Vision Pro
            </figure>
          </div>
        </section>
        <section className={styles.section} id="snapshots">
          <h2>Try anything, and go back</h2>
          <p>
            Save a device as it is, its apps, files, settings and tweaks, in about a second while iOS keeps
            running. Go back to any snapshot and save again, and they grow into a tree. Each takes only the space of
            what changed, and any of them can become a new device.
          </p>
          <img
            className={styles.window}
            src="/img/snapshots.png"
            width="1440"
            height="1024"
            loading="lazy"
            alt="The Snapshots window of an iPhone Duo: from Fresh install one branch goes to Mosaic icons and Trip planned, another to Another try and Now"
          />
          <div className={styles.way}>
            <CodeBlock language="bash">{`carryseed snapshot save name="before the tweak"
carryseed snapshot restore name="before the tweak"`}</CodeBlock>
          </div>
          <p className={styles.more}>
            <Link to="/docs/#snapshots">How snapshots work</Link>
          </p>
        </section>
        <section className={styles.section} id="tweaks">
          <h2>A place to develop tweaks, without a jailbroken phone</h2>
          <p>
            Build a tweak on the Mac, and one command puts it into a device, restarts SpringBoard and tells you seven
            seconds later whether it loaded. A tweak that crashes SpringBoard is taken out again, and the logs and crash
            reports come to the Mac. Packages are off until you turn them on: the Irisin package manager with Procursus
            packages, rootless or RootHide, tweaks loaded with ElleKit, and on the device itself the IDE Apelin, a
            terminal and ssh.
          </p>
          <CodeBlock language="bash">{`carryseed tweak setup
carryseed tweak install file=LockText.dylib`}</CodeBlock>
          <h3>Or say what you want, and your agent writes it</h3>
          <p>
            New in 0.13. “Make the big clock on the Lock Screen red.” Claude Code, Codex or another coding agent finds the
            view on the screen, writes the hook, builds and installs it, and looks at the result. The device is saved as a
            snapshot before, so you can always go back.
          </p>
          <CodeBlock language="bash">{`carryseed skill install`}</CodeBlock>
          <h3>Your own app too, from its Xcode project</h3>
          <p>
            New in 0.14. One command builds the project, installs the app on a device and opens it, then says what it
            printed and which line crashed. <code>carryseed app debug</code> gives you lldb with your breakpoints. No
            Apple Account and no provisioning profile.
          </p>
          <CodeBlock language="bash">{`carryseed app run`}</CodeBlock>
          <YouTube {...videos.tweaks} />
          <p className={styles.more}>
            <Link to="/docs/tweak-development/">Develop a tweak</Link> ·{' '}
            <Link to="/docs/app-development/">Develop an app</Link> ·{' '}
            <Link to="/docs/tweak-development/#say-what-you-want-your-agent-writes-it">Have your agent write it</Link> ·{' '}
            <Link href="https://mtweak.dev/">Modern Tweaks</Link>, where you open an app’s page and say what should
            change.
          </p>
        </section>
        <section className={styles.section} id="ai">
          <h2>Say it, and AI does it</h2>
          <p>
            Skydive-style, for every device on your Mac. Tell the assistant beside a device what you want, or let your own
            agent drive it. Either way it is off until you turn it on, you see each action on the window, can stop it at
            any moment, and are asked before it pays, sends or deletes.
          </p>
          <YouTube {...videos.assistant} />
          <div className={styles.ways}>
            <div className={styles.way}>
              <h3>
                Say it to the assistant <span className={styles.beta}>Beta</span>
              </h3>
              <p>
                New in 0.11. Talk to the window beside your device, or type: “turn on Dark Mode, then set an alarm for
                7:30”. It looks at the screen, taps and types, and tells you when it is done. Change your mind or say
                “stop” while it works.
              </p>
              <p>
                To turn it on, click the sparkles button at the top of a device’s window, then Continue. It uses the ChatGPT sign-in
                that the ChatGPT app or Codex has on your Mac, so there is no other to make. Until then nothing starts and
                nothing is sent; while it works, the device’s screen and your voice go to OpenAI. It is still being
                tested, so check what it did.
              </p>
              <Link to="/docs/assistant/">How to turn it on, and what it sends</Link>
            </div>
            <div className={styles.way}>
              <h3>Bring your own agent, over MCP</h3>
              <p>
                Claude Code, Codex, Cursor or any MCP client sees the screen, reads its text, and taps, swipes, types,
                opens apps, starts devices and installs .ipa files. Turn it on in Settings &gt; Agents, then:
              </p>
              <CodeBlock language="bash">claude mcp add carryseed -- /Applications/Carryseed.app/Contents/MacOS/carryseed mcp</CodeBlock>
              <p>An agent with a shell needs no MCP: this teaches it the carryseed command.</p>
              <CodeBlock language="bash">carryseed skill install</CodeBlock>
              <Link to="/docs/agents/">Tools, settings and safeguards</Link>
            </div>
          </div>
        </section>
        <section className={styles.section}>
          <h2>And also</h2>
          <div className={styles.features}>
            {features.map((f) => (
              <div key={f.title} className={styles.feature}>
                <h3>{f.title}</h3>
                <p>{f.text}</p>
              </div>
            ))}
          </div>
        </section>
        <section className={styles.section} id="how-it-works">
          <h2>How it works</h2>
          <p>
            iPhones and Apple Silicon Macs share the arm64 architecture, so iOS code runs directly on your Mac’s CPU and
            only the kernel is replaced. Carryseed’s <code>ikernel</code> plays XNU inside a small Linux VM that ships in
            the app: every system call iOS makes is trapped and answered there. iOS’s Metal calls go over vsock to{' '}
            <code>gpu-host</code> on the Mac, which runs them on the Mac’s own Metal and draws straight into the window.
            Packages and tweaks run inside iOS, rootless from <code>/var/jb</code> or RootHide from a hidden folder.{' '}
            <Link to="/docs/how-it-works/">How it works</Link> and the{" "}
            <Link to="/docs/mac-architecture/">architecture</Link> are in the docs.
          </p>
          <a href="/diagrams/architecture.svg" title="Open the diagram at full size">
          <img
            className={styles.diagram}
            src="/diagrams/architecture.svg"
            width="1200"
            height="760"
            loading="lazy"
            alt="Carryseed.app on the Mac starts a Linux VM with libkrun. Inside it, unmodified iOS processes run natively; their system calls are trapped by seccomp and answered by ikernel, which plays XNU. Their Metal calls go over vsock to gpu-host on the Mac, which runs them on the Mac’s own Metal and shows the screen in the app’s window. Irisin, Procursus packages and ElleKit tweaks can run in iOS when turned on."
          />
          </a>
        </section>
        <section className={styles.section} id="compare">
          <h2>How it compares</h2>
          <div className={styles.tableWrap}>
            <table className={styles.table}>
              <thead>
                <tr>
                  {compare[0].map((h, i) => (
                    <th key={i} scope="col">
                      {h}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {compare.slice(1).map(([row, ...cells]) => (
                  <tr key={row}>
                    <th scope="row">{row}</th>
                    {cells.map((c, i) => (
                      <td key={i} data-label={compare[0][i + 1]}>
                        {c}
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className={styles.note}>
            Next to Xcode’s Simulator: the Simulator runs an app built for it, against the iOS frameworks built for the
            Mac, so it needs Xcode and the app’s source. Carryseed runs what an iPhone runs: the .ipa you would put on
            a phone, Apple’s own Home Screen and system apps as the firmware has them, and tweaks loaded into them.
            What the Simulator has and Carryseed lacks: Instruments, Xcode’s Run button, other iOS versions, and
            speed.
          </p>
          <p className={styles.note}>
            App Store apps are encrypted, so they don’t run. For day-to-day app development, the Simulator is still the
            better tool.
          </p>
        </section>
        <section className={styles.section} id="roadmap">
          <h2>Roadmap</h2>
          <ol className={styles.roadmap}>
            {roadmap.map(([v, text, current]) => (
              <li key={v} className={current ? styles.current : undefined}>
                <strong>{v}</strong>
                <span>{text}</span>
              </li>
            ))}
          </ol>
        </section>
        <section className={styles.section} id="thanks">
          <h2>Thanks to iDroid</h2>
          <p>
            Carryseed is an independent fork of <Link href="https://github.com/tiann/iDroid">iDroid</Link> by tiann and
            contributors, who built <code>ikernel</code>, <code>fwprep</code> and the Linux service Carryseed runs on.
            Bringing it to the Mac meant changes too large to go back upstream, so please{' '}
            <Link href={`${github}/issues`}>report Carryseed problems to Carryseed</Link>. Questions and ideas are welcome
            on <Link href="https://t.me/carryseed">Telegram</Link> and{' '}
            <Link href="https://discord.gg/qBrwsf8aF3">Discord</Link>.
          </p>
        </section>
      </main>
    </Layout>
  );
}
