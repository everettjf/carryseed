# Carryseed：在 Apple Silicon macOS 上运行 iOS 用户态的落地方案

本文所有路径均相对本仓库根目录。`build/` 与 `work/` 不入库：构建产物在本机生成，固件由容器下载到数据卷。

当前状态（2026-12-13）：Phase 1 已完成（第 3、4、7 节），iOS 在 Mac 上以 CPU 渲染运行，有原生窗口、触控、键盘、声音和电池设置。接下来的工作见第 8 节。

## 0. 项目信息

### 0.1 名称与定位

- **名称**：Carryseed（2026-12-13 由 Pipsill 改名；GitHub 仓库 `carryseed`，应用内写作 Carryseed）。carry + seed，随身带的种子：同一份 iOS 像一粒种子，带到哪台电脑上都能种下。0.1.0 以 Pipsill 的名字发布。
- **定位**：基于 iDroid 的衍生项目，沿用其 `ikernel`、`fwprep` 与 Docker 路线，把 iOS 用户态带到桌面电脑上。
- **目标平台**：先做 Apple Silicon Mac，之后是 ARM 版 Windows 和 ARM 版 Linux（2026-12-13 定）。三者都要求 ARM 处理器：x86 电脑需要 CPU 模拟，不在本项目范围内。
- **对外表述**：名字用 Carryseed，来源写作 "based on iDroid"。不把 iDroid 用作本项目的名字。

名称查重（2026-12-13）：网页搜索无同名产品、公司或商标；GitHub 无同名仓库、用户或组织（只有一个 2023 年的个人仓库 `CarrySeeds`）；npm、PyPI 无同名包；`carryseed.com`、`.org`、`.io`、`.dev`、`.app` 无注册记录。未在 USPTO 与中国商标网正式检索，域名与 GitHub 组织尚未注册。

### 0.2 仓库形态：带上游历史，独立发展

在本仓库（带上游完整历史的 fork，`github.com/everettjf/carryseed`）里开发，今后独立发展（2026-12-13 定）。

- **协议上没有区别**：只要使用 `ikernel`、`fwprep` 的代码，Carryseed 就是 iDroid 的衍生作品，无论仓库怎么组织都要整体以 GPL-3.0-or-later 发布。
- **必须改内核**：Phase 1 已经改了 `kernel/`（`aio`、`net_dgram_write`）、`tools/fwprep`（`drawing`）和 `docker/`（电池）；Mac 上用 GPU 还要换宿主层（5.3）。这些改动与上游代码分不开。
- **历史即署名**：完整的提交记录保留了原作者信息。
- **与上游的关系**：短期内不向上游提 PR。上游的修复按需挑着合并，不追求保持同步；分歧变大后合并成本会上升，这是接受的代价。

工程约定：

- 新功能优先放新目录（如 `tools/mac-panel`），改上游已有文件时保持改动集中，便于以后挑上游的修复。
- 每个提交仍带 `Signed-off-by`（`git commit -s`），沿用仓库既有约定。

### 0.3 协议与合规

依据仓库内的 `LICENSE`、[CONTRIBUTING.md](CONTRIBUTING.md)、[TRADEMARKS.md](TRADEMARKS.md)。以下是对这些文件的理解，不是法律意见。

| 要求 | 做法 |
| --- | --- |
| 整体 GPL-3.0-or-later | 保留 `LICENSE`；每个新源文件第一行写 `SPDX-License-Identifier: GPL-3.0-or-later` |
| 保留原有版权与许可声明 | 不删改已有文件头；`gpu/patches/`、`gpu/bundle/compat/` 与 `tools/fwprep/aea/` 保持各自的许可 |
| 标明修改 | README 写明基于 iDroid、改了什么及日期；提交历史作为补充 |
| 发布二进制时提供源码 | 发布 App 或镜像时，同时公开对应版本的完整源码 |
| 不含 Apple 的东西 | 不提交固件、从固件提取或反汇编的任何内容、密钥与证书；不拷贝 Apple 的开源代码，只阅读后净室重写 |
| 商标条款 | 改动过的版本不得使用 iDroid 的名字和图标，也不得使用包名 `dev.idroid.panel` |

公开发布前要完成的改名：

- README、网站与文档中作为项目名出现的 iDroid。
- 若发布 Android 应用：应用名、包名、图标和启动画面，位置见 [TRADEMARKS.md](TRADEMARKS.md) 的表格。只发布 Mac 端时不涉及。

只在本地使用时，以上改名都不是必须的。

## 1. 架构选型

### 1.1 为什么不把 `ikernel` 移植成原生 macOS 进程

`ikernel` 是静态 arm64 Linux 二进制。移植为 macOS 用户态进程有三个硬阻塞：

1. **虚拟地址空间冲突**：guest 需要的地址区间和 commpage 地址，在 macOS 进程里已被宿主自己的 shared cache、主程序和真 commpage 占用。
2. **代码签名与 W^X**：不关 SIP/AMFI 时，`fwprep` 改写过的 shared cache 不能以可执行方式文件映射；改用匿名 JIT 内存则各 daemon 无法共享物理页。
3. **`svc #0x80` 同号**：macOS 没有 `seccomp`，这条指令本身就是宿主的系统调用，漏拦一条就直接穿透到宿主 XNU。

### 1.2 `ikernel` 必须跑在 Linux 里吗

原理上不必须：`ikernel` 的本质是拦住 iOS 程序的系统调用并代替 XNU 应答。但现有代码的拦截方式和宿主层是照着 Linux 写的：

- **拦截**：用 `seccomp` 捕获 guest 的 `svc #0x80`。
- **进程模型**：每个 iOS 进程是一个 Linux 进程（`fork`），共享状态放在一块共享内存里。
- **内核接口**：`memfd`、`pidfd`、`/proc`，以及控制 PAC 密钥的 `prctl`。
- **地址空间**：guest 占用固定的地址区间和 commpage 地址。

因此在 macOS 上只有两条路：把 Linux 带上（VM，本方案 Phase 1），或者换掉拦截方式和宿主层（Hypervisor.framework，见 5.3）。

### 1.3 选定方案：arm64 Linux VM + 仓库现有 Docker 路线

仓库已官方支持在 Apple Silicon Mac 的 Docker VM 里运行（[Dockerfile](Dockerfile)、[docker-compose.yml](docker-compose.yml)、[docker/entrypoint.sh](docker/entrypoint.sh)，README "Running in Docker"）。本方案直接以它为底座：

- **构建**：镜像内用 gcc 原生编 `ikernel`、用 Go 编 `fwprep`，不需要 NDK。
- **固件**：入口脚本自动下载所需 IPSW 成员，或使用放进数据卷的本地 IPSW，然后跑 `fwprep install`。
- **存储**：rootfs 位于 named volume（VM 内 ext4），不经过 virtiofs，大小写、链接和 socket 语义都正确。
- **前后端解耦**：面板链路 `27042`、音频链路 `27043` 是 TCP，compose 已映射到宿主 `127.0.0.1`；另有 `8080` 网页交互面板。

在这个底座上，Phase 1 实际新增的是：macOS 原生客户端 `mac-panel`、三处内核与固件准备的修复（见第 7 节 M1、M2）、容器里的电池上报。GPU 加速仍是待调研项（Phase 2，见第 5 节）。

```text
┌──────────────────────────────────────────────────────────────────────┐
│ macOS 宿主 (Apple Silicon)                                            │
│   浏览器  http://127.0.0.1:8080      网页面板（已有）                   │
│   tools/panel.py                     截屏/触控/按键冒烟（已有）          │
│   tools/mac-panel（新增）             AppKit 窗口 + 音频播放 + 设置       │
│        ├── 127.0.0.1:27042  面板链路（kernel/hostlink.h）              │
│        ├── 127.0.0.1:27043  音频链路                                   │
│        └── 127.0.0.1:8080   /api/battery（电池设置）                   │
├──────────────────────────────────────────────────────────────────────┤
│ Docker VM (arm64 Linux, Virtualization.framework)                     │
│   容器 idroid：entrypoint.sh → fwprep install → ikernel /sbin/launchd  │
│   卷 idroid-data:/data   firmware/ 与 root/（VM 内 ext4）              │
└──────────────────────────────────────────────────────────────────────┘
```

---

## 2. 前置条件

| 项 | 本机现状（2026-12-13） | 新环境要做的 |
| --- | --- | --- |
| 容器运行时 | OrbStack，VM 12 核 / 15.7 GiB | 安装 OrbStack、Colima 或 Docker Desktop 之一；给 VM 至少 8 GB 内存（建议 12 GB）、6 核、约 40 GB 磁盘（保留固件时更多） |
| 固件 | 已在数据卷里 | `iPhone14,7` 与 `Watch7,1` 首次启动自动下载（约 11 GB，可续传）；也可把 `*.ipsw` 放进数据卷的 `firmware/` |
| Guest 组件 | 已构建在 `build/guest-*` | 需要 Xcode 与 iOS SDK，在 macOS 上构建（见 Step 3） |
| 内核能力 | 内核 7.2.12，VM 不暴露 PAuth，`fwprep` 已自动走 `-nopauth` | Docker VM 内核需 5.13+；PAuth 是否暴露由 `fwprep` 读 `AT_HWCAP` 自动适配，无需手动加 `-nopauth` |

设备选择：先用默认的 `iPhone14,7` 打通，它是仓库的主要目标且固件可自动下载。`iPad14,1` 属实验性，`docker/fetch-firmware.py` 不带它的下载条目，需要自备 IPSW，放到打通之后再试。

---

## 3. Phase 1：CPU 渲染闭环

### Step 1：构建镜像并首启

```sh
docker compose up --build
```

- compose 已设置 `seccomp=unconfined`、`IDROID_PANEL_BIND=0.0.0.0`（否则面板只绑容器内回环，端口映射不通）和三个端口映射。
- 首次启动依次是：下载固件、`fwprep install`、首启迁移 49 个系统 App（数分钟）。之后的启动不到一分钟。
- 额外的 `ikernel` 参数经 `IDROID_ARGS` 传入，例如排障时用 `--log trap,missing --only SpringBoard`。

**PAuth 分支**：若 VM 不暴露 PAuth，`fwprep` 自动走 `-nopauth` 重写，功能不变、启动略慢。只有启动失败时才需要跑 `spikes/p0probe.c` 排查。

### Step 2：冒烟验证

```sh
tools/panel.py shot boot.png
```

```sh
tools/panel.py swipe 0.5 0.98 0.5 0.3 shot home.png
```

再用浏览器打开 `http://127.0.0.1:8080`，确认网页面板能看到画面并响应点击。

### Step 3：Guest 组件（联网、声音、IPA 安装）

在 macOS 上构建：

```sh
scripts/build-dns.sh
```

```sh
scripts/build-audio.sh
```

```sh
scripts/build-installer.sh
```

然后取消 [docker-compose.yml](docker-compose.yml) 里三行可选挂载的注释并重启容器。入口脚本会把它们拷进 root 并执行 `fwprep job -root` 刷新 launchd 的 job 缓存（本固件的 `launchd` 只读该缓存）。

- **DNS**：Network.framework 的解析桥。网卡与默认路由由 `kernel/bsd_if.cpp` 从 Linux 的 `getifaddrs()` 取得。
- **Audio**：系统混音经 `/dev/idroid-audio` 输出到 `27043`。
- **Installer**：安装未加密的 `.ipa`，可选。

验收：Safari 能打开网页；`tools/panel.py listen` 能收到 PCM。

### Step 4：macOS 原生客户端 `tools/mac-panel`

网页面板走 MJPEG 且没有声音，适合验证；`mac-panel` 提供低延迟画面、正确的滑动惯性和音频。已完成，用法见 [tools/mac-panel/README.md](tools/mac-panel/README.md)。

实现形式：单文件 Swift（AppKit + AVAudioEngine），零第三方依赖，`tools/mac-panel/build.sh` 用 `swiftc` 编译成 `Carryseed.app`（`dev.carryseed.panel`）。

**协议**（以 [kernel/hostlink.h](kernel/hostlink.h) 为准，全部小端）：

服务端到客户端，16 字节头：

| Magic | 头部字段 | 后续 | 处理 |
| --- | --- | --- | --- |
| `IDFB` | `u32 w, u32 h, u32 seq` | `w*h*4` 字节 RGBA | 更新图层 |
| `IDPW` | `u32 on, u32 refresh_hz, u32 0` | 无 | `on=0` 黑屏；刷新率用于驱动窗口刷新 |
| `IDSR` | `u32 sensor, u32 us, u32 0` | 无 | 桌面端忽略 |

客户端到服务端，每条 20 字节：

| Magic | 字段 | 用途 |
| --- | --- | --- |
| `IDTM` | `u64 monotonic_ns, u64 0` | `mac-panel` 不发送：`ikernel` 拿它和自己的 `CLOCK_MONOTONIC` 比（`mach_time_of()`，`kernel/iokit.cpp`），那是 VM 的时钟，不是 Mac 的；不发时按到达时间算 |
| `IDTC` | `u32 finger, u32 phase(0/1/2/3), f32 x, f32 y` | 归一化 0..1 触控，原点左上 |
| `IDKY` | `u32 page, u32 usage, u32 down, u32 0` | Home / 电源 / 音量键，以及硬件键盘（HID 第 7 页） |
| `IDPT` | `u32 buttons, u32 flags, f32 x, f32 y` | 指针事件，iPad 上可用 |
| `IDCR` | `f32 dy, f32 dx, u32 0, u32 0` | 滚轮 / 表冠 |
| `IDNP` | `u32 1`，其余为 0 | 不接收 GPU 宿主自己显示的帧（仅 Phase 2 用） |

音频（`27043`）：16 字节头 `IDAU, u32 rate, u32 channels, u32 bits`，随后是交错 PCM。服务端对跟不上的客户端丢整个 IO 周期，所以客户端要有小的抖动缓冲。

**设计要点**：

- CPU 路径上限 30 FPS（`kMaxFps`）。iPhone 帧约 11.9 MB（1170×2532×4），实测吞吐见第 4 节；窗口不可见或最小化时断开面板连接（`CARRYSEED_KEEP_CONNECTED=1` 可关闭这一行为）。
- 首启迁移期间不要连接面板，进度条每帧都会走链路并拖慢迁移。
- 设备按键：标题栏右侧有一个 Device 菜单按钮（Home、电源、音量、捏合开关、安装 App、设置），菜单栏的 Device 菜单里也有；快捷键 `Cmd+H` Home、`Cmd+L` 电源、`Cmd+↑/↓` 音量。
- 触控：左键拖动为单指触控；滚轮发 `IDCR`；按住 Option 拖动，或打开 Device > Two-Finger Drag（标题栏也有开关），为双指捏合。
- 键盘：其余按键作为硬件键盘转发给 iOS。
- 两个端口都以 1 秒间隔自动重连，等待期间窗口显示状态。
- 设置窗口（`Cmd+,`）：电池电量和是否充电，见下；底部是网站、问题反馈和上游 iDroid 的链接，Help 菜单里也有。

**电池**：`ikernel` 的 `--battery-socket` 接收 40 字节的 `IDBT` 记录。容器里由 `docker/web-panel.py` 上报，状态存在数据卷的 `battery.json`，默认 100%、充电中，初值可用环境变量 `IDROID_BATTERY_PERCENT`、`IDROID_BATTERY_CHARGING` 设定。运行中经 `GET/POST http://127.0.0.1:8080/api/battery` 读写，网页面板和 `mac-panel` 的设置窗口都走这个接口。只在网页面板启用时有效。

