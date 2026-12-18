# SPDX-License-Identifier: GPL-3.0-or-later
# Generates the diagrams under site/static/diagrams/ (used by README.md, the docs and the website).
# Run: python3 tools/gen_diagrams.py
import os, html
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'site', 'static', 'diagrams')
SANS = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Helvetica, Arial, sans-serif"
MONO = "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"
C = dict(violet='#a78bfa', pink='#f472b6', orange='#fb923c', yellow='#facc15',
         green='#4ade80', teal='#2dd4bf', blue='#60a5fa', text='#f3f7f5', dim='#9db5ad')

def esc(s): return html.escape(s, quote=False)

def t(x, y, s, size=14, fill=C['text'], weight=400, anchor='start', mono=False, extra=''):
    fam = MONO if mono else SANS
    return (f'<text x="{x}" y="{y}" font-family="{fam}" font-size="{size}" font-weight="{weight}" '
            f'fill="{fill}" text-anchor="{anchor}"{extra}>{esc(s)}</text>')

def box(x, y, w, h, color, r=16, alpha='1f', sw=1.5, dash=None):
    d = f' stroke-dasharray="{dash}"' if dash else ''
    return (f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{color}{alpha}" '
            f'stroke="{color}" stroke-opacity=".85" stroke-width="{sw}"{d}/>')

def pill(x, y, label, color, size=13, h=32, mono=False, dash=None, cw=None):
    w = cw or int(len(label) * size * (0.62 if mono else 0.56) + 26)
    out = box(x, y, w, h, color, r=h / 2, alpha='26', sw=1.2, dash=dash)
    out += t(x + w / 2, y + h / 2 + size * 0.36, label, size, C['text'], 500, 'middle', mono)
    return out, w

def arrow(x1, y1, x2, y2, color, width=2.5):
    return (f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{color}" stroke-width="{width}" '
            f'stroke-linecap="round" marker-end="url(#a-{color[1:]})"/>')

def markers():
    out = ''
    for c in C.values():
        out += (f'<marker id="a-{c[1:]}" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" '
                f'markerHeight="7" orient="auto-start-reverse"><path d="M0 0L10 5L0 10z" fill="{c}"/></marker>')
    return out