---

## 4. 性能预期

下表是按代码和架构做的推断；实测数字在表后。

| 方面 | 相对 Android 手机 | 原因 |
| --- | --- | --- |
| CPU 密集（启动、首启迁移、`fwprep install`、App 冷启动） | 更快 | M 系列单核和多核都强于手机 SoC；VM 内 arm64 指令原生执行，没有翻译；没有手机的温控降频 |
| 系统调用密集 | 机制相同，不会更省 | 每个 `svc #0x80` 仍经 `seccomp` 陷入再由 `ikernel` 应答 |
| 缺页与 `mmap` 密集 | 略有额外成本 | VM 多一层嵌套页表 |
| 图形（动画、游戏、Watch 表盘） | 更差 | 只有 CPU 渲染；面板链路上限 30 FPS（`kMaxFps`）；每帧整幅 RGBA 走 TCP；依赖 Metal 的内容无法运行 |

**实测**（2026-12-13，OrbStack 2 上的 Docker，VM 12 核 / 15.7 GiB，内核 7.2.12，iPhone14,7 画面 1170×2532，CPU 渲染）：

| 项目 | 结果 | 测法 |
| --- | --- | --- |
| 启动到主屏幕（Data 卷已迁移过） | 7–9 秒（两次：9.1、6.6） | 从 `docker-compose up -d` 起计时，到面板链路送出第一幅主屏幕画面；面板端口在 2–3 秒时已可连接 |
| 首次启动（全新 Data 卷，含 49 个系统 App 迁移） | 约 2 分钟 | 同上，只测过一次 |
| 空闲占用 | CPU 约 2%，内存 1.7 GiB，约 1700 个线程 | 主屏幕静置 20 秒后 `docker stats` |
| 界面帧率 | 滑动时 29–30 FPS，即 `kMaxFps` 上限 | 设置列表上下滑动 4 秒收到 98 帧（其中约 2.4 秒在动），`mac-panel` 标题栏读数 29 |
| 滑动时 CPU | 约 3.8 个核 | 同一次滑动期间容器 cgroup 的 `cpu.stat` |
| 面板链路吞吐 | 滑动时 330–355 MB/s，没有丢帧迹象 | 每帧 11.85 MB 未压缩 RGBA；在 macOS 侧经 OrbStack 端口转发读 `27142` |
| `net_dgram_write` 的额外开销 | 每次 `write` 多一次 `getsockopt`，约 0.2 微秒 | 容器内对非套接字 fd 连续调用一百万次取平均；与一次 `seccomp` 陷入相比可忽略 |

iPhone 一帧实际是 11.85 MB（1170×2532×4），不是先前估的 4.5 MB；30 FPS 时链路要承受约 355 MB/s，本机回环转发够用。

结论：Phase 1 的 Mac 是一台"CPU 很快、没有 GPU"的设备。日常界面应当可用，图形要超过手机取决于第 5 节。

---

## 5. Phase 2：GPU 加速（已完成：路线 A，见第 8 节 0.2.x 与 0.3）

> 2026-12-14 选定路线 A：保留 Linux VM，换成 libkrun（Hypervisor.framework），客体内存与 `gpu-host` 共享；0.2 经 Vulkan，0.3 起直接调 Mac 的 Metal。本节保留当时的调研记录。

### 5.1 Mac 的 GPU 很强，为什么用不上

问题不在 GPU 本身，而在 iOS 的绘图指令送不到它那里：

- **iOS 在 VM 里，GPU 在 VM 外**：`ikernel` 需要 Linux，所以整个 iOS 用户态都在 VM 内；Mac 的 GPU 由 macOS 管理。
- **VM 内没有可用的 GPU**：Virtualization.framework 给 Linux guest 的图形设备不提供 Vulkan，而仓库现有路线（Metal 转 Vulkan，[gpu/README.md](gpu/README.md)）要求本机有 Vulkan。
- **现有 GPU 链路假设同一个内核**：`ikernel` 与 `gpu-host` 经 Unix socket 通信，`gpu-host` 用 `SCM_RIGHTS` 传文件描述符，`ikernel` 再把宿主授予的 region 以 `MAP_SHARED` 映射进 guest 进程（`kernel/gpu.cpp`）。vsock 和 TCP 既传不了文件描述符，也共享不了页，所以把 `--gpu` 扩展成网络地址并不能跨 VM 边界工作。

潜力其实比手机大：iOS 应用发出的本来就是 Metal 指令，Mac 的 GPU 原生支持 Metal，不需要像 Android 那样翻译成 Vulkan。

### 5.2 路线 A：保留 Linux VM，让内存过 VM 边界

| 做法 | 优点 | 问题 |
| --- | --- | --- |
| region 改为跨 VM 拷贝 | 实现最简单，`ikernel` 主体不动 | 每帧多一次拷贝，失去零拷贝；性能待测 |
| VM 内沿用现有 Vulkan 路线（virtio-gpu Venus） | 复用现有 `gpu-host` 与 `metal2vulkan` | Virtualization.framework 不提供，要换 hypervisor；Metal 到 Vulkan 再到 Metal，多一层翻译 |
| 宿主与 VM 之间的共享内存设备 | 最接近现有设计 | 依赖 hypervisor 能力，待查 |

除第二种外，都还需要 5.4 的 macOS GPU 宿主。

### 5.3 路线 B：去掉 Linux，改用 Hypervisor.framework

让 `ikernel` 成为 macOS 进程，iOS 的代码跑在一个不带操作系统的裸 VM 里，`svc` 一执行就陷入回 `ikernel`。

**好处**

- 1.1 的三个阻塞都消失：guest 有自己独立的地址空间；guest 内存对 macOS 只是数据，不受代码签名约束；`svc` 不会碰到宿主内核。
- VM 边界不存在了：`ikernel` 和 GPU 宿主都是普通 macOS 进程，可以照常共享内存，`ikernel` 再把这块内存直接映射进 guest。现有链路"授予一块内存、guest 映射它"的设计可以保留，画面也能零拷贝交给窗口。
- guest 可以用 16K 页，和 iOS 一致。
- 不再需要 Docker、VM 镜像和端口转发，面板与音频可以直接做进原生 App。

**代价**

- 重写 `ikernel` 的整个宿主层：陷入方式、进程与线程模型、缺页与内存管理、文件系统语义（macOS 默认卷大小写不敏感）。
- BSD 与 Mach 的应答逻辑可以保留，但这仍是一次大移植，工作量远大于路线 A 的任何一项。
- 之后要同时维护 Linux 与 macOS 两套宿主层。

**未验证**

- 每次系统调用的陷入开销相比 `seccomp` 是快还是慢。
- PAC 密钥在这种 VM 里的行为。
- "每个 iOS 进程一个宿主进程"的模型如何对应到 Hypervisor.framework 的 VM 与 vCPU。

**注意**：用了 Hypervisor.framework 并不等于自动有 GPU。它只去掉了共享内存这个最硬的阻塞，5.4 的两项仍然要做；而且前提是移植本身已经完成。

### 5.4 两条路线都要解决的事

- **macOS 上的 GPU 宿主**：仓库里的 `gpu-host` 面向 Android，后端是 Metal 转 Vulkan，显示走 Android 的缓冲区。

  **已调研**（2026-12-13，`reims-vgpu` 固定提交 `abc5591f`，只读源码，未编译运行）：
  - **能作为普通 macOS 进程运行**：它的宿主库（C ABI `reims_vgpu.h`）不依赖任何 hypervisor，上游的测试就是在同一个进程里模拟 guest 驱动。
  - **但 Mac 上的后端是 Vulkan**：经 Mesa 的 KosmicKrisp 再到 Metal（MoltenVK 不满足要求），没有直接的 Metal 后端。
  - **跨 VM 边界没有现成的传输**：上游假设宿主能直接访问 guest 内存；Mac 上的 region 是私有匿名映射，不像 Linux 那样有可传递的 memfd。
  - **可复用的部分**：本仓库的 `gpu/host/gpu-host.cpp` 已经是一个不依赖 QEMU 的宿主（代替 guest 内核扩展处理提交、门铃和完成）。要换的是 Android 专属的显示链路，以及从 `/proc/self/fd` 找 memfd 的做法。

  结论：先接上这个宿主库，Carryseed 要写的是内存同步和 Mac 窗口显示这一层；直接的 Metal 后端作为以后的优化。最小验证分三步，每步都能单独判断值不值得继续：
  1. 在 Mac 上跑上游的 `peer_tests`，确认 KosmicKrisp 能建设备、能算。
  2. 做一个拷贝版的跨 VM 宿主，单客户端、串行提交，跑 `tests/guest/metaltri.m`。
  3. 跑 `tests/guest/metalsurf.m`，接上 Mac 窗口，测每帧传输量、同步往返和延迟。

  最大的未知是双向内存一致性，比如 ring 计数器、完成状态轮询和 CPU 回读。
- **iOS 的 Metal 内容能否直接交给 Mac 的 Metal**：guest 发出的是为 iOS 编译的着色器和指令。预计大体兼容，但像素格式与特性集的差异需要实测。

### 5.5 调研顺序与取舍

1. ~~读 `reims-vgpu` 源码，回答 5.4 的第一项~~（已完成，结论见 5.4）。
2. 做一个拷贝版 region 的原型（路线 A 第一种），测出帧率和延迟，得到"最省事方案"的上限。
3. 做一个 Hypervisor.framework 的最小原型：在裸 VM 里跑一个只发几个系统调用的 arm64 程序，测陷入开销和 PAC 行为。
4. 依据以上数据在路线 A 与 B 之间选择。

取舍：只想尽快看到 iOS 在 Mac 上运行，Linux VM 加 CPU 渲染最快；目标是让 Mac 的 GPU 充分发挥，路线 B 最彻底但最贵。在调研完成前，`Watch7,1` 的表盘和重度 3D 应用不在范围内。

---

## 6. 排障速查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 首启很慢 | 新 Data 卷迁移 49 个系统 App | 正常；期间不要连接面板客户端 |
| 启动慢或某进程无响应 | daemon 死锁或反复崩溃 | 查日志里的 watchdog（10/60/240/300 秒）；对卡住的宿主 PID 发 `kill -30` 导出 guest 线程栈 |
| 看不到 guest 日志 | 默认不转发 guest `stderr` 与 `os_log` | `IDROID_ARGS="--log trap --only 进程名 --guest-env OS_ACTIVITY_DT_MODE=1"` |
| 宿主连不上 `27042` | 面板只绑了容器内回环 | 确认 `IDROID_PANEL_BIND=0.0.0.0`（compose 已设） |
| `tools/panel.py` 截到的是别的系统 | 宿主的 `27042`/`27043` 已被 `adb forward` 占用，容器的端口映射没有生效也不报错 | 在仓库根目录的 `.env`（不入库）里设 `IDROID_PANEL_HOST_PORT`、`IDROID_AUDIO_HOST_PORT` 换宿主端口，客户端用 `IDROID_PANEL_PORT`、`IDROID_AUDIO_PORT` 指过去 |
| SpringBoard 偶发重启（CPU 渲染） | Core Animation 异步图层路径的时序问题 | `IDROID_ARGS="--guest-env CA_DISABLE_ASYNCHRONOUS=1"`，Android App 同样这么做 |
| iPad 每 100 秒重启 SpringBoard | 缺背光驱动 | 用 `IDROID_DEVICE=iPad14,1` 让 `fwprep install` 生成 iPad 自己的 registry，不要套用手机设备树 |

---

## 7. 里程碑

- [x] **M1 首启**（2026-12-13，OrbStack，内核 7.2.12，VM 不暴露 PAuth）：`docker compose up --build` 完成固件准备并启动到主屏幕；`tools/panel.py shot` 拿到截图，网页面板可交互。首启卡在 `tzinit`，修复见 `kernel/bsd_net.cpp` 的 `net_dgram_write`。
- [x] **M2 组件**（2026-12-13）：三个 guest 组件已构建，经 `docker-compose.override.yml`（不入库）挂载，`idroid-dns`、`idroid-installd` 在运行。
  - 联网：Safari 能建立到 443 端口的连接并收到响应。
  - 声音：已验证。在"设置 > 声音与触感 > 铃声"里点铃声，`tools/panel.py listen` 8 秒内录到 6.5 秒非静音 PCM（48 kHz、双声道、16 位，峰值 25300）。此前录不到是因为音频链路同一时间只服务一个客户端，开着的 `mac-panel` 占着它。
  - `mediaplaybackd` 空转：已修复。原因是 `aio_write` 等调用未实现，返回 `ENOSYS` 后被不停重试；`kernel/bsd_aio.cpp` 同步实现了 `aio_*` 与 `lio_listio`，修复后该进程不再占 CPU。`tests/abi/aio.c` 已录制 XNU 记录，`ikernel` 在容器里的回答与之一致。
  - Safari 网页内容：已修复，apple.com 的文字和图片正常显示。原因是没有 GPU 宿主时，WebKit 的 GPU 进程经 CoreGraphics 往 IOSurface（`&w3r`，由 `kernel/iosurface.cpp` 当作线性 `w30r` 提供）里画的内容是空的（导出表面内存确认全为 0）。把全局偏好 `WebKitDebugAcceleratedDrawingEnabled` 设为 `false` 后 WebKit 改用位图后备存储。`fwprep drawing -root DIR -accelerated=false` 负责写入，`docker/entrypoint.sh` 每次启动前调用。Android 端的 CPU 渲染路径没有改，见 `KNOWN-ISSUES.md`。
- [x] **M3 原生客户端**（2026-12-13）：`tools/mac-panel` 逐项实测通过：点击、拖动滚动列表、滚轮、Home（`Cmd+H` / Device 菜单）、音量键（出现音量条）、铃声经 Mac 扬声器播放链路（客户端收到非静音 PCM 并开始播放）、硬件键盘输入（字母、数字、符号、Shift、退格、回车，在 Safari 地址栏验证）。说明：
  - 电源键（`Cmd+L`）：按键链路正常。默认准备的数据卷里 `fwprep` 写了 SpringBoard 的 `SBDontLockEver`（上游的有意设计，见 `tools/fwprep/data.go`），所以按下不锁屏、不熄屏，只用于唤醒。临时去掉该设置后实测：按下 0.23 秒内面板报告熄灭，唤醒后是锁屏界面。要保留锁屏用 `fwprep data -lockscreen`。
  - 捏合：在 Safari 的 apple.com 上实测，`mac-panel` 的双指拖动把放大的页面缩回原大小。两个入口都测过：Device > Two-Finger Drag 菜单开关，以及向窗口发送 Option 按下事件后的普通拖动。
  - 声音：点铃声后 `mac-panel` 先后打印 `Audio … playing 48000 Hz, 2 channels` 和 `Audio output: the output device is pulling sound`，即 Mac 默认输出设备（Mac mini Speakers）的渲染线程取到了非静音采样。扬声器实际出声已由人耳确认（2026-12-13）。
- [x] **M4 实测**（2026-12-13）：第 4 节已补上启动时间、界面帧率、面板链路吞吐和 `net_dgram_write` 开销的实测数字。
- [x] **M4 之后的补充**（2026-12-13）：`mac-panel` 标题栏的设备按键与捏合开关；电池电量可设（容器上报、`/api/battery`、网页面板控件、`mac-panel` 设置窗口），实测状态栏图标随设置变化。
- [x] **M5 GPU 调研**（2026-12-14）：选路线 A（Linux VM 加共享内存），0.2.0 用 Mac 的 GPU，0.3.0 改为 Metal 直连，见第 8 节。

发布相关的事项归入第 8 节的 0.1.0。

---

## 8. 版本路线图

M1–M4 完成后的方向（2026-12-13 定）。

**版本号**：第一个公开发布版是 **0.1.0**。在此之前是内部版本 0.0.x：0.0.1 是 M1–M4 的成果，0.0.2、0.0.3、0.0.4 各对应下面一个目标，三个都完成后发 0.1.0。0.2.x 改为用 Mac 的 GPU（2026-12-14 调整，见下）。之后的版本（2026-12-14 定，12-15 调整）：装 App 的改进并入 0.2.x，按 patch 版本陆续发布；0.3 Metal 直连；0.4 包管理与插件注入，照上游 #2113 用 rootless 方式（原定的 RootHide 方式往后放）。三者都已发布（2026-12-15）；0.4 之后的顺序见「之后的版本」。

顺序：

1. 0.0.2 系统 App。先摸底，GPU 调研的第一项（读 `reims-vgpu` 源码，回答 5.4 第一项）并行做，它决定有多少项能真正解决。
2. 0.0.3 安装 IPA。
3. 0.0.4 墙纸与视觉。
4. 0.1.0 发布。

### 0.0.1 Mac 上的第一次完整运行（已完成）

M1–M4 的成果：Mac 上以 CPU 渲染运行，原生窗口、触控、键盘、声音、电池设置。

### 0.0.2 系统自带 App 全部可用

目标：49 个系统 App 逐个能打开、主要功能能用。

- [x] 摸底：`scripts/app-audit.py` 经 `/dev/idroid-open-app` 逐个打开 49 个 App、截图、查崩溃，自动关掉定位弹窗。结果见 [KNOWN-ISSUES.md](KNOWN-ISSUES.md) 的 "Carryseed on the Mac"：41 能用、4 部分、4 需要 Metal 打不开。
- [x] 已知问题：电话等 App 的玻璃标签栏有黑色噪点（已修，见 0.0.4）；地图依赖 Metal（0.2 起用 Mac 的 GPU）；时区是 UTC（已修：mac-panel 把 Mac 的时区报给容器，见 tools/mac-panel/README.md）。默认不锁屏（`SBDontLockEver`，见 M3 说明）移到 0.4.x。
- [x] 已修：Journal（屏幕色域报 P3，只带 P3 图的 App 不再取不到图）；Passwords（`AppleCredentialManager` 服务，无密码设备可解锁）；Wallet（恢复 `passd`、`financed`，不再被看门狗杀掉）；Files 与预览（恢复 Spotlight 的 `searchd`，"最近项目"能显示）；`fileindexerd` 启动即断言，保持禁用。
- [x] 不修（需要 GPU，见 M5）：Apple Vision Pro、游戏、天气、测距仪；地图的地图区域。
- [x] 余项（2026-12-15 分流）：WebKit 内容随 GPU 解决；相机（0.2 起用 Mac 的摄像头或影片，0.3.1 录像可用）、定位（Mac App 提供）已做；缺的系统调用和 IOKit 接口、运动、蓝牙等移到 0.6。
- 验收：表里每个 App 有明确状态，"能用"的比例作为版本指标。

### 0.0.3 安装 IPA

- [x] 打通最小路径（已验证：`guest/hello` 的示例 App 装上并能点）：`idroid-installd` 已在运行（M2），但还没装过任何 IPA；先装一个自己编译的示例 App。
- [x] 入口：`mac-panel` 拖入、菜单 Install App…、Finder 的"打开方式"；网页面板上传（`POST /api/install`）；`scripts/install-ipa.sh --docker`。
- [ ] 兼容性清单：从开源 App 和自己编译的 App 开始（0.1.0 后继续，不阻塞发布）。移到 0.4.x，写成文档。
- 边界：App Store 的 IPA 带 FairPlay 加密，不解密无法运行；解密工具和绕过手段不进仓库（0.3 节与 `AGENTS.md`）。本版本只面向未加密的 IPA。

### 0.0.4 墙纸与视觉完整性

- [x] 墙纸：默认海报 Mercury（celosia）没有 Metal 建不出渲染协调器；CPU 合成时 PosterBoard 改走固件自己的 CollectionsPoster 分支，显示设备默认墙纸。原记录：启动日志里墙纸和小组件的扩展进程被信号 9 杀掉，且它们申请的 `&8f0` 压缩表面被拒绝（`IOSurface create refused`，`0xe00002c7`）。与 Safari 空白页同类（没有 GPU 时压缩表面没人写），先确认是哪一个原因在起作用。
- [x] 毛玻璃：CPU 渲染器取不到背景，材质改画不透明底色，弹窗有底板（"降低透明度"试过，弹窗仍无底板且栏变红，弃用）。
- [x] 控制中心：CPU 下背景画成半透明黑，模块底板画成深灰（`_Glass.controlCenter` 与 `CCUIOverlayBackgroundView` 的补丁）。
- [x] 玻璃标签栏、Dock、搜索按钮：CPU 下 `_UIViewGlass` 等玻璃材质画成 `secondarySystemBackgroundColor`，标签栏的选中胶囊不再出现黑色噪点。
- [x] 天气小组件（需要 Metal）、动画流畅度：0.2 起用 Mac 的 GPU 解决；天气预报要 FairPlay 签名，不做（见 0.2.x）。

### 0.1.0 第一个公开发布版

0.0.2–0.0.4 完成后发布。

- [x] README 写明来源与致谢、独立发展、只支持 macOS。
- [x] 完成 0.3 节其余的改名与合规项：介绍本项目的文档用 Carryseed，沿用的 iDroid 文档在开头注明。
- [x] 把开发分支合入 `main`，打标签 `v0.1.0`，在 GitHub 上建 Release，写明对应源码（2026-12-13 发布：https://github.com/everettjf/carryseed/releases/tag/v0.1.0）。
- [x] 一份面向使用者的上手说明（[docs/user-guide.md](docs/user-guide.md)）：装容器运行时、`docker compose up --build`、构建并打开 `mac-panel`。
- [x] 域名：carryseed.com（项目网站，`site/`）。
- [ ] 注册 GitHub 组织、商标检索：不阻塞 0.1.0。

### 0.2.x 用 Mac 的 GPU

2026-12-14 调整方向：只做 Mac、只走 GPU，一条路线。去掉 VZ 虚拟机、Docker 外部模式、lavapipe、QEMU 和 Android，也不再保留 CPU 渲染回退；要求 macOS 27 及以上（0.2.1）。架构见 [docs/mac-gpu.md](docs/mac-gpu.md) 与 README 的架构图。