def svg(w, h, title, desc, body):
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-labelledby="title desc">
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
<title id="title">{esc(title)}</title>
<desc id="desc">{esc(desc)}</desc>
<defs>
<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#0d1f1c"/><stop offset=".55" stop-color="#111a2b"/><stop offset="1" stop-color="#1c1430"/></linearGradient>
<radialGradient id="glow1" cx=".15" cy=".1" r=".6"><stop offset="0" stop-color="#2dd4bf" stop-opacity=".16"/><stop offset="1" stop-color="#2dd4bf" stop-opacity="0"/></radialGradient>
<radialGradient id="glow2" cx=".9" cy=".95" r=".6"><stop offset="0" stop-color="#f472b6" stop-opacity=".14"/><stop offset="1" stop-color="#f472b6" stop-opacity="0"/></radialGradient>
<linearGradient id="kern" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#fb923c" stop-opacity=".30"/><stop offset="1" stop-color="#f472b6" stop-opacity=".26"/></linearGradient>
<linearGradient id="kernS" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#fb923c"/><stop offset="1" stop-color="#f472b6"/></linearGradient>
<linearGradient id="ios" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#a78bfa" stop-opacity=".26"/><stop offset="1" stop-color="#60a5fa" stop-opacity=".20"/></linearGradient>
<linearGradient id="iosS" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#a78bfa"/><stop offset="1" stop-color="#60a5fa"/></linearGradient>
<linearGradient id="cpu" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#4ade80" stop-opacity=".24"/><stop offset="1" stop-color="#2dd4bf" stop-opacity=".18"/></linearGradient>
<linearGradient id="cpuS" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#4ade80"/><stop offset="1" stop-color="#2dd4bf"/></linearGradient>
{markers()}
</defs>
<rect width="{w}" height="{h}" rx="28" fill="url(#bg)"/>
<rect width="{w}" height="{h}" rx="28" fill="url(#glow1)"/>
<rect width="{w}" height="{h}" rx="28" fill="url(#glow2)"/>
{body}
</svg>
'''

def seed(x, y, s=1):
    # The Carryseed mark: an orange seed with a green sprout.
    return (f'<g transform="translate({x} {y}) scale({s})">'
            f'<ellipse cx="14" cy="20" rx="11" ry="9" fill="#ed682e"/>'
            f'<path d="M14 12 C14 6 18 3 24 3 C24 9 20 12 14 12Z" fill="#4ade80"/>'
            f'<path d="M14 12 C14 7 10 4 5 4 C5 9 9 12 14 12Z" fill="#2dd4bf"/></g>')

# 1. Overview (as of 0.4) ----------------------------------------------------------
def card(x, y, w, h, col, title, sub, lines=(), alpha='14'):
    out = [box(x, y, w, h, C[col], r=14, alpha=alpha), t(x + 18, y + 28, title, 16, weight=700)]
    if sub:
        out.append(t(x + w - 16, y + 28, sub, 12, C['dim'], anchor='end', mono=True))
    for k, line in enumerate(lines):
        out.append(t(x + 18, y + 50 + k * 19, line, 13, '#dbe7e3'))
    return ''.join(out)

b = []
b.append(t(48, 66, 'How Carryseed works', 30, weight=700))
b.append(t(48, 96, 'Unmodified iOS user space on an Apple Silicon Mac. Only the kernel is replaced; '
           'Metal runs on the Mac’s own Metal.', 16, C['dim']))
b.append('<rect x="32" y="124" width="1136" height="612" rx="22" fill="#ffffff05" stroke="#ffffff30" '
         'stroke-width="1.2" stroke-dasharray="6 6"/>')
b.append(f'<circle cx="60" cy="150" r="5" fill="{C["green"]}"/>')
b.append(t(74, 155, 'YOUR MAC', 13, C['dim'], 700, extra=' letter-spacing="1.5"'))
# The Mac side.
b.append(box(56, 172, 300, 138, C['orange'], r=16, alpha='14'))
b.append(seed(72, 186, 1.1))
b.append(t(110, 206, 'Carryseed.app', 19, weight=700))
b.append(t(110, 225, 'macOS app · Swift', 12, C['dim']))
for k, (label, col) in enumerate([('Window: screen, touch, keys', 'blue'),
                                  ('Sound · .ipa install · Settings', 'pink')]):
    y = 242 + k * 32
    b.append(box(72, y, 268, 26, C[col], r=8, alpha='1c', sw=1))
    b.append(t(84, y + 18, label, 13, weight=500))
b.append(card(56, 322, 300, 84, 'teal', 'krun-vm', 'libkrun',
              ['a VM on Hypervisor.framework,', 'its RAM shared with gpu-host']))
b.append(card(56, 418, 300, 46, 'violet', 'gvproxy', 'network'))
b.append(card(56, 476, 300, 104, 'blue', 'gpu-host', 'Metal → Metal',
              ['runs iOS’s Metal calls on the', 'Mac’s own Metal, no translation;', 'video through VideoToolbox']))
b.append('<rect x="56" y="600" width="300" height="112" rx="16" fill="url(#ios)" stroke="url(#iosS)" stroke-width="1.5"/>')
b.append(t(76, 632, 'The Mac’s GPU', 18, weight=700))
b.append(t(76, 656, 'Metal, and OpenGL ES on', 13, '#dbe7e3'))
b.append(t(76, 675, 'top of it, drawn natively;', 13, '#dbe7e3'))
b.append(t(76, 694, 'the screen goes to the window', 13, '#dbe7e3'))
b.append(arrow(206, 584, 206, 596, C['blue'], 2.5))
# Links between the Mac and the VM.
b.append(arrow(360, 252, 434, 252, C['pink']))
b.append(arrow(434, 270, 360, 270, C['yellow']))
b.append(t(397, 240, 'vsock', 11, C['dim'], 700, 'middle', mono=True))
b.append(t(397, 290, 'input · sound', 11, C['dim'], anchor='middle'))
b.append(arrow(360, 364, 434, 364, C['teal']))
b.append(t(397, 354, 'boots', 11, C['dim'], anchor='middle'))
b.append(arrow(434, 441, 360, 441, C['violet']))
b.append(t(397, 431, 'virtio-net', 11, C['dim'], anchor='middle', mono=True))
b.append(arrow(434, 528, 360, 528, C['blue']))
b.append(t(397, 518, 'Metal calls', 11, C['dim'], anchor='middle'))
b.append(t(397, 546, 'vsock', 11, C['dim'], 700, 'middle', mono=True))
# The Linux VM.
b.append(box(440, 172, 704, 452, C['teal'], r=18, alpha='10'))
b.append(t(464, 204, 'Linux VM', 19, weight=700))
b.append(t(556, 204, 'Debian 12 · Linux 6.12 LTS · ships inside the app', 13, C['dim']))
b.append('<rect x="464" y="218" width="656" height="196" rx="14" fill="url(#ios)" stroke="url(#iosS)" stroke-width="1.5"/>')
b.append(t(484, 246, 'Unmodified iOS 27 user space', 17, weight=700))
b.append(t(1100, 246, 'arm64e · one Linux process per iOS process', 12, '#c4b5fd', anchor='end'))
x = 484
for label, col, dash in [('launchd', 'violet', None), ('SpringBoard', 'violet', None), ('backboardd', 'blue', None),
                         ('Safari', 'blue', None), ('Settings', 'violet', None), ('your .ipa', 'orange', '5 4')]:
    p, w = pill(x, 260, label, C[col], dash=dash)
    b.append(p); x += w + 10
b.append(t(484, 320, 'Packages & tweaks', 13, '#fde68a', 700))
b.append(t(612, 320, '0.4 · off until you turn them on', 12, C['dim']))
x = 484
for label in ['Sileo', 'apt · dpkg', 'Procursus in /var/jb', 'ElleKit tweaks', 'safe mode']:
    p, w = pill(x, 330, label, C['yellow'], 12, 28, dash='5 4')
    b.append(p); x += w + 8
b.append(t(484, 396, 'dyld shared cache · frameworks · built-in apps · Carryseed’s helpers (install, DNS, sound)',
           12, '#c4b5fd'))
b.append(arrow(516, 418, 516, 448, C['pink'], 3))
b.append(arrow(1068, 448, 1068, 418, C['teal'], 3))
b.append(t(532, 438, 'svc #0x80', 12, C['pink'], 600, mono=True))
b.append(t(1052, 438, 'answer', 12, C['teal'], 600, 'end', mono=True))
b.append(t(792, 438, 'every system call is trapped by seccomp', 12, anchor='middle'))
b.append('<rect x="464" y="454" width="656" height="104" rx="14" fill="url(#kern)" stroke="url(#kernS)" stroke-width="1.8"/>')
b.append(t(484, 482, 'ikernel', 20, weight=800))
b.append(t(560, 482, 'plays XNU, Apple’s kernel', 14, '#fed7aa'))
b.append(t(1100, 482, 'C++20', 12, '#fdba74', anchor='end', mono=True))
x = 484
for label, col in [('BSD syscalls', 'orange'), ('Mach IPC & MIG', 'pink'), ('kqueue', 'yellow'),
                   ('workqueues', 'orange'), ('IOKit · GPU', 'pink'), ('IOSurface', 'yellow')]:
    p, w = pill(x, 494, label, C[col], 12, 28)
    b.append(p); x += w + 8
b.append(t(484, 544, 'shared memory arena: ports, messages, processes and surfaces', 12, '#fdba74'))
b.append(box(464, 570, 656, 42, C['teal'], r=12, alpha='1c'))
b.append(t(484, 596, 'Carryseed service', 14, weight=700))
b.append(t(616, 596, 'fwprep: the firmware, and on request the Procursus bootstrap and Sileo', 12, '#99f6e4'))
# The CPU.
b.append('<rect x="440" y="644" width="704" height="68" rx="16" fill="url(#cpu)" stroke="url(#cpuS)" stroke-width="1.5"/>')
b.append(f'<g transform="translate(462 660)"><rect x="0" y="0" width="36" height="36" rx="8" fill="none" stroke="{C["green"]}" stroke-width="2"/>'
         f'<rect x="10" y="10" width="16" height="16" rx="3" fill="{C["green"]}"/>'
         + ''.join(f'<line x1="{9+i*9}" y1="-5" x2="{9+i*9}" y2="0" stroke="{C["green"]}" stroke-width="2"/>'
                   f'<line x1="{9+i*9}" y1="36" x2="{9+i*9}" y2="41" stroke="{C["green"]}" stroke-width="2"/>' for i in range(3))
         + '</g>')
b.append(t(514, 675, 'Apple Silicon CPU', 17, weight=700))
b.append(t(514, 698, 'iPhones and Macs share arm64: every iOS instruction runs natively, no emulation.', 13, '#bbf7d0'))
open(f'{OUT}/architecture.svg', 'w').write(svg(1200, 760, 'How Carryseed works',
    'Carryseed.app on the Mac starts krun-vm, which boots a Linux VM with libkrun on Hypervisor.framework. '
    'Inside it, unmodified iOS processes run natively; their system calls are trapped by seccomp and answered '
    'by ikernel, which plays XNU. iOS’s Metal calls go from ikernel over vsock to gpu-host on the Mac, which '
    'runs them on the Mac’s own Metal; the screen goes straight into the app’s window. Input and sound cross '
    'over vsock, and the network goes through gvproxy. Since 0.4, the Sileo package manager, Procursus packages '
    'in /var/jb and ElleKit tweaks can run in iOS, off until you turn them on.', ''.join(b)))

# 2. One system call -------------------------------------------------------------
b = [t(48, 66, 'One system call, step by step', 30, weight=700),
     t(48, 96, 'iOS code runs directly on the CPU. Only its calls into the kernel take a detour.', 16, C['dim'])]
steps = [('1', 'iOS code', 'violet', ['calls open() or', 'mach_msg()'], 'svc #0x80'),
         ('2', 'seccomp', 'pink', ['Linux traps the', 'unknown call'], 'SIGSYS'),
         ('3', 'ikernel', 'orange', ['answers it the', 'way XNU would'], 'BSD · Mach · IOKit'),
         ('4', 'Shared state', 'yellow', ['ports, files and', 'processes, shared'], 'memory arena'),
         ('5', 'Result', 'green', ['written back to', 'the registers'], 'x0, flags')]
for i, (n, title, col, lines, tag) in enumerate(steps):
    x = 40 + i * 232
    b.append(box(x, 136, 200, 172, C[col], r=18, alpha='1a'))
    b.append(f'<circle cx="{x+30}" cy="{168}" r="16" fill="{C[col]}"/>')
    b.append(t(x + 30, 174, n, 16, '#10171a', 800, 'middle'))
    b.append(t(x + 56, 174, title, 18, weight=700))
    for j, line in enumerate(lines):
        b.append(t(x + 20, 212 + j * 22, line, 16, '#dbe7e3'))
    p, w = pill(x + 20, 262, tag, C[col], 13, 30, mono=True)
    b.append(p)
    if i < 4:
        b.append(arrow(x + 204, 222, x + 228, 222, C[col], 3))
b.append(f'<path d="M1068 312 C1068 372 1000 376 600 376 C200 376 140 372 140 316" fill="none" stroke="{C["green"]}" '
         f'stroke-width="2.5" stroke-dasharray="7 6" marker-end="url(#a-{C["green"][1:]})"/>')
b.append(f'<rect x="402" y="360" width="396" height="32" rx="16" fill="#0f1d1f" stroke="{C["green"]}" stroke-opacity=".6"/>')
b.append(t(600, 381, 'the app continues, as if XNU had answered', 14, '#bbf7d0', 500, 'middle'))
open(f'{OUT}/system-call.svg', 'w').write(svg(1200, 420, 'One system call, step by step',
    'An iOS process executes svc #0x80; Linux seccomp traps it; ikernel answers it like XNU using shared state; '
    'the result goes back into the registers and the app continues.', ''.join(b)))

# 3. First run ---------------------------------------------------------------------
b = [t(48, 66, 'First run: from nothing to the Home Screen', 30, weight=700),
     t(48, 96, 'Carryseed ships no Apple code. It fetches the firmware from Apple and prepares it on your Mac.', 16, C['dim'])]
cards = [('Download', 'blue', '≈ 2–3 min', ['about 11 GB, straight from', 'Apple’s servers', 'resumes if interrupted']),
         ('Prepare', 'violet', '≈ 1 min', ['fwprep unpacks the images,', 'the dyld shared cache, the IOKit', 'registry and the Data volume']),
         ('Boot', 'green', 'later: seconds', ['launchd starts SpringBoard;', 'the first boot sets up', 'the built-in apps'])]
b.append(f'<line x1="120" y1="150" x2="1080" y2="150" stroke="#ffffff30" stroke-width="2" stroke-dasharray="4 6"/>')
for i, (title, col, time, lines) in enumerate(cards):
    x = 48 + i * 380
    b.append(f'<circle cx="{x+72}" cy="150" r="12" fill="{C[col]}"/><circle cx="{x+72}" cy="150" r="20" fill="none" stroke="{C[col]}" stroke-opacity=".4" stroke-width="2"/>')
    b.append(box(x, 186, 344, 186, C[col], r=18, alpha='1a'))
    b.append(t(x + 24, 226, f'{i+1}. {title}', 22, weight=800))
    p, w = pill(x + 344 - 24 - int(len(time) * 12 * 0.56 + 26), 206, time, C[col], 12, 28)
    b.append(p)
    for j, line in enumerate(lines):
        b.append(t(x + 24, 270 + j * 27, line, 17, '#dbe7e3'))
    if i < 2:
        b.append(arrow(x + 348, 279, x + 376, 279, C[col], 3))
open(f'{OUT}/first-run.svg', 'w').write(svg(1200, 400, 'First run',
    'Download about 11 GB of firmware from Apple, prepare it with fwprep, then boot iOS to the Home Screen.', ''.join(b)))
# 4. Packages and tweaks (0.4) ------------------------------------------------------
b = [t(48, 66, 'Packages and tweaks (0.4)', 30, weight=700),
     t(48, 96, 'Rootless, as on a phone. Both switches are off until you turn them on, and nothing '
               'comes with the app.', 16, C['dim'])]
cards = [('Turn on', 'violet', 'Settings', ['Settings > Packages > Sileo,', 'then Restart iOS.', 'Tweaks is a second switch.']),
         ('Download', 'blue', '≈ 24 MB', ['Procursus bootstrap and Sileo,', 'from their projects, each', 'checked against a SHA-256']),
         ('Install', 'green', 'once', ['unpacked into /var/jb on the', 'data disk; Sileo installs and', 'upgrades packages with apt']),
         ('Tweaks', 'orange', 'ElleKit', ['loaded into SpringBoard and', 'the apps; after two crashes', 'safe mode names the tweak'])]
b.append('<line x1="110" y1="150" x2="1090" y2="150" stroke="#ffffff30" stroke-width="2" stroke-dasharray="4 6"/>')
for i, (title, col, tag, lines) in enumerate(cards):
    x = 40 + i * 286
    b.append(f'<circle cx="{x+66}" cy="150" r="12" fill="{C[col]}"/><circle cx="{x+66}" cy="150" r="20" fill="none" stroke="{C[col]}" stroke-opacity=".4" stroke-width="2"/>')
    b.append(box(x, 186, 262, 178, C[col], r=18, alpha='1a'))
    b.append(t(x + 20, 224, f'{i+1}. {title}', 20, weight=800))
    tw = int(len(tag) * 12 * 0.56 + 26)
    p, w = pill(x + 262 - 16 - tw, 205, tag, C[col], 12, 28)
    b.append(p)
    for j, line in enumerate(lines):
        b.append(t(x + 20, 268 + j * 26, line, 15, '#dbe7e3'))
    if i < 3:
        b.append(arrow(x + 266, 275, x + 282, 275, C[col], 3))
b.append(t(600, 398, 'Turning a switch off keeps what is installed. No jailbreak: the kernel is Carryseed’s own.',
           14, C['dim'], anchor='middle'))
open(f'{OUT}/packages.svg', 'w').write(svg(1200, 420, 'Packages and tweaks (0.4)',
    'Turn on Sileo in Settings > Packages and restart iOS; Carryseed downloads the Procursus bootstrap and Sileo '
    'from their projects and checks each against a SHA-256; they are unpacked once into /var/jb on the data disk, '
    'where Sileo installs and upgrades packages with apt; with Tweaks on, ElleKit loads tweaks into SpringBoard '
    'and the apps, and after two crashes safe mode names the tweak.', ''.join(b)))
# Shared helpers for the diagrams below -------------------------------------------------
def pw(label, size=13, mono=False):
    return int(len(label) * size * (0.62 if mono else 0.56) + 26)

def chain(x, y, items, size=13, h=34, gap=30):
    """Pills left to right, an arrow between each; items are (label, color[, dash])."""
    out = []
    for i, it in enumerate(items):
        label, col = it[0], it[1]
        dash = it[2] if len(it) > 2 else None
        p, w = pill(x, y, label, C[col], size, h, dash=dash)
        out.append(p)
        if i < len(items) - 1:
            out.append(arrow(x + w + 5, y + h / 2, x + w + gap - 5, y + h / 2, C[col], 2))
        x += w + gap
    return ''.join(out), x - gap

def check_fit(name, right, limit=1168):
    assert right <= limit, f'{name}: content reaches {right}, past {limit}'

# 5. Why a Linux VM ---------------------------------------------------------------------
b = [t(48, 66, 'Why iOS runs in a Linux VM', 30, weight=700),
     t(48, 96, 'ikernel cannot be an ordinary macOS program. Three things stand in the way.', 16, C['dim'])]
cards = [('Addresses', 'pink', ['iOS needs fixed address ranges', 'and a commpage that macOS’s own', 'shared cache and commpage', 'already occupy in a Mac process.']),
         ('Code signing', 'orange', ['Without turning off SIP, the', 'firmware’s prepared shared cache', 'cannot be mapped as executable', 'from a file.']),
         ('svc #0x80', 'violet', ['On a Mac it is the Mac’s own', 'system call, and macOS has no', 'seccomp to catch it: one missed', 'call reaches the Mac’s kernel.'])]
for i, (title, col, lines) in enumerate(cards):
    x = 40 + i * 380
    b.append(box(x, 128, 352, 176, C[col], r=18, alpha='16'))
    b.append(f'<circle cx="{x+32}" cy="160" r="14" fill="none" stroke="{C[col]}" stroke-width="2.5"/>'
             f'<line x1="{x+23}" y1="151" x2="{x+41}" y2="169" stroke="{C[col]}" stroke-width="2.5"/>')
    b.append(t(x + 58, 167, title, 20, weight=800, mono=(title.startswith('svc'))))
    for j, line in enumerate(lines):
        b.append(t(x + 24, 206 + j * 23, line, 15, '#dbe7e3'))
b.append(arrow(600, 312, 600, 338, C['green'], 3))
b.append('<rect x="40" y="344" width="1112" height="56" rx="16" fill="url(#cpu)" stroke="url(#cpuS)" stroke-width="1.5"/>')
b.append(t(600, 378, 'So Carryseed takes Linux along: a small arm64 VM on Hypervisor.framework, where ikernel works as on a phone.',
           15, '#dcfce7', 600, 'middle'))
open(f'{OUT}/why-vm.svg', 'w').write(svg(1200, 430, 'Why iOS runs in a Linux VM',
    'ikernel cannot run as a macOS program: iOS needs address ranges macOS already uses, the prepared shared cache '
    'cannot be mapped executable without turning off SIP, and svc #0x80 is the Mac’s own system call with no seccomp '
    'to catch it. So iOS runs in a small arm64 Linux VM where ikernel works as on a phone.', ''.join(b)))

# 6. How a frame reached the screen, 0.1 to 0.3 -----------------------------------------
b = [t(48, 66, 'How a frame reached the screen', 30, weight=700),
     t(48, 96, 'The same iOS, three paths to the window. Each release removed a step.', 16, C['dim'])]
rows = [('0.1', 'orange', 'CPU', [('iOS draws', 'violet'), ('Core Animation on the CPU', 'violet'),
                                  ('ikernel’s display', 'orange'), ('copied out of the VM', 'pink'),
                                  ('the window', 'blue')], 'up to 30 frames a second; no Metal apps'),
        ('0.2', 'blue', 'GPU via Vulkan', [('iOS Metal', 'violet'), ('ikernel', 'orange'), ('vsock', 'pink'),
                                           ('gpu-host', 'blue'), ('metal2vulkan', 'yellow', '5 4'),
                                           ('KosmicKrisp', 'yellow', '5 4'), ('Mac Metal', 'green'), ('window', 'blue')],
         'Metal → Vulkan → Metal: two translations'),
        ('0.3', 'green', 'Metal direct', [('iOS Metal', 'violet'), ('ikernel', 'orange'), ('vsock', 'pink'),
                                          ('gpu-host, Metal backend', 'blue'), ('Mac Metal', 'green'), ('window', 'blue')],
         'first screens about ¼ sooner; half the CPU')]
for i, (ver, col, kind, items, note) in enumerate(rows):
    y = 130 + i * 118
    b.append(box(32, y, 1136, 100, C[col], r=18, alpha='10'))
    b.append(f'<rect x="52" y="{y+20}" width="72" height="60" rx="14" fill="{C[col]}"/>')
    b.append(t(88, y + 58, ver, 24, '#10171a', 800, 'middle'))
    b.append(t(144, y + 36, kind, 14, C[col], 700))
    c, right = chain(144, y + 46, items, 14, 36, 28)
    b.append(c)
    check_fit('frame-path', right)
    b.append(t(1148, y + 36, note, 13, C['dim'], anchor='end'))
open(f'{OUT}/frame-path.svg', 'w').write(svg(1200, 500, 'How a frame reached the screen, 0.1 to 0.3',
    '0.1: iOS drew on the CPU and frames were copied out of the VM, up to 30 a second. 0.2: iOS’s Metal went over vsock '
    'to gpu-host, through metal2vulkan and KosmicKrisp, to the Mac’s Metal. 0.3: gpu-host runs iOS’s Metal on the '
    'Mac’s Metal directly.', ''.join(b)))

# 7. Packages and tweaks: the pieces ----------------------------------------------------
b = [t(48, 66, 'Packages and tweaks: the pieces', 30, weight=700),
     t(48, 96, 'From two switches on the Mac to Sileo and tweaks in iOS (0.4).', 16, C['dim'])]
bands = [('On the Mac', 'Carryseed.app', 'orange', [('Settings > Packages', 'orange'), ('Sileo', 'yellow'), ('Tweaks', 'yellow')],
          'passed to the VM: carryseed.packages=sileo,tweaks'),
         ('In the VM', 'fwprep jb', 'teal', [('download, SHA-256 checked', 'teal'), ('unpack once into /var/jb', 'teal'),
                                            ('refresh the stand-ins', 'teal'), ('dpkg diversions', 'teal')],
          'first start only; later starts refresh'),
         ('The kernel', 'ikernel', 'pink', [('#! scripts', 'pink'), ('caller’s PID', 'pink'), ('/var/jb in PATH', 'pink'),
                                            ('kern.idroid.packages', 'pink'), ('ElleKit injection', 'pink'), ('safe mode', 'pink')],
          ''),
         ('In iOS', '/var/jb', 'violet', [('Sileo', 'violet'), ('apt · dpkg', 'violet'), ('Procursus tools', 'violet'),
                                          ('ElleKit + tweaks', 'violet', '5 4')],
          ''),
         ('Carryseed’s helpers', 'in iOS', 'blue', [('installd: uicache, sbreload, launchctl, ldrestart', 'blue'),
                                                     ('DNS: SRV · TXT · MX to the Mac', 'blue')], '')]
for i, (where, who, col, items, note) in enumerate(bands):
    y = 128 + i * 96
    b.append(box(32, y, 1136, 78, C[col], r=16, alpha='12'))
    b.append(t(52, y + 34, where, 15, weight=700))
    b.append(t(52, y + 56, who, 13, C[col], 600, mono=True))
    x = 250
    for it in items:
        p, w = pill(x, y + 21, it[0], C[it[1]], 13, 34, dash=it[2] if len(it) > 2 else None)
        b.append(p); x += w + 10
    check_fit('packages-stack', x)
    if note:
        b.append(t(1150, y + 66, note, 12, C['dim'], anchor='end'))
    if i < len(bands) - 1:
        b.append(arrow(140, y + 80, 140, y + 94, C[col], 2.5))
open(f'{OUT}/packages-stack.svg', 'w').write(svg(1200, 620, 'Packages and tweaks: the pieces',
    'Settings > Packages in Carryseed.app passes the two switches to the VM. fwprep jb downloads and checks the '
    'Procursus bootstrap and Sileo, unpacks them once into /var/jb, and keeps Carryseed’s stand-ins as dpkg '
    'diversions. ikernel runs #! scripts, reports callers, puts /var/jb in PATH, injects ElleKit and keeps safe mode. '
    'In iOS, Sileo, apt and dpkg manage the Procursus packages, and Carryseed’s helpers stand in for uicache, '
    'sbreload, launchctl and ldrestart and answer DNS.', ''.join(b)))

# 8. Loading tweaks, and safe mode --------------------------------------------------------
b = [t(48, 66, 'Loading tweaks, and safe mode', 30, weight=700),
     t(48, 96, 'What ikernel checks each time a program starts, with Tweaks on.', 16, C['dim'])]
qs = [('1', 'Both switches on?', 'Sileo and Tweaks'), ('2', 'SpringBoard / app?', 'not a daemon'),
      ('3', 'ElleKit and a tweak?', 'installed in /var/jb'), ('4', 'Not in safe mode?', 'fewer than 2 crashes')]
for i, (n, q, sub) in enumerate(qs):
    x = 40 + i * 236
    b.append(box(x, 132, 212, 92, C['violet'], r=16, alpha='16'))
    b.append(f'<circle cx="{x+26}" cy="160" r="13" fill="{C["violet"]}"/>')
    b.append(t(x + 26, 165, n, 14, '#10171a', 800, 'middle'))
    b.append(t(x + 48, 166, q, 15, weight=700))
    b.append(t(x + 20, 202, sub, 13, C['dim']))
    b.append(arrow(x + 214, 178, x + 232, 178, C['violet'], 2.5))
b.append('<rect x="984" y="132" width="176" height="92" rx="16" fill="url(#cpu)" stroke="url(#cpuS)" stroke-width="1.5"/>')
b.append(t(1072, 168, 'Load ElleKit', 16, weight=800, anchor='middle'))
b.append(t(1072, 192, 'DYLD_INSERT_LIBRARIES', 11, '#bbf7d0', anchor='middle', mono=True))
b.append(t(1072, 210, 'then the tweaks', 12, '#bbf7d0', anchor='middle'))
b.append(t(60, 250, 'Any “no”: the program starts as on a stock iOS.', 13, C['dim']))
steps = [('SpringBoard crashes', 'pink', 'with tweaks loaded'), ('ikernel counts it', 'orange', 'and notes the suspect'),
         ('Second crash', 'pink', 'SpringBoard restarts'), ('Safe mode', 'yellow', 'no tweaks until iOS restarts'),
         ('The Mac app says', 'blue', 'which tweak to remove')]
for i, (title, col, sub) in enumerate(steps):
    x = 40 + i * 226
    b.append(box(x, 290, 204, 84, C[col], r=16, alpha='16'))
    b.append(t(x + 18, 324, title, 16, weight=700))
    b.append(t(x + 18, 350, sub, 13, '#dbe7e3'))
    if i < len(steps) - 1:
        b.append(arrow(x + 206, 332, x + 222, 332, C[col], 2.5))
b.append(t(48, 400, 'Remove or update the tweak in Sileo, then restart iOS to load tweaks again.', 13, C['dim']))
open(f'{OUT}/tweaks.svg', 'w').write(svg(1200, 420, 'Loading tweaks, and safe mode',
    'With both switches on, when SpringBoard or an app starts and ElleKit and a tweak are installed and safe mode is not '
    'on, ikernel adds ElleKit to DYLD_INSERT_LIBRARIES. If SpringBoard crashes twice with tweaks, ikernel starts it '
    'without them until iOS restarts and the Mac app names the suspected tweak.', ''.join(b)))

# 9. An AI agent operates iOS (0.7, 0.8) ---------------------------------------------------
b = [t(48, 66, 'An AI agent operates iOS', 30, weight=700),
     t(48, 96, 'From your request to a tap on the device, and where you stay in charge (0.7 and 0.8).', 16, C['dim'])]
b.append(box(32, 124, 1136, 82, C['violet'], r=18, alpha='10'))
c, right = chain(52, 147, [('Your agent (Claude Code, …)', 'violet'), ('carryseed command or MCP', 'orange'),
                           ('Carryseed.app', 'pink'), ('the device’s window', 'blue'), ('iOS', 'green')], 15, 38, 34)
b.append(c)
check_fit('agent-control', right)
rows = [('It looks', 'teal', [('screen: a picture', 'teal'), ('the text on it, and where', 'teal'), ('which app is in front', 'teal'),
                              ('a frame number', 'teal')], 'text is read on the Mac'),
        ('It acts', 'orange', [('tap', 'orange'), ('swipe', 'orange'), ('drag', 'orange'), ('type', 'orange'), ('key', 'orange'),
                               ('open', 'orange'), ('rotate', 'orange'), ('hinge', 'orange'), ('wait', 'orange'),
                               ('start · stop · install', 'orange')], '')]
for i, (name, col, items, note) in enumerate(rows):
    y = 222 + i * 74
    b.append(box(32, y, 1136, 60, C[col], r=16, alpha='10'))
    b.append(t(52, y + 37, name, 16, weight=700))
    x = 160
    for label, pc in items:
        p_, w = pill(x, y + 13, label, C[pc], 13, 34)
        b.append(p_); x += w + 8
    check_fit('agent-control', x)
    if note:
        b.append(t(1150, y + 36, note, 12, C['dim'], anchor='end'))
cards = [('You see it', 'blue', ['a ring where it taps, a bar', 'that names each action']),
         ('You can stop it', 'pink', ['Stop on the bar, or', 'Command-period']),
         ('You are asked', 'yellow', ['before it pays, sends,', 'posts, deletes or resets']),
         ('Apps kept from it', 'violet', ['Passwords and Wallet', 'to begin with']),
         ('Your touch first', 'green', ['its action waits while', 'you click or type'])]
for i, (title, col, lines) in enumerate(cards):
    x = 32 + i * 229
    b.append(box(x, 380, 220, 100, C[col], r=16, alpha='16'))
    b.append(t(x + 18, 412, title, 16, weight=700))
    for j, line in enumerate(lines):
        b.append(t(x + 18, 438 + j * 20, line, 13, '#dbe7e3'))
open(f'{OUT}/agent-control.svg', 'w').write(svg(1200, 510, 'An AI agent operates iOS',
    'An agent such as Claude Code uses the carryseed command or its MCP server to reach Carryseed.app, which acts in '
    'the device’s window on iOS. It looks: a picture of the screen, the text on it and where, the app in front, a '
    'frame number. It acts: tap, swipe, drag, type, key, open, rotate, hinge, wait, start, stop, install. You see each '
    'action, can stop it, are asked before it pays, sends, posts, deletes or resets, can keep apps from it, and your '
    'own touch comes first.', ''.join(b)))

# 10. The iPhone Duo's hinge (0.8.5 to 0.8.11) ----------------------------------------------
def leaf(x, y, w, h, lit, r=10):
    fill = 'url(#ios)' if lit else '#0b1220'
    stroke = 'url(#iosS)' if lit else '#475569'
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{fill}" stroke="{stroke}" stroke-width="2"/>'

b = [t(48, 66, 'The iPhone Duo’s hinge', 30, weight=700),
     t(48, 96, 'The window opens as far as the hinge; iOS itself chooses which screen it draws on.', 16, C['dim'])]
states = [('Shut', 'under 30°', 'orange', ['iOS is on the outer screen,', '1398 × 2034.']),
          ('Part open', '30° to 149°', 'yellow', ['iOS stays on the screen it is', 'using. The other half shows', 'beside it, turned on the hinge.']),
          ('Flat', '150° and up', 'green', ['iOS is on the inner screen,', '2853 × 2007, with its wide', 'layouts.'])]
for i, (name, angle, col, lines) in enumerate(states):
    x = 32 + i * 384
    b.append(box(x, 124, 368, 196, C[col], r=18, alpha='10'))
    b.append(t(x + 22, 158, name, 20, weight=800))
    b.append(t(x + 346, 158, angle, 14, C[col], 600, 'end', True))
    cx = x + 92
    if i == 0:
        b.append(leaf(cx - 36, 184, 72, 110, True))
    elif i == 1:
        b.append(leaf(cx - 58, 184, 72, 110, True))
        b.append(f'<path d="M{cx+16} 186 L{cx+56} 200 L{cx+56} 278 L{cx+16} 292 Z" fill="#0b1220" stroke="#475569" '
                 f'stroke-width="2" stroke-linejoin="round"/>')
    else:
        b.append(leaf(cx - 76, 184, 152, 110, True))
        b.append(f'<line x1="{cx}" y1="188" x2="{cx}" y2="290" stroke="#f3f7f5" stroke-opacity=".35" stroke-width="1.5" stroke-dasharray="4 5"/>')
    for j, line in enumerate(lines):
        b.append(t(x + 186, 212 + j * 22, line, 13, '#dbe7e3'))
notes = [('Opened slowly from shut', 'orange', 'the outer screen stays to about 150°'),
         ('Shut from flat', 'green', 'the inner screen stays down to about 30°'),
         ('0.8.11', 'pink', 'the screen not in use blinks on and off; the window no longer follows it')]
for i, (title, col, sub) in enumerate(notes):
    y = 340 + i * 44
    p_, w = pill(48, y, title, C[col], 13, 32)
    b.append(p_)
    b.append(t(48 + w + 14, y + 21, sub, 14, '#dbe7e3'))
open(f'{OUT}/duo-hinge.svg', 'w').write(svg(1200, 484, 'The iPhone Duo’s hinge',
    'Under 30 degrees the phone is shut and iOS is on the outer screen. From 150 degrees it is flat and iOS is on the '
    'inner screen. Between, iOS stays on the screen it is using and the window shows the other half turned on the '
    'hinge: opened slowly from shut the outer screen stays to about 150 degrees, shut from flat the inner one stays '
    'down to about 30. Since 0.8.11 the window does not follow the unused screen as iOS switches it on and off.',
    ''.join(b)))

# 11. Where a device's disk is (0.8.12, 0.8.13) ---------------------------------------------
b = [t(48, 66, 'Where a device’s disk is', 30, weight=700),
     t(48, 96, 'Its settings stay on this Mac; its disk can be in a folder you choose (0.8.12 and 0.8.13).', 16, C['dim'])]
b.append(box(32, 124, 520, 216, C['blue'], r=18, alpha='10'))
b.append(t(54, 158, 'This Mac', 20, weight=800))
b.append(t(54, 184, '~/Library/Application Support/Carryseed/Devices/<id>/', 12, C['blue'], 600, mono=True))
for j, (name, what) in enumerate([('device.plist', 'name, memory, CPUs, packages: always here'),
                                  ('data.img', 'the disk, unless you chose another place'),
                                  ('gpu/', 'the GPU’s caches, beside the disk')]):
    p_, w = pill(54, 204 + j * 42, name, C['blue'], 13, 32, mono=True, cw=128)
    b.append(p_)
    b.append(t(196, 225 + j * 42, what, 14, '#dbe7e3'))
b.append(box(648, 124, 520, 216, C['green'], r=18, alpha='10'))
b.append(t(670, 158, 'A folder you choose', 20, weight=800))
b.append(t(670, 184, '<folder>/Carryseed/<id>/', 12, C['green'], 600, mono=True))
for j, (name, what) in enumerate([('data.img', 'iOS and all the device’s apps and files'),
                                  ('gpu/', 'the GPU’s caches'),
                                  ('APFS', 'an external disk, for example')]):
    p_, w = pill(670, 204 + j * 42, name, C['green'], 13, 32, mono=True, cw=128)
    b.append(p_)
    b.append(t(812, 225 + j * 42, what, 14, '#dbe7e3'))
b.append(arrow(560, 214, 640, 214, C['yellow'], 3))
b.append(arrow(640, 258, 560, 258, C['yellow'], 3))
b.append(t(600, 198, 'Move…', 14, C['yellow'], 700, 'middle'))
facts = [('New Device > Location', 'violet', 'choose the place when you make a device'),
         ('Move…', 'yellow', 'a rename on one volume; to another, a copy with a bar and Cancel'),
         ('Storage not connected', 'orange', 'the disk is away: the device stays listed and waits')]
for i, (title, col, sub) in enumerate(facts):
    y = 360 + i * 44
    p_, w = pill(48, y, title, C[col], 13, 32)
    b.append(p_)
    b.append(t(48 + w + 14, y + 21, sub, 14, '#dbe7e3'))
open(f'{OUT}/device-storage.svg', 'w').write(svg(1200, 500, 'Where a device’s disk is',
    'A device’s settings (device.plist) are always in Carryseed’s folder on this Mac. Its disk, data.img, and the '
    'GPU’s caches are there too unless you choose a folder, on an APFS volume such as an external disk, where they '
    'go in Carryseed/<id>. New Device has a Location, Move takes a device to another place (a rename on one volume, '
    'a copy with a progress bar and Cancel to another), and while that disk is away the device says Storage not '
    'connected.', ''.join(b)))

print('ok')