- [x] 一个 libkrun 虚拟机（`krun-vm`，基于 Hypervisor.framework），客体内存是共享内存，`gpu-host` 也映射它；网络走 gvproxy（0.2.0）。
- [x] Metal：客体的 Metal 驱动经 `ikernel` 的 `RgfxAccelerator`、vsock 交给 Mac 上的 `gpu-host`（`reims-vgpu` + `metal2vulkan`），在 KosmicKrisp（Mesa 的 Vulkan on Metal）上跑在 Mac 的 GPU 上；屏幕直接画进 App 窗口（0.2.0）。
- [x] 视频编解码走 Mac 的 VideoToolbox（半虚拟化编解码器）（0.2.0）。
- [x] OpenGL ES：固件自带的 OpenGL ES on Metal 渲染器（0.2.3）。
- [x] 进程连 GPU 主机慢时重试，不再丢掉 GPU（ScriptWidget 编辑器发黑）（0.2.4）。
- [x] 墙纸白条：IOSurface 的 bulk attachments 跨进程保留，非预乘图层不再被当成预乘混合（移植上游 [tiann/iDroid#1605](https://github.com/tiann/iDroid/pull/1605)）（0.2.5）。
- [x] 余项（见 [KNOWN-ISSUES.md](KNOWN-ISSUES.md)）：相机录制 0.3.1 修好；定位由 Mac App 提供；天气预报要 FairPlay 签名，不做；运动等硬件移到 0.6。
- [x] 数据盘安全：App 结束时虚拟机随之关机，同一块数据盘不会被两个虚拟机同时使用（0.2.7）；每次启动先检查并修复数据盘（0.2.8）。
- [x] 用 GPU 把 49 个系统 App 重新逐个检查一遍：49 个都能打开、无崩溃；修了打开通讯录时 iOS 重启（两平面 XR10 屏幕混合）（0.2.9）。

装 App 好用（原定 0.3，2026-12-15 并入 0.2.x，分几个 patch 版本发布）。IPA 安装在 0.0.3 已经打通（拖入窗口、Command-O、Finder 打开、网页上传），Aidoku、Delta、UTM Remote、ScriptWidget 能用；这里补齐兼容性、体验和管理：


- [x] 兼容性一（0.2.9）：微信 8.0.81 能打开（#1 的 `brk` 没再出现）；QQ（exec 字符串按 XNU 排布）、Goodnotes（`memorystatus_available_memory`）修好；微博、小红书、X、Reddit、Obsidian 等 11 个解密 App 能打开；GPU 回复慢时 vsock 不再卡死所有连接（libkrun 补丁）。
- [x] Flutter（0.2.10 检查）：微博、World Clock 能打开并画出界面，没有上游记录的黑屏（tiann/iDroid#341）。
- [x] 兼容性二（0.2.11）：App 扩展注册（PluginKit 的数据容器、小组件出现在小组件库并能放到主屏，如微博）、App Group 容器（微信写入 `group.com.tencent.xin`）、App 与扩展共用钥匙串访问组，都已验证；`guest/extprobe`（`scripts/build-extprobe.sh`）是带小组件的探针 App，可重复检查。更新或卸载时先结束 App 及其扩展的进程，不再继续跑旧版本。
- [x] 体验（0.2.9）：多个 IPA 排队安装、显示进度；上传前检查 FairPlay 加密（`LC_ENCRYPTION_INFO` 的 `cryptid`），直接说明"App Store 的加密包无法运行"，不再装完才崩；失败时给出具体原因。
- [x] 管理：Mac App 的菜单里列出已装的 App，能卸载（0.2.9）；覆盖安装即更新，数据容器保留（0.2.10 验证）。
- [x] 原子安装：安装失败时回滚，不留半装的 App（安装日志 `.install.plist`，上游 #759）；卸载时同时清掉 LaunchServices 里的记录（0.2.9）。
- [x] iOS 正常关机（0.2.10）：Mac App 退出时，`vm/init` 经 `idroid-installd` 调 `reboot3(RB_HALT)`，launchd 按 iOS 自己的流程停掉服务再 `reboot()`，约 7 秒；超过 8 秒才退回到 Linux 的 TERM/KILL。为此 ikernel 补了 `proc_terminate`（launchd 停服务用的调用，之前未实现，launchd 等不到服务退出）和 `EVFILT_SIGNAL`（libdispatch 的信号源）。
- 边界不变：只面向未加密的 IPA；解密工具和绕过手段不进仓库。

### 0.3 Metal 直连

方案、里程碑和风险见 [docs/metal-backend-plan.md](docs/metal-backend-plan.md)：在 reims-vgpu 里新写 `MetalPlatform`，直接调 Mac 的 Metal，取代 metal2vulkan 与 KosmicKrisp 的两次翻译；iOS、协议、ikernel 不变。

- [x] 可行性（2026-12-14）：协议传的就是 Metal 调用和 iOS 的 metallib；reims-vgpu 的核心对一个照着 Metal 定义的 `Platform` trait 泛型；iOS 编译的 metallib 在 macOS 的 Metal 上能直接加载并算对。
- [x] M0 基准数据（`tools/mac-gpu-bench.py`）、M1 compute 原型、M2 进主屏幕、M3 显示与性能、M4 补齐功能并逐个 App 对比（49 个系统 App 和 13 个装的 App 两个后端都能打开；相机、照片、地图、Safari 在 Mac App 里实测），0.3.0 发布（2026-12-15）。
- [x] 发布时 Metal 为默认，Vulkan 保留一个小版本作备用（`defaults write dev.carryseed.panel GPUBackend vulkan`）。
- [x] 之后连同 Mesa、KosmicKrisp、Vulkan loader 一起删掉（0.3.1：应用只带 Metal 后端）。
- [x] 录像：0.3.1 上 8 次录像都由 Mac 的编码器编码，照片里能播放。
- [x] iOS 锁屏时从 Mac 的菜单打开 App 不出现（0.3.1）：idroid-installd 改用 FrontBoard 的解锁选项打开，像手机上从外部打开 App 一样先解锁。
- [x] Safari 网页里播放视频几秒后 backboardd 自己 abort、主屏幕重启（0.3.1）：Core Animation 在 IOKit 里找到为 cameracaptured 放的设备缩放器（AppleM2ScalerCSCDriver），把缩放的视频帧交给它，打不开就 abort。ikernel 现在只让被告知是真机的程序（cameracaptured）看到它。
- 不走 Apple 的 ParavirtualizedGraphics：它要求客体里有 Apple 的半虚拟化 GPU 驱动，我们的 iOS 固件没有；从别的固件移植这个驱动、逆向两头的私有协议，都不符合 0.3 节的规则。

### 0.4 Sileo 包管理与插件注入（rootless，照 iDroid#2113；0.4.0 于 2026-12-15 发布）

2026-12-15 定：照上游 [tiann/iDroid#2113](https://github.com/tiann/iDroid/pull/2113)（#1381 的后续，未合并）的 rootless 方式做，包管理和插件注入都在 0.4，原定的 RootHide 方式往后放。两个开关，都默认关闭：先开 Sileo（包管理），再单独开插件注入；安全启动时都跳过。关掉开关下次冷启动生效，已装的包和图标保留。

这里不需要越狱：内核是自己的，没有要攻破的东西；不搬真机越狱工具和漏洞利用。插件只在本环境内使用，不专门做对付 App 越狱检测（银行、游戏反作弊等）的功能。默认软件源只放开源源。

我们与 Android 的不同：数据盘是 VM 里的 ext4，以 root 运行，没有 SELinux，所以 #2113 里绕过 SELinux 硬链接限制的 `copy_jb_link` 不需要；Android 的 Java 部分换成 fwprep（Go）和 Mac App（Swift）。

- [x] 内核（照搬 #2113）：`#!` 脚本执行（dpkg 维护脚本需要）、`LOCAL_PEERPID`（installd 核实调用者）、`set_guest_mode` 的权限位修正、`/var/jb/var/mobile` 归 mobile、`kern.idroid.packages`、`--sileo` 与 `--tweaks`、开启时 PATH 加上 `/var/jb`。连同 #2113 的测试：`pathtest`、`pkgspawntest`、`socktest`、`xattrtest` 通过；guest 的 `installtxn` 通过，`bootfixes` 里 #2113 加的两项通过（`multi-spawn` 一项要 `/usr/local/bin/hello`，VM 的根里没有，与此无关）。
- [x] 另修：`utimes`/`futimes` 把 Darwin `timeval` 的 32 位 `tv_usec` 当 64 位读，填充里的垃圾让 Linux 报 EINVAL，dpkg 解包时 "error setting timestamps"。现按 32 位读，超范围的微秒按 XNU 进位；新 ABI 测试 `tests/abi/utimes.c`，ikernel 与 Mac 的 XNU 记录一致。
- [x] bootstrap：`fwprep jb`（Go，取代 #2113 的 `SileoBootstrap.java`，`jb_test.go`）。Procursus rootless bootstrap 1900 与 Sileo 2.5.1 在第一次开着开关启动时下载到数据盘（`/data/cache/packages`），按 #2113 固定 SHA-256，不随 App 分发；只在第一次解压（中断可续），之后只刷新我们管理的替身（uicache、sbreload、launchctl、ldrestart、reboot、giveMeRoot），用户删掉的包不恢复；补虚拟包（firmware、cy+os.ios 等，带空文件清单免得 dpkg 警告）。VM 镜像加了 `zstd`。
- [x] 托管替身用 dpkg 本地 diversion（`Library/dpkg/diversions`）：升级 uikittools 或 Sileo 自更新时，包里的 uicache、giveMeRoot 等装到 `.distrib`，不覆盖我们的替身（实测 dpkg 重装 uikittools 后 uicache 仍是替身）。Sileo 源列表里的数字是「已装几个」，不是总包数，Chariz、Havoc 显示 0 正常。
- [x] guest：`idroid-installd` 的 `/var/jb` 同步（`jb_sync.h`）、`pkg_spawn.h`、`idroid-pkgclient`，进 rootfs，entrypoint 每次启动复制到 `/usr/libexec`。
- [x] 插件注入：ikernel 给 SpringBoard 和 App 加 ElleKit / TweakInject 的 `DYLD_INSERT_LIBRARIES`（有插件 dylib 才加；`_SafeMode`、`.eksafemode` 时不加）；只对这些进程放宽 `csops` 报的签名状态。
- [x] 安全模式：注入的 SpringBoard 连续崩两次，第三次不注入；从崩溃栈找出插件（测试 dylib 被准确认出），Mac App 在主窗口弹出表单（sheet，不阻塞与 VM 的连接），可直接重启 iOS。
- [x] Mac App：Settings 新增 Packages 页，两个开关和确认框，默认关；开关经 krun-vm 的 `CARRYSEED_PACKAGES` → 内核命令行 `carryseed.packages=` → `vm/init` → entrypoint 给 ikernel 加参数，iOS 重启生效。`GET /api/packages` 报告实际状态、出错原因与安全模式。
- [x] 许可证：Sileo、Procursus 与各包都在用户打开开关时从上游下载，二进制不进仓库也不进 App；默认源只有 Procursus、Chariz、Havoc（与 #2113 相同）。
- [x] 验收（真正的 Carryseed.app，数据盘用 APFS 克隆）：Sileo 打开、Featured 加载；装 `tree`、`debianutils` 5.17→5.19 与 `uikittools` 升级、卸载 `tree`；加 ElleKit 源与 0xilis 源，装 ElleKit 1.2 与 Dotless，Sileo 的 Reboot Device 后主屏页点消失（SpringBoard 映射里有注入库），关掉注入冷启动后页点回来、映射里没有；故意崩溃的插件触发安全模式并点名；关掉 Sileo 冷启动，没有 `pkgd.sock`、dpkg status 的 SHA-256 不变、SpringBoard 不注入。
- [x] 回归（开关默认关）：49 个系统 App 都打开、无崩溃；Reddit、Runestone、Obsidian、X 四个 IPA 装上并打开。NewTerm 3 beta 能开 zsh（#2113 里的 `Exec format error` 这里没有）。
- [x] 另修：ikernel 加 `kern.ngroups`（16，与 XNU 一致，新 ABI 测试 `tests/abi/ngroups.c`）。Darwin 的 `sysconf(_SC_NGROUPS_MAX)` 读它，apt 降权到 `_apt` 前用它分配组列表，之前 sysctl 失败让 apt 崩溃（`std::bad_alloc`）；Sileo 传 `APT::Sandbox::User=root` 所以没碰到，命令行 apt 会。fwprep 写 `/var/jb/etc/zshenv`（没有包拥有它，用户改过的不动）：App 继承的 PATH 没有 `/var/jb`，zsh 首次设置脚本先于 zprofile 运行，找不到 `rm`。
- [x] DNS：`idroid-dns` 之前对 A 以外的问题一律答「没有记录」（存在的 SRV、TXT、MX 也查不到，不存在的名字也不报 NXDOMAIN）。现在 ikernel 加 `net.idroid.dnsquery`，把原样的查询发给 VM 的 DNS 服务器、原样带回回答；AAAA、SVCB、HTTPS 仍答空（guest 没有 IPv6 和 QUIC）。实测 jabber.org 的 SRV、google.com 的 TXT、gmail.com 的 MX 都能查到，不存在的名字回 NXDOMAIN，经 mDNSResponder 的 `DNSServiceQueryRecord` 也拿到真实 SRV。

### 之后的版本（2026-12-15 定）

0.4 之后按这个顺序。0.5 与 0.6 可以对调；先做 RootHide，因为 0.4 刚发布，用插件的人正多。

#### 0.4.x 收尾（小版本，随时发）

- [ ] 网站放上 0.4 的使用视频（视频 ID 加进 `site/src/data/videos.js`）。
- [ ] IPA 兼容性清单写成文档：已验证的 17 个装的 App，加上 0.4 测过的 NewTerm。
- [ ] 锁屏：Settings 加「启用锁屏」开关（`fwprep data -lockscreen`），默认保持现在的不锁屏（`SBDontLockEver`）。
- [x] 清除 rootless（0.4.1）：之前关掉开关后 `/var/jb` 和图标都留着，没有办法彻底删掉。Packages 页加「清除 rootless…」按钮，确认框写明删什么、不动什么、不能撤销；下次 iOS 重启时执行，完成后回到未开启。
  - iOS 启动前：`fwprep jb -remove` 删掉 `/var/jb`（包、插件、Sileo 与软件源、dpkg 数据库）、根目录的 `/bin/sh` 链接、安装中断标记与安全模式文件，以及下载缓存 `/data/cache/packages`。先改名移走再删，中途断电下次接着删。
  - iOS 启动后：`idroid-installd` 的图标同步在开关关了但登记表不空时再跑一次，注销包里的 App（Sileo、NewTerm 等）并删掉它们的数据容器（现在 `registerJBApps` 只在开关开着时运行）。
  - 不动：装的 IPA 及其数据、系统 App、iOS 设置。插件运行时写在 `/var/mobile/Library/Preferences` 的设置文件不在 dpkg 清单里，无法可靠归属，保留（没有插件加载就不起作用），确认框里说明。
  - 当前方式记在数据盘上，经 `/api/packages` 报告，不只存在 Mac 的偏好设置里；换数据盘或恢复备份后页面仍然正确。
  - 实现：`fwprep jb -remove`（`jb_test.go` 三项测试）、entrypoint 的 `carryseed.packages=remove`、`packages.json` 的 `installed`、`idroid-installd` 的 `removeJBApps`（复用 `-uninstall`）、Mac App 的 Remove Packages… / Keep Packages（`packagesRemove`，iOS 报告已删后自动清掉）。
  - 验收（APFS 克隆的数据盘）：开着 Sileo 时有 Sileo 与 NewTerm；清除后 `/var/jb`、`.jb-removing`、`jb-apps.plist`、下载缓存、`/bin/sh` 链接都没了（debugfs 检查），两个图标消失，数据容器被清空（与卸载 IPA 相同，只留 containermanagerd 的元数据）；再开 Sileo 重新下载、能打开 Featured，NewTerm 不回来；从 Settings 的存储值走完整路径，标记在 iOS 报告后自动清掉。

#### 0.5 RootHide：按 App 开启插件（已发布）

详见下面「RootHide 方式」。

- [x] 前提：arm64e 插件在 libkrun 里能加载（RootHide 的包都是 arm64e）。0.4 验收已经证明：SpringBoard 是 arm64e 进程，只能加载 arm64e 的库，ElleKit 与 Dotless 都注入了进去。开工时用 `lipo -info` 再核实一次。
- [x] 摸底（2026-12-15）：在 APFS 克隆的数据盘上照 RootHide Bootstrap 的 `InstallBootstrap` 手工摆好 jbroot（不带它的 basebin / bootstrapd），结论是能做，没有拦路的问题。
  - 来源与许可证：RootHide 的 Procursus bootstrap（`bootstrap-1900.tar.zst`）和 Sileo（RootHide 版）在 [roothide/Bootstrap](https://github.com/roothide/Bootstrap)（MIT）仓库里，可按提交固定（试用的是 `053072440b88`，bootstrap 的 SHA-256 `420f72d1…`，sileo.deb `e85ab12f…`）；ElleKit 的 RootHide 版在 roothide.github.io 的 `debfiles/`（1.2-3，`741d3ffd…`，BSD-3-Clause）；libroothide 是 MIT，Procursus-roothide 是 0BSD，Sileo 是 BSD-4-Clause（与 0.4 一样只在用户打开时下载，不随 App 分发）。软件源：`roothide.github.io/procursus`（`iphoneos-arm64e/1900`）与 `roothide.github.io`。iOS 27 没有对应的 RootHide bootstrap，与 0.4 一样用 1900。
  - jbroot 怎么找到：全在用户态。每个装 Mach-O 的目录有 `.jbroot` 相对链接指回 jbroot，库按 `@loader_path/.jbroot/usr/lib/...` 链接；libroothide 用 `dladdr` 取 `roothideinit.dylib` 的真实路径，从中解出 `.jbroot-<16 位十六进制>`。这要 dyld 拿到解析过链接的路径（`F_GETPATH`），ikernel 已经是这样。随机值的最低字节必须是其余 7 字节的异或（libroothide 的 `is_jbrand_value`），不然断言失败。
  - 实测结果：ElleKit（RootHide）经 `DYLD_INSERT_LIBRARIES` 注入计算器，计算器正常打开，测试插件从 jbroot 的 `usr/lib/TweakInject` 加载（arm64e）；以 mobile 运行 RootHide 的 sh：`/` 是 jbroot、`/rootfs` 是 iOS 的根、`jbroot`/`rootfs` 命令换算正确，`dpkg-query`、`apt-config`、`dpkg --version`（`iphoneos-arm64e`）都正常。bootstrap 里的命令行工具是 arm64，库和插件是 arm64e。
  - 还没验的（实现时做）：以 root 跑 `dpkg -i`（RootHide 的 dpkg 装包时建 `.jbroot` 链接）、`prep_bootstrap.sh` 的几步（用 fwprep 做，同 0.4）、Sileo 打开与装包；Sileo 等 App 留在 jbroot 原地注册（`@loader_path` 不能挪），idroid-installd 的图标同步要另写一套，不能像 rootless 那样复制进容器；Bootstrap 的 bootstrapd 不带，若有包依赖它再看。
  - 与 rootless 不共存：Bootstrap 自己就先删 `/var/jb`，免得 `@rpath` 载错库。
- [x] 定（2026-12-15）：与 rootless 二选一，两套 dpkg 互不通用。Packages 页的包管理方式三选一（未开启 / rootless / RootHide）；选定后另一种不能选，要先用「清除」（0.4.x 做的 rootless 清除，加上同样做法的 RootHide 清除，删 jbroot）回到未开启才能改选。
- [x] 定（2026-12-15）：按 App 开启只作隔离与稳定性功能来做和宣传，不额外隐藏任何东西（0.4 的边界：不专门对付越狱检测）。
- [x] 清除 RootHide：与 0.4.x 的清除 rootless 同一做法（`fwprep jb -remove`），删 jbroot、它的第二目录（`/var/mobile/Containers/Shared/AppGroup/.jbroot-…`，放 `var`）、下载缓存与 Sileo 的图标；中途断掉下次接着删。按 App 的清单留着。
- [x] 二选一：fwprep 装一种前先查另一种，装着就拒绝；`fwprep jb -status` 报装的是哪种，`/api/packages` 的 `scheme` 带给 Mac App，Mac App 记下来，另一种在菜单里变灰。
- [x] jbroot 随机命名（16 位十六进制，最低字节为其余 7 字节的异或）。按 2026-12-15 的决定不另外隐藏：没选的 App 只是不注入，看得到 jbroot。
- [x] bootstrap：`fwprep jb -roothide` 下载 RootHide 版 Procursus bootstrap 与 Sileo（固定在 Bootstrap 的 `053072440b88`，SHA-256 同上），解到 jbroot，给每个放 Mach-O 的目录建 `.jbroot`；ElleKit 不预装，从 RootHide 源装（Sileo 搜得到）。giveMeRoot 等与 0.4 一样换成 idroid-pkgclient，dpkg diversion 保护。
- [x] dpkg 装的包不带 `.jbroot`（实测 ElleKit 的 `usr/lib/ellekit` 没有）：ikernel 的路径解析在 jbroot 里遇到不存在的 `.jbroot` 时当作指向 jbroot 的链接（`--roothide JBROOT`）。
- [x] Sileo 的图标：idroid-installd 把 Sileo.app 复制进容器，`.jbroot` 改成指向 jbroot 的绝对链接。包服务（Sileo 经 giveMeRoot 调 apt/dpkg）认 jbroot 路径。
- [x] Mac App：Packages 页的「Packages」菜单三选一（Off / Rootless / RootHide）；RootHide 时「Choose Apps…」列出 iOS 自带的 App（Home Screen 在最前）和装的 App，存进数据盘的 `/var/idroid/tweak-apps.txt`（`GET`/`POST /api/tweak-apps`）。ikernel 读 App 的 Info.plist 拿 bundle id，只给清单里的 App（及其扩展）加 ElleKit 的 injector。
- [x] 验收（2026-12-15，克隆盘）：选 RootHide 启动后 Sileo 出现、能打开、Featured 能载入；从 RootHide 源装 ElleKit 1.2-3 成功；清单里只有计算器时测试插件只进了计算器；清除后 jbroot、第二目录、下载与 Sileo 图标都没了，再选 rootless 正常，Sileo（rootless）能打开；Mac App 的测试副本（另一个 bundle id，不碰用户设置）里菜单、Choose Apps 存清单都正常。`go test`、`test_install.py` 通过。
- [x] 发布 0.5.0（2026-12-15）。之后的小版本：0.5.1 工具栏的 Settings 按钮；0.5.2 界面文字写作 RootHide；0.5.3、0.5.5 Choose Apps 列表滚动（改成 Settings 窗口上的表单和表格，原来的 `runModal` 嵌在主线程任务里卡住滚动）；0.5.4 Device > Restart SpringBoard；0.5.5 默认位置改为檀香山 Waikiki，只在选 This Mac's Location 时才向 macOS 要定位权限，退出时显示 "Stopping iOS…"；0.5.6 Choose Apps 不列主屏不显示的系统 App（`LSApplicationLaunchProhibited`、`SBIconVisibilityDefaultVisible` 为假）。
- [x] 天气（2026-12-16 复查）：位置与网络都通，请求卡在 Mescal 签名（`AMSErrorDomain` 12，要 `fairplayd` 与 SEP），仍归「不做」；上游 main 同样禁用 `fairplayd`。

#### 0.6 硬件与系统接口（0.6.0 已发布，2026-12-16）

- [x] 转屏：Device > Rotate Left / Right（⌘← / ⌘→）。iOS 收到方向（copyEvent 答当前方向，移植自上游 f2adafd），有横屏布局的 App 跟着转；窗口转画面、触摸和截图跟着转，画面比例不变。
- [ ] 摇一摇：没有 App 为摇一摇打开加速度计，iOS 走的是协处理器的手势事件，格式不公开；先不做。
- [x] 内存回收：记下 runningboardd 给每个进程的 jetsam 优先级；内存不到 20% 先回收空闲档（挂起的 App 和它的 WebKit 进程），不到 12% 再回收后台 App 和扩展。以前连开几十个 App 后内存耗尽，Safari 打不开网页。
- [x] Network.framework 常用的 socket 选项：SO_NREAD、SO_NWRITE、TCP keepalive、TCP_NOTSENT_LOWAT、TCP_CONNECTION_INFO 等，按这台 Mac 的 XNU 实现（ABI 测试 netopt）。
- [x] 蓝牙、NFC、蜂窝：48 个系统 App 摸底，没有卡在等待上的（Remote 提示开 Wi-Fi，电话提示插 SIM，都是正常提示）。
- [ ] 缺的系统调用和 IOKit 接口：`--log missing` 摸底已跑；其余高频项都是不影响使用的查询。

0.6.1（补丁，2026-12-16）：

- [x] 健身启动黑屏：重新启用（按需）healthd、fitcored 和 fitcoresessiond，健身和健康都能进入设置流程。
- [x] 地图瓦片的 4:4:4 RGB 双平面表面（`_RB4`，Metal 542）在 Mac 上包成纹理（reims-vgpu 补丁 0043）。
- [ ] 定位授权弹窗里的小地图仍是黑的，原因未明。
- [ ] Wi-Fi 显示关闭：要模拟一块 Wi-Fi 芯片（wifid 的驱动接口），单独立项。

0.6.2（补丁，2026-12-16）：

- [x] DCO 签名检查的 CI：每个 PR 的每个提交都要带 `Signed-off-by`（`.github/workflows/dco.yml`）。
- [x] locationd 重启后丢位置：web-panel 除了每次开机，还在 locationd 换了新进程时重新给它位置（内存紧张时 iOS 会重启它）。
- [ ] 定位授权弹窗里的小地图仍是黑的，已查清到这一步：地图在 GPU 上画对了（读出缓冲看得到 Apple Park），弹窗再用 VTPixelTransferSession 在 CPU 上把这张图拷到另一块缓冲去显示，拷出来是黑的。表面排序（SURFACE_ORDER）试过，不是它。下一步查这次 CPU 拷贝：源缓冲的 CPU 只读锁和目的缓冲的写回。
- [ ] 地图的卫星视图是暗的：卫星瓦片是 HEVC 单色（profile 4，4:0:0）和静态图（profile 3）两种，Mac 端不接；iOS 里没有软件 HEVC 可退。profile 3 按 Main 接的改动在 reims-vgpu 的 `mainstill-wip` 分支上，单接它看不出变化，单色那种要在 Mac 上软件解或换格式。

0.6.3（多设备的地基，2026-12-16）：

- [x] 设备目录：每台一个 `Devices/<UUID>/`（`data.img`、`vm.lock`、`gpu/`、`device.plist`），日志在 `Logs/Carryseed/<UUID>/`。
- [x] 老数据迁移：原来的 `data.img` 和 `gpu/` 整个改名搬进第一台的目录（不复制、不覆盖），中断了下次启动接着做；磁盘还被占着就不动。
- [x] 设备窗口（Window > Devices，⇧⌘2）：列表、打开、停止、复制（APFS 克隆，秒完成，不占空间）、改名、删除（放进废纸篓，先确认）、每台的 CPU 和内存。
- [x] 每台一个窗口、一套设置（相机、位置、软件包、内存等），可以同时跑几台；Dock 和 Window 菜单列出所有设备。启动前内存不够会提示，不硬拦。
- [x] 审查（agy）找出的问题已修：崩溃后虚拟机还在刷盘时不碰它的磁盘；退出过程中不再启动新虚拟机、不再装 .ipa；一台的 device.plist 坏了不影响 App 启动。
- [x] 测试：迁移真实数据的克隆；两台同时开机、各自解锁、一台开地图一台开相机；`CARRYSEED_DATA_DIR` 单设备旧模式。
- [ ] 复制出来的设备序列号相同（`tools/fwprep/registry.go` 固定），日后每台给自己的序列号。

0.6.4（Apple Watch，2026-12-16）：

- [x] 型号从 device.plist 一路传到虚拟机（krun-vm 的 carryseed.device=，vm/init 只认 iPhone14,7 和 Watch7,1）；磁盘里装的系统和型号不符就不启动。
- [x] 固件：首次启动在虚拟机里从 Apple 按需下载（约 5 GB），fwprep install 做 watchOS 根。fwprep、内核、表冠协议、watchOS 的 Metal 驱动包上游都已在树里，这次没动。
- [x] 手表窗口：352×430（@2x），表冠 = 滚轮，Home = 按表冠，加侧键；手机专用的按钮和旋转对手表关掉。新设备时可选 iPhone 或 Apple Watch。
- [x] backboardd 走 CPU 合成（--gpu-not backboardd，和上游一样）：放在 GPU 上时 Carousel 切显示状态卡住、被背光看门狗杀掉，表盘出不来。应用仍走 GPU。
- [x] 测试：从 Apple 下载安装、进表盘、应用网格、天气、表冠转动和按下、侧键、点按；手表和 iPhone 同时运行。
- [ ] 不和 iPhone 配对；没有心率、运动、手腕传感器；表壳和表带外观（上游 4d6d72d）没做。

0.6.6（iPhone Duo，2026-12-16）：

- [x] 固件：iPhone19,4（V68AP），iOS 27.2.1 / 24B91034，首次启动按需下载约 12 GB（System、OS cryptex，加上 ExclaveOS cryptex）。go-apfs 补丁读 SHA-256 以外的封印哈希（cryptex 用的）。
- [x] 共享缓存 dyld_shared_cache_arm64e_x1：内核按文件名找缓存，x1 不用手机的固定地址补丁，fwprep 对未知 UUID 的 x1 缓存打 0 个补丁。
- [x] 内核按固件报 CPU：hw.cpusubtype 和 host_info 在 x1 上报 12；回答 kern.grade_cputype（arm64 9、arm64e 12、x1 14）。没有它 installd 把所有 App 判为不兼容，SpringBoard 弹"需要更新"。
- [x] ExclaveOS cryptex：SILManager 从里面读相机、麦克风指示灯的清单；没有它 QuartzCore 抛 CASecureIndicatorLayerInvalidName，SpringBoard 起不来。
- [x] 触摸：设备树有两个触摸传感器（multi-touch 对 disp0，multi-touch2 对 dispsec），触摸屏取外屏的 LocationID 和主屏的 displayUUID，backboardd 才把触摸送到外屏。
- [x] 相机按设备的 target type 找采集配置，找不到就不带相机启动；数据盘只保留真有 APFS 容器的镜像。
- [x] Mac 端：新设备可选 iPhone Duo，窗口 1398×2034（@3x）；设置页写的是正在设置的那台设备。
- [x] 测试：从 Apple 下载安装、锁屏、主屏（宽布局、侧边 Dock）、打开地图和设置、点按、返回、滚动。
- [ ] 内屏（dispsec 1878×2670）、铰链和姿态（合上、半开、打开）；相机。

0.6.7（iPad，2026-12-16）：

- [x] iPad mini 6（iPad14,1，J310AP），iPadOS 27.2.1 / 24B156。fwprep 的 iPad 部分（padFills、背光服务等）原本就在树里；从上游移植了设备和固件、GPU、J310 相机配置、单平面帧缓冲、四声道扬声器（混成立体声送到 Mac）。
- [x] iPad 的共享缓存和 iPhone 14 的不是同一份（UUID a9b5c49d… 对 2031cc2c…）：补丁按缓存 UUID 选，iPad 一份（40 处，3 处指向 iPad 自己的字符串和颜色，都对 iPad 的代码核对过），认不出的缓存一处不打；内核的合成器和计数器改动也按 UUID。
- [x] Mac 端：新设备可选 iPad，窗口 1488×2266（@2x），能左右旋转；Sileo 和插件只给 iPhone 14。
- [x] 合入 PR #7（Ryan Nair）：启动更快（libkrun 并行读盘、来宾内核跳过清零大页）、空闲省电（不再一直传屏幕画面）、屏幕支持时 120 Hz。
- [x] 测试：从 Apple 下载安装、锁屏、主屏、地图（GPU）、点按、横竖屏、声音；iPhone 14 回归（设置、地图、主屏、锁屏声音）。
- [x] iPhone 18 Pro 这一代排进 0.6.10，iPad Air 排进 0.6.11（见下）；新一代 Apple Watch 不做（2026-12-17 用户定：手表有一台就够了）。

#### 0.6.x 补丁（随时发）

- [ ] Wi-Fi 调研：wifid 要哪些驱动接口（IO80211 的 IOKit 服务、Apple80211 ioctl：开关、SSID、BSSID、信号、扫描）才能报"已连接"；先出方案和工作量，可控就排进 0.6.x。

#### 0.6.9 上游的修复，只拿真正有用的（2026-12-16 定，2026-12-17 发布）

分叉点是 2026-12-13（`bde0c02d`），之后上游合了约 490 个我们没有的改动。不整体合并，也不为了迁移而迁移：只拿能说出"修的是哪个 App 或哪个具体问题"、而且读代码确认缺陷在我们这里还在的。每批一个提交，提交说明里列出上游的提交号。下面每一项都读过上游的改动、PR 说明和我们对应位置的代码；没有一项在 Carryseed 上实测过，上游的验证都来自 Android 设备。

第一批，小而确定（已拿）。在设备上对照过的：俄语键盘在 0.6.8 打到第三个字母卡死，0.6.9 不卡；关机再取消不再要密码；`./Payload/` 写法的 IPA 能装能开。其余的靠编译、单元测试和启动回归，没有逐个复现原故障：

- [x] #1334：非英文键盘打几个字母就卡死，重启 iOS 才恢复（commpage 的 quiescent 计数器）。
- [x] #1585、#1755、#1748：IOKit 查询和两类内核对象的端口不回收，系统端口耗尽，App 崩溃时把守护进程一起带走。
- [x] #2733：HLS 视频卡住，100 秒后播放服务被看门狗杀掉（停用 `com.apple.lskdd`）。
- [x] #2015：图书打不开、导不进本地的 EPUB 和 PDF（`bookassetd` 改为按需）。
- [x] #2749：设置里点关机再取消，出现"输入密码"，而设备没有设密码。
- [x] #2494、#2493：TikTok 首次启动崩溃（挂起创建的线程、AppleKeyStore 的 43 号调用）。
- [x] #1586：每次启动在 `/private/var/dirs_cleaner` 留下 4 个目录，磁盘越用越大。
- [x] #1584：信号量在等待者醒来前被销毁，进程被 libdispatch 中止。
- [x] #1659：进程退出时别的线程接着跑，多报一次假崩溃；我们这里还可能让插件的安全模式误触发（推断）。
- [x] #2760：会扫描自身线程的 App 启动崩溃（`task_threads`；要带上 #1674 里 ipc 的两个辅助函数）。
- [x] #1950、#1735：相机 App 读曝光时长时抛异常；成员路径带 `./` 前缀的 IPA 装不上。

第二批，两个大的（已拿）。删 TV 再重启：0.6.8 的布局下会回来，0.6.9 不回来；旧数据首次启动搬一次系统 App，主屏位置、Safari 的数据、已装的 IPA 和 Sileo 都在。重签名：签名里不带权限的 IPA 能装能开，钥匙串本身没有在客体里单独验证：

- [x] #1530、#2698：删掉的自带 App 下次启动又回来。会把现有设备的 43 个系统 App 搬一次位置，先在设备副本上测，并确认 RootHide 的"选择 App"列表不受影响。
- [x] #2147：已有签名但缺钥匙串权限的 IPA 装上后登录失败。约 1300 行，上游只跑了单元测试。

先验证，属实才拿（0.6.9 没有验证完，都没拿，留着）。空转一项看过：主屏空闲时虚拟机占单核 6%–20%，没看出明显空转，但没有进客体里按进程看：

- [ ] #2084：主屏的地图小组件是否是黑的。
- [ ] #2083：允许地图定位后重启 iOS，蓝点是否还在、是否再问一次。
- [ ] #2035：Safari 下载大文件，大小是否完整。
- [ ] #2514：设备日志里有没有 PosterBoard 的 StandBy 时钟断言。
- [ ] #2167：设一张照片壁纸，日志里有没有拒绝创建 `&20h` 表面。
- [ ] #2387：进主屏几分钟后 assetsd 和 launchd 是否空转。
- [ ] #650 的余下部分：跑 Speedtest，看有没有未实现的 `recvmsg_x`、`sendmsg_x`。
- [ ] #2829、#2832：软件包自带的守护进程、tweak 注入系统守护进程。先找一个带守护进程的常用包确认有人要；两项都要改造（`fwprep job` 现在跑在 `fwprep jb` 之前，RootHide 的路径不同），#2832 上游只用替身库测过。

看过、不拿的：

- 所有 metal2vulkan、Vulkan、Adreno、Mali 的改动：我们是 Metal 直连，Mac 的 Metal 原生就能处理。
- Android App、Android 桥接（Wi-Fi、定位、麦克风、亮度、方向锁）、CI、macOS 客体（含 Firefox 多进程 #2718、Safari 下载 #2704）。
- 家庭、屏幕使用时间（#2364、#2025、#2088）：修好后只是"需要 iCloud"的登录墙，或没有数据可显示。
- #2762：放宽的是上游 #1651 加的限制，我们没有那个限制。#1651（App 的 fork 返回 EPERM）要拿的话，得先给 RootHide 放在同一目录下的 jbroot 留出例外。
- 没有观察到故障的内核改动（理论上的竞态、加固、微优化），以及 #478、#1729、#2255、#1138、#1541：证据不够或影响面太小。
- 定位授权弹窗的黑地图上游没有修（#2084 里写明根本原因未解决）。线索：先查清是哪个进程在做那次拷贝，如果它走的是地图的快照服务，照 #2084 的办法让它在进程内渲染。

#### 0.6.10 机型列表（2026-12-16 定，2026-12-17 发布）

新建设备时给用户的就是一个机型列表，每个机型能不能选由这台 Mac 的配置决定。

- [x] 机型数据表 `tools/fwprep/devices.json`：固件地址和成员、屏幕、芯片和主板标识、所属的代、能力标志。fwprep 内嵌它，虚拟机镜像和 Mac 应用各带一份副本，取代原来分散的几处。
- [x] 支持两代：`arm64e`（iPhone 14 这一代，所有 Apple 芯片的 Mac 都能跑）和 `arm64e_x1`（iPhone 18 Pro 这一代，和 Duo 同代）。
- [x] 按 Mac 决定可用：普查发现 x1 这一代的共享缓存大量使用 CSSC（约 68 万处）和 PAuth_LR 的返回指令（约 698 万处），iPhone 14 的缓存里几乎没有，内核也没有兜底。应用启动时用 `sysctl hw.optional.arm.FEAT_CSSC`、`FEAT_PAuth_LR` 问这台 Mac，没有的话这一代的机型显示为不可用并写明原因；不维护芯片名单。`CARRYSEED_FAKE_MISSING_CPU=1` 用来在开发机上看这个状态。没有在缺这两项的真机上试过。
- [x] 新机型，都是全新安装实测到主屏、能装能开 IPA：
  - iPhone 14 Plus（iPhone14,8）：共享缓存的 UUID 和 iPhone 14 不同，但大小相同、补丁位置上的代码和数据相同（每一处校验都通过），所以沿用 iPhone 14 的补丁。相机可用。Sileo 能装能开，软件包对它开放。
  - iPhone 18 Pro（iPhone19,2）、iPhone 18 Pro Max（iPhone19,3）：共用一个固件包，0 补丁启动。屏幕宽度（1206、1320）是从设备树的环境光分区宽度推出来的，实测画面没有拉伸。没有相机（同 Duo）。
- [x] 指令集普查并进 `fw/isa_census.py`。
- [ ] x1 这一代的软件包：Sileo 在 iPhone 18 Pro 上能装能开，但没验证插件能不能加载（当时软件源没刷出包列表，没装成），所以先不开放。
- [ ] iPhone 18 Pro Max 上 `gpsd` 每次启动崩溃约 15 次后停下（18 Pro 上没有）；x1 机型首次启动时 `searchd` 崩溃十几次，第二次启动不再出现。都不影响使用，原因没查清。
- [ ] 退出应用后几秒内再打开，设备不会自动启动（上一个虚拟机还没退完）。
- [ ] 以后的候选：iPhone 13 系列和 SE 3（同为 A15，27.2.1 有固件，各自要实测缓存是否同布局）、iPad mini 蜂窝版、Series 9 的其他尺寸。
- [ ] 最好有一台 M1 或 M2 实测 `arm64e` 这一代的速度，以及"不可用"的判断。

#### 0.6.11 iPad Air（2026-12-17 定，同日发布）

- [x] iPad Air 11 英寸（M4，Wi-Fi，iPad16,8）：全新安装实测到主屏，设置、Safari、地图、控制中心、旋转、装和开 IPA、重启都正常。指令集普查显示它是普通的 `arm64e` 缓存，所有 Mac 都能跑。
- [x] 共享缓存的 40 处补丁位置和 iPhone 14、iPad mini 相同，39 处校验原样通过，PosterBoard 那一处和控制中心的颜色槽用 Air 自己的地址（读它原来的指令得到，逐处校验）。
- [x] 设备树里芯片和主板标识是没有占位标记的零，改为表里有就填表里的数（M4 是 0x8132，主板 0x10）。
- [x] iPad 上打开相机会让界面重启回锁屏（iPad mini 从 0.6.7 起就这样，这次才发现）：iPadOS 相机服务的一个着色器让 Mac 的 Metal 编译服务崩溃，连带 backboardd 中止。先让 iPad 的相机服务不走 GPU，相机能打开但预览是黑的，表里把两台 iPad 标为没有相机。
- [x] 让 GPU host 处理那个着色器（`#main` 管线在 `llvm::air::upgradeAIRModule` 里崩），恢复 iPad 的相机：0.8.6 在 reims-vgpu 里拒掉这种库（补丁 0044），0.8.8 把 iPad 的相机开回。
- [ ] 没测：声音、麦克风、Mac 窗口本身的旋转（只测了 iPadOS 的横屏布局）。控制中心在这台 Wi-Fi 机型上有一个"蜂窝数据"按钮，没查 iPad mini 是否一样。
- Apple Watch Series 12 不做。

#### 0.7 AI 操作 iOS（2026-12-17 定方案，同日做完第一步并发布 0.7.0）

目标：在 Carryseed 里说一句话或给一个任务，AI 看着 iOS 的屏幕把它做完；人看得见它在做什么，随时能停。对象只是 Carryseed 里的 iOS，不碰 Mac。

**已定的取舍**

- 不接 OpenAI Skydive 的非公开接口，不用别的工具的登录凭据。
- 不依赖实时视频模型。用普通的视觉模型加 macOS 自带的语音识别，这是 Stardive 和 MiniSkydive 证明可行的路。实时视频留作以后的可选项。
- 核心是 Mac App 里的一层设备控制服务，每台设备一份。内置助手和 MCP 都是它上面的入口。
- 读屏靠文字识别加模型看图，不做无障碍树。

**0.7.0 做了什么**（用户文档 `docs/agents.md`，开发说明 `tools/mac-panel/README.md` 的 Agents 一节）

- [x] 设备控制服务 `tools/mac-panel/ControlService.swift`：Unix 套接字（只有本用户能开），一行一个 JSON 请求。每台设备有它自己的一条面板连接，只在 agent 工作时要画面，窗口那条连接不受影响。
- [x] 帧：每张不同的画面一个编号。`screen` 返回长边不超过 1568 像素的 JPEG、帧号，以及 Vision 识别出的每段文字和位置（每帧只识别一次；App 一开服务就在后台预热识别模型）。
- [x] 动作带"依据哪一帧"：目标周围的画面和那一帧不同就不执行，让调用方重看。实测：锁屏时取的帧号，解锁后再用，被拒绝。
- [x] 等画面稳定：GPU 模式下内核只在屏幕静止约 0.1 秒后才上报画面（`kernel/iokit.cpp` 的 `show_swaps`），所以"稳定"就是等到上报；之后再主动要一张当前画面，视频这类一直在动的屏幕也能得到结果，并标明没有静止。
- [x] 动作：`tap`（坐标或文字）、`press`、`swipe`、`drag`、`type`、`key`、`open`、`rotate`；只读的有 `devices`、`screen`、`apps`、`wait`。坐标按返回的图算，设备横过来时跟着换算（实测横屏游戏里按文字点按钮）。
- [x] 入口：App 包里的 `carryseed` 命令（`Contents/MacOS/carryseed`，Homebrew 会放到 PATH 上）。`carryseed mcp` 是 stdio 上的 MCP 服务；`carryseed OP KEY=VALUE` 是给脚本用的。
- [x] MCP：手写的 JSON-RPC（构建不用 SwiftPM，所以没用官方 SDK；只提供工具，代码很小），同时回答带 `initialize` 握手的旧客户端（2025-11-25 及以前）和 2026-07-28 起无握手、每个请求在 `_meta` 里带版本的新客户端。`tools/mac-panel/cli/test_mcp.py` 对着一个假的服务检查两种协议。
- [x] 开关在 Settings > Agents：看屏幕和动手各一个，默认都关；动手的要先开看的。每个动作记在 `~/Library/Logs/Carryseed/agent.log`（输入的文字只记长度）。
- [x] 验收（iPhone 14 的测试设备）：我自己经 MCP 逐步完成了改设备名、Safari 搜索、打开第三方 App 并在横屏里点按钮；Claude Code（无界面模式，Sonnet）接上后一次完成"看设置里的系统版本和机型名，再在 Safari 里搜一个词并报告第一个结果"，49 秒，中途自己拒绝了 Safari 的定位请求。没有做"每件事连续 5 次里成功 4 次"的统计，iPad 和手表上没试。

**0.7.0 没做到、留给后面的**

- [ ] 整段文字输入：`type` 走的是接在设备上的键盘（HID 按键），只有美式键盘上的字符；中文、表情不行。设备上有多种键盘语言时，打出来的可能是另一种文字（实测过俄语），`next_keyboard` 键可以切换。查过粘贴板这条路：上游的剪贴板助手要把自己的 App 切到前台才能读写粘贴板，会抢走输入框的焦点，不能用。要另找办法（例如 guest 里一个能写粘贴板的后台进程，或者直接送文字事件）。
- [x] 主屏上按文字点图标下面的名字没有反应（iOS 如此）：0.7.1 由服务端改点图标。
- [ ] HTTP 入口（只听本机、带令牌）没做，stdio 够用。
- [x] 文字识别只在英文界面上用过：0.7.1 量了中文并改了设置。键盘按键这类单个字母仍识别不全。
- [ ] 没有图标的定位能力（没有文字的图标要靠模型自己看图）。

**0.7.1（2026-12-17）：命令行补全，skill 随 App 走**

- [x] `carryseed start`（启动一台停着的设备，等到 SpringBoard 起来才回答；靠 guest 里 idroid-installd 写的 home-ready 标记，entrypoint 在每次启动前清掉它）、`stop`（关机，窗口留着；只有一台设备时关窗口会退出 App，agent 就没法再启动了）、`install file=x.ipa`（走网页面板的 `/api/install`，回答里带包名）。三个都算"动手"，也是 MCP 工具。
- [x] `screen` 多返回 `app`：前台 App 的包名，主屏和锁屏为空。idroid-installd 按需问 SpringBoard（`SBSCopyFrontmostApplicationDisplayIdentifier`），一次约 30 毫秒。先试过 FrontBoard 的 display layout monitor，没有授权拿不到内容，弃用。
- [x] 主屏上按文字点图标名字：点了没变化、且前台没有 App 时，服务端改点文字正上方的图标，并在回答里说明。只在主屏这样做，App 里的文字上方可能是别的按钮。
- [x] skill 放进 App 包：`carryseed skill` 打印，`carryseed skill install` 写到 `~/.claude/skills`、`~/.codex/skills`、`~/.cursor/skills`、`~/.gemini/skills`、`~/.agents/skills` 里本机有的那些（`for=`、`dir=` 可指定）。安装 prompt 缩成一句。各家目录来自它们的文档和第三方安装工具的表，Codex 的位置两种说法都有（`~/.codex/skills` 和 `~/.agents/skills`），所以两个都写。只实测了 Claude Code。
- [x] 文字识别：量了中文。纯中文的行本来就读得对；中英混在一行时中文会变成乱码。给识别加上语言表（中文在前，仍自动检测）后混排读对，英文页面的结果不变。韩文和别的文字混在一行仍然读错。
- [x] 评测脚本 `tests/agent/run.py`：每个任务新起一个 agent（默认 Claude Code），只给它 skill，事后按设备自己的状态判定（前台 App、屏幕文字、agent 的回答）。手动跑，不进 CI。0.7.1 上的结果（iPhone 14 测试设备，Claude Code 无界面模式，Sonnet）：7 个任务各 2 遍，14 遍里判定通过 12 遍，每遍 10 到 35 秒；没过的 2 遍任务其实做成了，是判定时文字识别把随机字母串读错一个字母，随机串改成数字后这两个任务重跑 4 遍全过。任务是：看系统版本、看机型名、计算器算乘法、备忘录新建、提醒事项新建、Safari 搜索、地图搜索。iPad 和手表没跑。
- [x] guest 里已经带上了"写粘贴板并替前台 App 预先批准这一次粘贴"的能力（0.8 的整段文字输入用），0.7.1 的 `type` 还没用它。

**0.8.0（2026-12-17）：看得见、停得下、不越界，整段文字输入**

- [x] 整段文字输入（含中文、带重音的字母、表情）：guest 里的 idroid-installd 是后台进程，带上 `com.apple.Pasteboard.background-access` 就能写通用粘贴板（上游的做法是把一个 App 切到前台去写，会抢走输入框的焦点）。Mac 侧再按 Command-V。iOS 对"别的程序复制的内容、又不是用户亲手触发的粘贴"会弹"允许粘贴"，试了两条路：给粘贴内容标上来源为前台 App（`specify-originator`），服务端不认；改用 pasted 自己的代理授权接口（`preauthorizePasteForAuditToken:…`，授权 `proxy-paste-authorization`）为前台 App 预先批准这一次的粘贴板状态，成了。`type` 的规则：美式键盘上有的字符仍逐键输入，其余整段粘贴；`paste=true` 强制粘贴（设备键盘语言不是英语时用）。会覆盖 iOS 的粘贴板，没有恢复。手表上没有这个助手，仍只能逐键。
- [x] 设备窗口上显示 AI 的动作：点的位置一个圈，滑动一条线，顶部一条"Agent：做了什么"，带 Stop 按钮。画在 Mac 窗口上，agent 拿到的画面里没有。
- [x] 停止：窗口上的 Stop，或 Device > Stop Agents（Command-句点）。之后每个动作都被拒绝并告诉 agent"用户叫停了"，直到用户点 Resume。看屏幕不受影响。不跨启动保存。
- [x] 人的触摸优先：用户在设备窗口里点、滚、打字后的 1.5 秒内，agent 的动作等着；等满 20 秒就拒绝。
- [x] 确认：agent 自己声明（动作上的 `risk` 参数，skill 和工具说明要求在付款、发送、删除前填），或者被碰的控件上的字像这类动作（英、中、日的一组词，宁可多问）。在设备窗口上弹出，默认按钮是"不允许"，两分钟没人答算不允许。Settings > Agents 里可改成每个动作都问或从不问。
- [x] 不让 AI 碰的 App：Settings > Agents 里填包名，默认是"密码"和"钱包"。这些 App 在前台时不给画面也不给文字，只许按 Home；也不许 `open`。
- [x] 评测集加了中文输入一项。0.8.0 上的结果（同一台测试设备，Claude Code，Sonnet）：8 个任务各 2 遍，16 遍里 14 遍做成，每遍 10 到 55 秒，中文那项两遍都过；另外 2 遍 agent 根本没碰到设备（一遍是评测脚本自己的权限配置拦了它用完整路径调用命令，一遍是模型服务拒绝了会话），修了脚本后重跑通过。没有一遍被确认框拦住。确认框（拒绝、允许）、Stop 和 Resume、禁用名单是用测试设备手动验证的；"人优先"只看到用户点击时动作变慢约 1 秒，没有做更严格的测量。iPad 和手表没试。
- [ ] 没做：AI 动手前给数据盘存快照（留给 1.0 的快照功能一起做）；密码框不读不回传（没有无障碍信息，分不出密码框；iOS 自己把密码显示成圆点）。
- 已知的局限：确认靠控件上的字和 agent 的声明，没有字的按钮认不出来；Mac 上的确认框挡得住 iOS 里注入的输入，挡不住同一台 Mac 上另一个能点 Mac 界面的程序。

**0.8.1（2026-12-17）**：滑动的标记原来是两个圈中间一条线，看不出从哪滑到哪。改成一颗飞过去的彗星：白色圆头，尾巴由粗到尖，颜色从头到尾是绿、蓝、紫、玫红；点击和落点是同色系的圆环。状态条的边框只在"已停止"时是橙色。

**0.8.2（2026-12-17）**：去掉"每个动作都问"（用户定：太啰嗦；选过它的回到默认）。在 iPad Air 和 iPhone Duo 上各试了一轮 agent（用户定：重点是 iPhone、iPad、iPhone Duo，手表弱一点可以）：

- iPad Air：解锁、读屏、按文字点（重复的文字报出两处让 agent 选）、主屏按标签点图标、前台 App、中文和表情粘贴输入、逐键输入、Home 键、禁用名单，都正常。从底边长滑在 App 里进的是 App 切换器，不是主屏：skill 改成回主屏一律用 Home 键。
- iPhone Duo：App 内的读屏、按文字点、滚动、Home 键、`open` 正常。
- [x] iPad：地图在前台时设备不收任何输入。**不是 bug**（2026-12-17 查清）：是地图的定位权限询问挡在前面。系统弹窗在时 Home 键和底边上滑都不起作用，iPhone（Duo）上一样（没有和真机对比过）；点弹窗上的按钮（如 Don't Allow）后一切恢复。当时点的位置没落在按钮上。skill 里补了一条：按 Home 没反应先读屏，有系统询问就先回答。
- [x] iPhone Duo：主屏的图标、翻页、锁屏上滑和系统弹的权限询问不收触摸（App 内和小组件正常）。**不是回归**：0.6.6 同样如此（当时没测到主屏点击，之前写"0.6.6 是好的"有误）。原因：SpringBoard 从 CoreMotion 读铰链姿态，我们没有铰链传感器，它判定两块屏都不是当前主屏，在外屏上盖了一层"辅助内容窗口"（SBWindowSceneAuxiliaryContentWindow），触摸全被它接走。修法：fwprep 给 Duo 的共享缓存加一条补丁，让"完全合上"这条显示策略恒生效（一条指令），外屏成为主屏。已有的 Duo 设备下次启动时自动补上。以后要做内屏和开合时，改成模拟铰链传感器并撤掉这条补丁。

**0.8.3（2026-12-17）**：机型精简（用户定）。只提供并在发版前测试六个型号：iPhone 14、iPhone 18 Pro、iPhone Duo、iPad mini、iPad Air、Apple Watch Series 9。iPhone 14 Plus 和 iPhone 18 Pro Max 在表里标 `retired`：新建设备的列表里不再出现，已有的这两种设备照常启动，但不再测试、不再修。另：skill 补了"按 Home 没反应先回答系统询问"，"iPad 地图不收输入"查清不是 bug。

之后分批发 patch 版（用户定：修好一项发一版）：
- [x] **0.8.5（2026-12-17，跳过 0.8.4）** iPhone Duo 内屏和开合：已做。除两块屏和铰链服务外还需要三样：`kern.bootargs` 里的 `display-support=3`；SpringBoard、backboardd、MobileGestaltHelper 不被告知是虚拟机（CoreMotion 在虚拟机上不打开物理 HID 传感器；MobileGestalt 的答案缓存在 Data 卷，注册表重建时清一次）；不是虚拟机后合成器输出 10 位 XR 颜色 + 8 位透明度的双平面表面，面板链路读颜色平面。Mac 端：Device > Unfold/Fold（⌥⌘F）和只在 Duo 上出现的工具栏按钮，gpu-host 的显示层跟随当前屏的尺寸，内屏画面转 90°。未做：半开姿态、`carryseed fold`、浏览器面板里内屏是侧的。原计划：上游 tiann/iDroid#2456（未合并）已做了两块屏、铰链角度（HID 传感器页 0xE4，事件类型 44）和设备状态，移植到我们的内核和 Mac 窗口；做完撤掉 `duoCodePatches` 那条"恒为合上"。
- [x] **0.8.6（2026-12-17）** iPhone Duo / 18 Pro 的相机：这一代的共享缓存里自带 Apple 的 `ISP.mediacapture`（dyld 不看磁盘上的文件），所以把 CMCapture 里的插件路径字符串改一个字（`ISH.mediacapture`，`x1ProviderPatch`），我们的采集插件装到那个名字下；采集配置里关掉照片风格渲染和对象对焦跟踪（要 ISP 出语义/分割遮罩）；18 Pro 的前置相机条目要沿 `deviceInfoBase` 链合并。另：相机服务的 OpenGL ES 着色器库没有 `air.version`，会让 Mac 的 Metal 编译服务崩溃并连带 backboardd abort（iPad 相机问题的同一根因），宿主在送编译前拒绝这种库（reims-vgpu 0044）。未做：Duo 展开后内屏预览是黑的（预览缓冲池要 `&8f0` 压缩格式；内核把它映射成 420f 会让前置和录像变绿，已回退），相机界面的文字在内屏上是侧着的。
- [x] **0.8.7（2026-12-17）** Duo 铰链的任意角度：Device > Hinge（合上 / 半开 / 展平）、工具栏 Hinge 按钮下的滑杆（0°–180°，在 0/90/180 处吸附）、`carryseed fold | unfold | hinge to=…|angle=…`。窗口把内屏画成绕中缝对折的两页（`PanelView.spread`：两个裁剪层各带一个同一 context 的 CALayerHost，透视 + 中缝阴影），跟着铰链角度走（指数跟随，τ=0.09 s），窗口绕中线变宽变窄；触摸按透视反算（`unfolded(_:)`）。窗口的缩放比例和中线单独记（`FoldScale`、`foldMiddle`），否则每次开合取整会漂一点。半开（设备状态 2）时 iOS 自己选屏，和速度、时间有关（慢慢从合上打开：外屏一直留到约 150°；一次扫到 125°–149°：直接上内屏；从展平合上：内屏留到约 30°；20° 这种“开一条缝”会来回跳，所以 30° 以下一律当合上）。内核在状态 2 不再指定屏（`hinged = -1`），面板链路跟随 iOS 点亮并绘制的那块；窗口在外屏阶段把另一半机身的背面画在左边（`PanelView.swing`）。半开时没见到应用有专门布局。滑杆的实时拖动没法用后台自动化验证（点窗口会关掉弹出面板），按钮、菜单、命令和动画中间帧验证过。
- [x] **0.8.8（2026-12-18）** iPad 相机。黑预览不是渲染问题：0.6.11 把 `devices.json` 里两台 iPad 的 `camera` 能力关掉之后，(1) `fwprep camera` 不再给 iPad Air 写采集插件读的 `D27/AVCaptureSession.plist`（`cameracaptured` 建设备失败 -12780，插件的 `open` 得 ENOENT），(2) Mac 端 `CameraLink` 不启动，流里没有帧。0.8.6 已经在 reims-vgpu 里拒掉会弄崩 Metal 编译器的着色器库，所以把能力开回即可。遗留：iPad 启动时 `cameracaptured` 会 `abort()` 一次（CoreAnimation 查不到显示，backboardd 还没起来），launchd 重新拉起后正常。
- [x] **0.8.9（2026-12-18）** M1 系列黑屏（issue #6，PR #10，G5t4r；根因由 tyyyyyyyyyyyyyyyy 在 issue 里定位）：Metal 平台的上下文 GPU 地址段写死在 [2 TiB, 3 TiB)（M6 实测可固定），M1 的 Metal 只接受 [96 GiB, 432 GiB)。gpu-host 启动时用一个小的 placement heap 探测 2 TiB 能否固定（`metal_pins_gpu_address`），不能就用 [128 GiB, 384 GiB)、每单位 256 MiB；不按芯片名字判断。`CARRYSEED_GPU_LOW_ADDRESSES=1` 可在任何 Mac 上强制低地址段。本机（M6）两条路径都验证过；没有 M1 可测。
- [x] **0.8.10（2026-12-18）** File > Devices（和 Window > Devices 同一个首页窗口，快捷键留在 Window 那项）；只有一台设备时，上次退出时它在运行就自动启动（`RunningDevices`），否则停在 Start 页。多台设备的行为不变。

- [x] **0.8.11（2026-12-18）** Duo 半开时窗口一阵一阵变黑（用户录的视频）：半开（设备状态 2）时 iOS 会把没在用的那块屏反复打开约一秒再关掉，每次画一帧黑的（`--log missing` 的 `framebuffer: display N power` 可见；内屏在用时是外屏，外屏在用时是内屏；展平静止时外屏也在被这样开关）。原来的规则是"刚打开并画了东西的屏就接管链路"，于是链路 5 秒切 5 次。现在 `shows()` 在铰链不指定屏时，正在显示的屏只要开着就不换，它被关掉才换（`display_power()`）。试过"内屏刚打开就可以接管"的不对称规则，慢慢打开时又来回跳，撤回。实测 17 段来回拖动，每次真正的转换只切一次。
- [x] **0.8.12（2026-12-18）** 新建设备可选存储位置（用户提的）：New Device 多一行 Location（默认 Carryseed 自己的文件夹，Choose… 选文件夹，记住上次选的）。device.plist 仍在 Application Support，多一个 `storage` 路径；`data.img`、`gpu/`、`vm.lock` 在 `<所选>/Carryseed/<UUID>/`。只收 APFS；卷不在时显示 Storage not connected、不能启动、也不在那个路径上建任何东西；Duplicate 的副本放在原设备旁边。
- [x] **0.8.13（2026-12-18）** 已有设备搬位置：详情里的 Move…（同 New Device 的位置菜单）。同卷是 rename；跨卷按数据段（SEEK_DATA/SEEK_HOLE）复制稀疏盘，带进度条和 Cancel，先在目标旁的 `.<id>.moving` 里做完整，再一次 rename 发布、改 device.plist，最后才清旧位置。copyfile(3) 的 COPYFILE_DATA_SPARSE 在这种文件上只有约 8 MB/s（每块都 lseek），自己写的约 800 MB/s。空间不够先提示（磁盘镜像卷的 "important usage" 可用空间读数是 0，取两个读数里大的）。
- [x] **0.8.14（2026-12-18）** M5 的 Mac 能建 iPhone 18 Pro 和 iPhone Duo（用户在推特上收到 M5 Max 的反馈）。原因不是误判：这一代系统用了 PAuth_LR（约 2100 万处 PACIBSPPC/AUTIBSPPC/RETABSPPC）和 CPA（约 470 万处 ADDPT），Apple 的芯片里只有 M6 有；M5 有 CSSC（LLVM 的 apple-m5 定义为证）。密钥关着、CPA 检查关着时它们等价于普通指令，所以 fwprep 在所有主机上把共享缓存里的换成 NOP/RET/ADD/SUB/MADD/MSUB（`plainNewer`），缓存外的程序由 ikernel 在首次陷入时整页改写，corecrypto（自检代码，不能改）逐条软件执行；ikernel 启动时各执行一条来探测有没有这两项。已有设备下次启动时补做一次（`.plain-newer` 标记）。机型表的要求降为只要 `FEAT_CSSC`。在 M6 上验证了改写后的 Duo 正常启动和使用；**没有在 M5 真机上跑过**，M5 还缺 LUT、FAMINMAX、FP8（缓存里没数到无条件使用），要等用户反馈。M1 到 M4 缺 CSSC（约 68 万处，没有一对一的普通形式），仍不支持。
- [ ] 存储位置还没实测的：实体外置盘、真实 iOS 盘跨卷搬完启动（测试机空间不够）、外置卷上的 Move to Trash、非 APFS 的提示框。
- [ ] iOS 为什么反复开关没在用的那块屏（展平静止时也有）：可能是我们少回了它等的某个通知，也可能和反复重发的设备状态有关。
- [ ] 展开时外屏淡出到内屏出现之间约 0.3 秒是黑的（iOS 自己的过渡；链路要等到 150° 或外屏关掉才换）。合上时偶尔有几帧外屏画面是侧着的（画面先到、窗口的朝向后到）。

**接下来的两个大版本（2026-12-18 用户定）**

- [ ] **0.9：Skydive**。0.7 方案里还没做的那一半：Carryseed 自己的内置助手，说一句话或给一个任务，AI 看着 iOS 的屏幕把它做完（0.7/0.8 做的是给外部 agent 用的 `carryseed` 命令和 MCP，以及看得见、能停、会问的那一层）。沿用上面已定的取舍：不接 Skydive 的非公开接口，普通视觉模型加 macOS 自带语音识别，入口建在现有的设备控制服务上。动手前要先定：用哪家模型、密钥放哪、按住说话的交互。
- [ ] **0.10：iOS tweak 开发平台**。出发点是在 Carryseed 里验证 tweak 很容易：不用真机、不用越狱，装上就能看效果，崩了有安全模式，设备可以 Duplicate 出一份随便折腾。现有的基础是 0.4/0.5 的 Sileo、ElleKit 注入、安全模式和 `--log trap` 的日志。要做的方向（未细化）：从 Mac 一条命令把编好的 tweak（.deb 或 dylib）装进设备并重载 SpringBoard 或目标 App；把 tweak 的日志和崩溃直接送回 Mac；和 Theos 之类现成工具链接上；让 agent 也能走这条路（改、装、看屏幕验证）。不做：绕过 App 的越狱检测、FairPlay、任何保护的绕过。

**当前待办（2026-12-18 整理，0.8.9 之后）**

等别人回应：

- [ ] issue #6（M1 黑屏）：已回复，等 M1 用户确认 0.8.9 后关闭；仍黑屏就按日志里 `contexts' GPU addresses from …` 一行继续查。
- [ ] PR #9（Ryan Nair，性能，75 个文件）：未回复。结论是请作者拆分：与主线冲突（`docker/entrypoint.sh`、`kernel/gpu.h`、`kernel/iokit.cpp`），补丁编号与 0044 相撞，CI 没跑；共享内存通道里 gpu-host 的 `claim_one` 用来宾可写的 32 位掩码取槽位而只有 31 个槽（第 31 位越界），`execute_shm_slot` 校验后仍按引用读共享内存；对所有机型去掉五个 CA/RenderBox 规避开关而证据只有一台 M4 Pro；多禁用 23 个守护进程；基准工具不在 PR 里。约一半没读（reims、libkrun 补丁正文和几个内核大文件），没构建。
- [ ] PR #8（PoomSmart，Mac 到 iOS 剪贴板）：未回复。结论是暂不合：与主线冲突，要把助手应用切到前台、用户自己切回去粘贴；主线已有经 `idroid-installd` 的后台粘贴（`/api/paste`），给它加一个粘贴按钮更简单；这个 PR 真正新增的是图片。

已知问题，修一项发一版（建议顺序）：

- [ ] Wi-Fi 显示已连接（上游 `kernel/wifi.cpp` 可参考）。
- [ ] Duo 内屏相机预览（`&8f0`；映射到 420f 的做法会让前置和录像变绿，已撤回），相机界面文字在内屏上是侧着的。
- [ ] 退出后几秒内重开，设备不会自动启动（上一个虚拟机还没退完）。
- [ ] 地图的卫星图；定位权限弹窗里的小地图。
- [ ] Duo 启动时 backboardd 的 ikernel 偶发 host fault（约 14 次启动见到 2 次，`pc` 在 malloc 的 tcache 里，调用链是 `iokit::load` → `add_haptics` 的 `push_back`：堆在此之前已损坏；launchd 会重新拉起 backboardd，用户看不出来）。
- [ ] iPad 启动时 `cameracaptured` `abort()` 一次（CoreAnimation 查不到显示，backboardd 还没起来），launchd 重新拉起后正常。
- [ ] iPad mini 首次启动后的那一轮里，切到前置后预览黑过一次，没复现；再遇到时带 `REIMS_VGPU_LOG=warn` 抓日志。
- [ ] 浏览器面板里 Duo 的内屏是侧着的。

没测到的：

- [x] Duo 铰链滑杆的手动拖动：用户 2026-12-18 的录像里拖动正常。
- [ ] M2 到 M5 的 GPU 地址范围没人测过，靠启动时探测兜底；0.8.9 没在 M1 上跑过。
- [ ] 半开姿态下没见到应用有专门布局，找到支持的应用再补测。

可以考虑提前：

- [ ] 自动安装更新（原排在 1.0）：现在只有提示（启动时每天查一次 GitHub 最新发布，Carryseed > Check for Updates…），安装还得 `brew upgrade` 或手动替换；一天发几个补丁版时比较麻烦。

0.9 内置助手（说话就能用）：

- [ ] App 里的助手：用户填自己的模型 key；模型用"一行一个动作"的纯文本流式回答，到一行执行一行。
- [ ] 语音：macOS 自带的语音识别，语音不离开 Mac；说出几个词就开始一轮。"停""回主屏"这类指令不经模型，直接执行。
- [ ] 快模型出动作，慢模型在后台核对任务是否完成；画面变化触发下一轮。
- [ ] 先读 Stardive（Apache-2.0，Swift）的 `Core/AgentLoop` 和 `Core/ActionModels`，能用就用（保留版权声明），只换掉它连手机的那一层。
- [ ] 说清楚：会话期间屏幕内容会发给用户所选的模型提供方；没人说话、没有动作时自动结束。

**风险和怎么先排除**

- 文字输入做不出整段输入：退路是逐键输入（已有），慢但能用；中文要先确认。动手的第一周先做这项探查。
- 文字识别对中文、小字、低对比度不够准：验收任务里加一组中文界面；不够就把原图交给模型自己看，文字清单只作辅助。
- 模型给的坐标不准：先用文字定位，其次才是模型坐标；再不够，评估本地的手机界面定位模型（先查权重的许可）。
- 首次识别要加载半分钟：App 启动后在后台预热。
- 安全靠服务端，不靠模型自觉：0.8 的确认和黑名单在 0.7 的 MCP 默认开放动手工具之前就要到位，所以 0.7 的动手工具默认关。

**不做**：操作 Mac 本身；Skydive 的非公开接口；无障碍树（只有上面的路确实不够时再议）；为了通过 App 的检测而伪装。

**参考过的项目和许可**：Stardive、MiniSkydive（Apache-2.0，可借鉴代码）；Manina（BSL 1.1）、Poki（AGPL）、AXe（GPL-3.0-only）、mobilecli（FSL）只看做法不拿代码。"依据哪一帧"的规则出自 Manina 的文档。都只读了文档，没有运行，数字是它们自己说的。

#### 1.0 稳定版

- [ ] 自动更新（如 Sparkle），不只靠 brew。
- [ ] 数据盘快照与恢复：AI 操作前先存一份，出问题能回滚（APFS 克隆，几乎不占空间）。
- [ ] KNOWN-ISSUES 里能修的修完；首次启动与整体性能打磨。

#### 以后，不阻塞版本

- GitHub 组织、商标检索（0.1.0 的余项）。

#### 不做

- 天气预报（FairPlay 签名）、Apple 账号登录、App Store 加密的 IPA、专门对付 App 越狱检测的功能。

### RootHide 方式（0.5 已做）

原定 0.4（2026-12-14），12-15 改为 rootless 先做，0.5 做完（见上）。下面是当时的设想：RootHide 的 jbroot 随机命名、只对开启插件的进程可见（ikernel 的路径解析可以直接做到），插件按 App 开启，没开启的 App 看到原厂系统。arm64e 插件能加载，0.4 已经证明（见 0.5）。

- [x] 验证原理（2026-12-13）：`ikernel` 已替 AMFI 回答 dyld"全部允许"，`--only Calculator --guest-env DYLD_INSERT_LIBRARIES=...` 把一个临时签名的测试库注入了系统计算器，构造函数成功执行。
- 许可证（2026-12-14 查）：libroothide、Bootstrap、Dopamine-roothide 是 MIT，RootHide 的 ellekit 是 BSD 风格，都与 GPL-3.0 兼容；二进制不进仓库。

### 贯穿各版本

- **GPU（M5）**：地图、相机预览、游戏、部分墙纸和动画最终都卡在没有 Metal 上。与 0.0.2 并行调研，它决定 0.0.2 和 0.0.4 有多少项能真正解决。0.2.x 已经做到：Metal 和 OpenGL ES 跑在 Mac 的 GPU 上（见上）。
- **上游**：独立发展，短期不提 PR（0.2 节）。上游修了与本项目相关的问题时按需挑着合并。
- **命名**：项目名定为 Carryseed（2026-12-13 由 Pipsill 改名，0.1.0 仍叫 Pipsill），对外以"based on iDroid"说明来源。上游 `TRADEMARKS.md` 不允许改动过的版本使用 iDroid 的名字或相近的名字，因此不叫 iDroidMac。

### 平台

只做 Mac（2026-12-16 定）。原定 Mac 之后再做 ARM Windows 与 ARM Linux（2026-12-13），现在都不做；x86 电脑要 CPU 模拟，也不在范围内。

## 9. 多设备设计：iPhone Duo、iPad、Apple Watch，多台同时运行（2026-12-16，草案，未开发）

### 9.1 调研结论

上游 iDroid（origin/main，2026-12-16）的情况：

| 设备 | 固件 | 上游现状 | 移植到 Mac 的难度 |
| --- | --- | --- | --- |
| iPad mini 6（iPad14,1，J310AP） | iPadOS 27.2.1 / 24B156，与 iPhone 同一构建；IPSW 11.1 GB，需约 50 GB | 完整：fwprep 的 `padFills`/`padAdded`、背光服务（没有它 SpringBoard 约 100 s 被看门狗杀掉）、1488×2266@326、双指缩放 | 低：内核与 fwprep 基本现成，主要是 Mac 窗口 |
| Apple Watch Series 9 41 mm（Watch7,1，N207sAP） | watchOS 27.2 / 24S118；IPSW 5.6 GB，没有 OS cryptex，需约 24 GB | 完整：`isWatch` 的 launchd 规则、跳过配对（ForceNoBuddy）、数码表冠（panel 链路 `IDCR` → IOHID 滚动）、watchOS 重链的 Metal bundle、表壳与表带 | 中：表冠和 watchOS 的 Metal bundle 要接到 Mac 的 GPU 路线上 |
| iPhone Duo（iPhone19,4，V68AP） | iOS 27.2.1 / **24B91034**（不是 24B156，共享缓存不同）；IPSW 13.4 GB | **上游没有**，从零开始 | 高：两块屏（内屏、外屏）、铰链和姿态（合上、半开、打开）、新的共享缓存补丁，还要确认这颗芯片的指令能在 Mac 的 M 系列上原生跑（`fw/isa_census.py`） |
| Mac（MacBookAir10,1） | macOS 27.2.1 / 26B131；IPSW 25.6 GB，需约 65 GB | 实验性：`macos.go` 2373 行，Aqua 桌面、鼠标、HiDPI | 中到高，但价值低：Mac 上跑 macOS 用系统自带的虚拟化更好。**建议不做** |

上游一次只能运行一个设备（`Kernel.switchTo()` 先杀掉旧设备）。限制在 Android App 的单例上，内核这一侧已经隔离好了：每个设备有自己的目录、root 和 socket，共享内存 arena 是每个 ikernel 进程树自己的 memfd，不会互相冲突。

Mac 版这一侧：

- 一台设备就是一个 VM（krun-vm + gpu-host + gvproxy，各自是独立进程），本来就互相隔离。
- 端口桥已经是 127.0.0.1 上的随机端口，VM 的 socket 也在每次启动的临时目录里。
- rootfs.img 只读挂载，多台可以共用。
- `vm.lock` 锁的是数据目录：换一个目录就能再起一台（测试用的 `CARRYSEED_DATA_DIR` 已经这样同时跑过）。
- 还要改成每台各一份的单例和全局状态：
  - `GuestVM.shared`、`HostDisplaySocket.shared`；
  - 日志路径；
  - UserDefaults 里的设置（内存、CPU、插件包、相机、位置）；
  - `vm/init` 写死的 `IDROID_DEVICE=iPhone14,7`；
  - 菜单动作默认指向唯一的窗口。
- **配对做不到**：iPhone 和 Watch 之间没有配对通道（IDS/terminus 需要虚拟的蓝牙或 Wi-Fi 链路），两边都按"没有配对"启动。Watch 单独可用，但不能和 iPhone 同步。

资源（这台 Mac 32 GB）：

- 每台的内存是 VM 内存加上 GPU 的 2 GB。iPhone 约 6 GB 加 2 GB，iPad 约 8 GB 加 2 GB，Watch 约 3 GB 加 2 GB。
- iPhone、iPad 和 Watch 同时开约需 23 GB，32 GB 的 Mac 能撑住，16 GB 的只能同时开一台。
- 磁盘按需增长，固件下载一次只装在它自己的那台设备里。

### 9.2 架构

- **设备目录**：`~/Library/Application Support/Carryseed/Devices/<UUID>/`，里面有 `data.img`、`device.plist`（名字、型号、固件、内存、CPU、插件包、相机、位置等设置）、GPU 缓存、`vm.lock` 和日志。
  - 老用户的 `data.img` 第一次启动时就地改名搬进去（同一个卷，瞬间完成），成为第一台"iPhone"。
- **一个 App 进程，多个 VM**：
  - `GuestVM` 去掉单例，按设备建实例；每台的子进程、端口桥、显示 socket 和日志都归自己。
  - 型号通过内核参数或 krun-vm 的环境变量传进 `vm/init`，再交给 `docker/entrypoint.sh` 的 `IDROID_DEVICE`。
- **固件**：
  - 每种型号第一次创建时，在那台设备的数据盘里下载。
  - 同型号再建一台，用"复制设备"：对停着的设备做 APFS 克隆（`cp -c`，几秒，几乎不占空间），不用再下载。
  - 复制时换一个序列号和 UDID（ikernel 的序列号已经可以配置）。
- **fwprep 与 ikernel**：从上游按功能挑出来移植，各自带出处，像这次的 f2adafd：
  - iPad：`b9aee5a`、`c53c65e`、`092e93f`、`b745758` 等；
  - Watch：`73a2caa`、`4d6d72d`、`d61fbb8` 等。
  - 固件表加入 iPhone19,4、iPad14,1、Watch7,1。
- **iPhone Duo（自己做）**：
  1. 从它的设备树读出两块屏和铰链的节点（只读，不进仓库）；
  2. ikernel 提供两块帧缓冲和铰链的 HID 服务（角度、姿态），按设备树和 backboardd 的实际行为来做；
  3. 为 24B91034 的共享缓存移植 `codePatches`；
  4. 先用 `fw/isa_census.py` 确认指令集。
  - 先做到在一个姿态下进主屏，再做切换。

### 9.3 界面

- **设备窗口**（Window > Devices，⇧⌘2；第一次没有设备时自动出现），左边是列表，右边是详情：
  - 每行有型号图标、名字（可改）、系统版本、状态（停止、启动中、运行中）、占用磁盘；
  - 按钮有打开、停止、复制、删除（删除前确认，说明不可恢复）、在 Finder 中显示；
  - 详情里放这台的设置：内存、CPU、插件包、相机、位置。现在 Settings 里按设备区分的项搬到这里，Settings 只留全局项（更新、日后的 MCP）。
- **添加设备**（+）：选型号 iPhone 13 mini、iPhone Duo、iPad mini、Apple Watch，然后填名字。
  - 每种型号显示下载大小、需要的磁盘和建议内存。
  - 内存不够同时运行时，提前说明。
- **每台运行中的设备一个窗口**，标题是设备名字，菜单作用于当前窗口：
  - iPhone：和现在一样；
  - iPad：更大的默认窗口，可横竖转；
  - Apple Watch：小窗口，带表壳；触控板或滚轮转表冠，点表冠是按下，按键对应侧边按钮；
  - iPhone Duo：Device > Fold，可以选合上（外屏）、半开、打开（内屏）；窗口按姿态切换画面，默认快捷键 ⌥⌘F。
- **Dock 菜单和 Window 菜单**列出所有设备，可以直接打开或切换。
- **启动前检查**：正在运行的设备加上这一台的内存，如果超过本机内存减 6 GB，提示先停掉一台。不硬拦。
- 日后的 MCP（0.7）：每个工具带一个设备参数，不带就用当前窗口的那台。

### 9.4 顺序（2026-12-16 定）

1. **0.6.2**：DCO 签名检查的 CI，以及定位弹窗的地图（地图没修好，查到的原因记在 0.6.2 下；locationd 重启丢位置修了）。
2. **0.6.3 多设备的地基**（已发布）：设备目录、老数据迁移、设备窗口、每台一个窗口、多台同时运行；这一版只有 iPhone，可以复制出第二台、第三台。
3. **0.6.4 Apple Watch**（已发布）。
4. **0.6.5**：设置页的种子在矮窗口里被工具栏挡住（已发布）。
5. **0.6.6 iPhone Duo**（已发布，先只有外屏）：上游没有，从零开始（原定 0.6.5，2026-12-16 顺延）。
6. **0.6.7 iPad**（已发布）：移植上游的 iPad mini 6（原定 0.6.4 时跳过，2026-12-16 重新排上），同时合入 PR #7。Mac guest：不做（见 9.1）。
7. **0.6.8 首页是设备库**（已发布）：见第 10 节。

## 10. 界面重设计：首页是设备库（2026-12-16 设计，0.6.8 发布）

起因：0.6.3 起可以有多台设备，但启动后看到的"设置页"仍是单设备时代的：它属于某一台设备，却画着 iPhone、iPhone Duo、iPad、Apple Watch 四张卡片，后三张写着"In Devices"，点了没反应；两台 iPhone 时也说不清首页是哪一台。新设计把"管理设备"和"使用设备"分开：首页是设备库，设备窗口只放屏幕。

### 10.1 首页（设备库）

- 一个窗口，左右两栏，样子类似 Xcode 的设备列表、虚拟机软件的主界面。
- **左栏**：
  - 顶部是小号种子 logo（约 20 px）加 "Carryseed" 字样，这是首页上唯一一直看得到的 logo；
  - 下面是 "Devices" 列表，每行是图标、名字、状态（Stopped / Running / Not set up）；
  - 窗口右上角的 **+** 新建设备。
- **右栏**：选中设备的详情。
  - 设备大图、名字、型号和系统（如 "iPhone 14 · iOS 27.2.1"）；
  - 没在运行：一个主按钮 **Start**；正在运行：**Show window**（把它的窗口拿到前面）和 **Stop**；
  - 一行小字：内存、磁盘占用；
  - 次要按钮：Settings、Rename、Duplicate、Move to Trash。
- Window > Devices 窗口取消，它的功能都并进首页。

### 10.2 没有设备时（第一次打开）

- 不显示左栏。中间是大号种子 logo、"Carryseed"、"iOS on your Mac"，下面是 **New device** 按钮和一句说明（每台设备第一次启动时从 Apple 下载它的系统）。
- 建好第一台设备后换成 10.1 的样子。
- 现在设置页的大种子和四张卡片就不要了；大 logo 只出现在这一页。

### 10.3 新建设备（弹出面板）

- 四张卡片：iPhone（iPhone 14）、iPhone Duo（合上）、iPad（iPad mini）、Apple Watch（Series 9）。
- 选中一张时显示它第一次启动要下载多少、要占多少磁盘。
- 名字自动编号（iPhone 2、iPhone 3），可以改。
- Create 后在首页选中这台，等用户点 Start 才开始下载。

### 10.4 设备窗口

- 点 Start 后这台设备开自己的窗口：只有 iOS 屏幕和顶部那排按键，不放 logo，也不再有选设备的界面。
- 两台 iPhone 就是两个窗口，标题是各自的名字。
- Device 菜单、截图、安装 App 都只作用于最前面的那个设备窗口。
- "第一次启动要下载约 11 GB"只在还没装好系统的设备上显示。

### 10.5 打开 App 时进哪里

| 情况 | 打开什么 |
| --- | --- |
| 还没有设备 | 10.2 的空白页 |
| 只有一台设备 | 直接打开它的窗口；上次退出时在运行就自动启动（0.8.10） |
| 多台设备，上次退出时有在运行的 | 把那几台的窗口重新打开，首页留在后面 |
| 多台设备，上次都没运行 | 首页，选中上次用的那台 |

另外：Window > Devices（⇧⌘2，⌘0 已被 View > Actual Size 占用）随时回到首页；File > New Device（⌘N）新建设备；Dock 图标的右键菜单列出所有设备，可以直接启动。有多台设备时，关掉最后一个设备窗口会回到首页，而不是退出。

### 10.6 其他位置的 logo

- App 图标（Dock）就是种子。
- Carryseed > About Carryseed 里显示大图标和版本号。

### 10.7 定下来的（0.6.8）

- [x] 只有一台设备时：直接打开它的窗口（省一步，和以前一样）。
- [x] 关掉设备窗口时：像以前一样停掉这台设备（后台继续跑以后再说）。
- [x] 设备窗口在 iOS 起来之前的启动页保留种子动画（它会发芽），标题换成设备自己的名字，不再有四张卡片；已经装好的设备不再提示要下载。
