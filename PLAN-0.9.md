# 0.9 方案：iOS tweak 开发平台

> 历史方案：保留 0.9 起的设计与完成记录。后续排期以[当前路线图](docs/roadmap.md)为准。

**用户 2026-12-18 的决定：** 方案可以，开工。**优先在 iPhone Duo 上开发和推广**（宣传效果更好），不是下文原先写的"先只保证 iPhone 14"。所以顺序改为：先验证 Duo 上包环境、注入和 ElleKit 的 hook 能否工作（下文"风险"第一条，原定 0.9.4 才碰），再做通路。下文"要你定的"其余几项没有单独答复，按我的建议执行：五层都做、Frida 接而不捆绑、调试器走 ikernel 内置 gdb-remote、每期带上对应的 skill 章节。

2026-12-18。依据两份调研：仓库现状盘点（文件和行号见各节）和外部工具现状（Theos、ElleKit、Frida、lldb、ipsw、现有的 AI 逆向工具）。没有写任何代码。

## 一句话

在 Mac 上用一条命令完成 tweak 开发的整个循环：**找**（逆向出要 hook 的地方）→ **写**（Theos 或单个 dylib）→ **装**（进设备并重启目标进程）→ **看**（日志、崩溃、屏幕）→ **调**（插桩、断点）。人能用，AI agent 也能用同一套命令走完全程。

和真机越狱开发比，Carryseed 的优势是现成的，方案围绕它们做：

- 不要越狱机，不要 ssh：宿主能直接读写 iOS 的文件系统（iOS 的 `/` 就是虚拟机里的 `/data/root`）。
- 不校验签名、PAC 密钥关闭、内存可写可执行（`kernel/codesign.cpp`、`kernel/bsd.cpp:1724`）：hook 不用重签指针，inline hook 直接可用。
- 共享缓存 slide 为 0（`tools/fwprep/cache.go:24`）：反汇编器里的地址就是运行时地址，不用算偏移。
- 内核是我们自己的：断点、读写内存、读线程寄存器可以直接在 ikernel 里做，不必实现 XNU 那一整套调试接口。
- 设备可以 Duplicate：试坏了删掉重来；SpringBoard 已有安全模式。
- 已有给 agent 的屏幕、点按、输入命令：装完 tweak 后 AI 能自己看效果。

## 现在缺什么（盘点结论）

已有：rootless 和 RootHide 两套环境、Sileo、ElleKit 注入 SpringBoard 和 App（`kernel/proc.cpp:429-584`）、SpringBoard 安全模式、从宿主 respring、崩溃时的寄存器和调用栈（`kernel/signals.cpp:1042`）。

缺的，按重要性：

1. **从 Mac 装 tweak 的通路**。现在 .deb 只能在 Sileo 里点着装；装包的 socket 只认 Sileo 的 giveMeRoot（`idroid-installd.m:1180`）。没有"推一个文件""在 iOS 里跑一条命令""杀掉并重开某个 App"。
2. **日志回 Mac**。来宾的 stderr、NSLog、os_log 只有用启动参数 `--log trap --only` 才进日志，且混在 vm.log 里；不能运行时开关，不能按进程看。
3. **崩溃报告**。iOS 自己的 `.ips` 不会生成（故障信号不投递给来宾）；只有 ikernel 写到 vm.log 的寄存器和栈，符号化脚本只认 iPhone 14 的缓存、不认 tweak 和 App 自己的镜像。
4. **调试**。`ptrace` 只有 `PT_DENY_ATTACH`；异常端口被忽略；跨进程只有 `mach_vm_read`；`brk` 直接让进程结束。lldb/debugserver 现在接不上。
5. **Mac 到来宾的端口**。虚拟机只有固定的几个 vsock 端口，iOS 里监听的 TCP 端口从 Mac 连不到（Frida、任何调试服务都需要）。
6. **逆向用的原版缓存**。设备里的共享缓存被改写过（PAC 指令换成普通形式、去掉了符号文件），静态工具要原版；现在只有开发树里留着。
7. **机型**。包和 tweak 只在 iPhone 14 上开放；18 Pro、Duo 上没验证过 tweak 能否加载（ElleKit 上游在 arm64e 上只测到 iOS 17）。

## 方案：五层，每层独立可用

### A. 通路（一切的基础，零内核改动）

新增 `carryseed` 子命令（CLI 和 MCP 同时有）：

| 命令 | 作用 |
| --- | --- |
| `carryseed push 本地 设备路径`、`pull` | 传文件（经虚拟机里的面板，直接写 `/data/root`） |
| `carryseed exec -- 命令…` | 在 iOS 里以 mobile 或 root 跑一条命令，返回输出和退出码 |
| `carryseed tweak install X.deb` 或 `X.dylib [X.plist]` | 装进当前环境的 TweakInject；没签名就先 ad hoc 签；按 filter plist 找出受影响的进程并重启（SpringBoard 用 respring，App 杀掉重开） |
| `carryseed tweak list`、`remove NAME` | 列出、卸载 |
| `carryseed kill 包名`、`relaunch 包名` | 结束、重开一个 App |
| `carryseed tweak setup` | 一次性准备：打开 Packages、装好 ElleKit（现在要手动在 Sileo 里装） |

做法：.deb 走已有的 root 守护进程 `idroid-installd`（真的跑 dpkg，维护脚本也执行），给它加一条只接受宿主的入口；单个 dylib 直接写文件。全部在 Settings > Agents 下加一级新权限"Develop"，默认关（它能在 iOS 里执行任意代码，比"操作屏幕"更强）。

### B. 构建：接上 Theos，不自己造

- Theos 是 GPL-3.0，明确声明用它构建的 tweak 不算派生作品；rootless 和 roothide 两种打包方式都支持。我们**不捆绑** Theos，只提供：
  - `carryseed tweak new NAME`：生成一个最小的 Theos 工程（Tweak.x、Makefile、filter plist），注释里写清在 Carryseed 上怎么装。
  - Theos 的 `make package install` 默认走 ssh；提供一个 `install.exec` 钩子（Theos 支持自定义安装命令），让它改调 `carryseed tweak install`，这样现有 tweak 工程不改一行就能装进来。
- 不用 Theos 也行：一个 `clang -dynamiclib` 编出来的 dylib 加一个 plist 就能装（示例放进文档）。
- Orion（Swift）走 Theos，自然支持。

### C. 看：日志和崩溃回到 Mac

- `carryseed log [进程名或包名] [--follow]`：ikernel 加一个运行时开关（经面板下发），把指定进程的 stdout/stderr 和 os_log 送到单独的通道，不再混进 vm.log，也不需要重启设备。
- `carryseed crash [--last]`：把 ikernel 已有的崩溃记录（寄存器、调用栈、abort 信息）结构化保存，并在 Mac 上符号化：缓存里的地址用设备对应的缓存，tweak 和 App 的地址用它们自己的 Mach-O。输出里直接指出"崩在你的 tweak 的哪个函数"。
- 安全模式从"只有 SpringBoard"扩到每个被注入的 App：连崩两次就不注入地启动它，并把嫌疑 dylib 报回来。

### D. 找：逆向（静态 + 动态）

静态，在 Mac 上、对着用户自己的固件：

- 首次准备固件时多留一份**原版**共享缓存（只在用户机器上，不进仓库、不分发；占 4 到 5 GB，做成可选）。
- 外接 `ipsw`（blacktop，MIT，Homebrew 可装，作为独立程序调用）：`carryseed re headers 框架或类名`（class-dump 出 ObjC/Swift 头）、`re sym 名字或地址`、`re disasm 符号`。因为 slide 为 0，查到的地址直接能用在断点和 hook 上。
- 要反编译的用户自己接 Ghidra 或 radare2（它们各自已有 MCP 服务），我们只在文档里写怎么指向那份缓存。

动态，两条路，先做便宜的那条：

- **Frida Gadget 当作一个 tweak 装进去**（不需要 `task_for_pid`、`ptrace`，几乎零内核改动）。Gadget 自己监听一个本地端口，我们加一个"Mac ↔ 来宾端口"的转发（新增 vsock 端口加中继，约等于现有面板端口的做法）。之后 `frida`、`frida-trace`、objection 和现成的 Frida MCP 都能直接连。它还有 script 模式：改一个 JS 文件就自动重载，对 AI 的"改一行、看结果"循环很合适。Frida 不捆绑，`carryseed frida setup` 从官方发布下载（许可允许原样分发，但不捆绑更干净）。
- 运行时查看：`carryseed re classes 进程`、`re methods 类`（经 Gadget 或一个我们自己写的小 dylib 读 ObjC 运行时），回答"这个界面是哪个类、哪个方法"。结合已有的读屏幕文字，AI 可以从"屏幕上这个按钮"一路问到"该 hook 哪个方法"。

### E. 调：调试器

不实现 XNU 的调试接口（ptrace、异常端口、跨任务线程状态，工作量大且只为 debugserver 服务），而是**在 ikernel 里直接做一个 gdb-remote 服务端**：

- ikernel 本来就管着每个来宾线程的寄存器和内存，断点（`brk`）也是它在接。把这些接成 lldb 的远程协议（读写寄存器和内存、`Z0` 断点、`vCont` 单步和继续、线程列表、已加载镜像列表、`qHostInfo`）。
- 结果：Mac 上原装的 `lldb`（`gdb-remote` 连上来）、`lldb-dap`（VS Code）和 LLVM 自带的 `lldb-mcp`（AI 用）都**不用改**就能用。`carryseed debug 包名` 负责开端口并打印连接命令。
- 现有的 `--probe`/`--poke`（启动参数、只打日志）顺带变成运行时命令：`carryseed probe 地址`，不停进程，只记一下命中时的寄存器，适合 AI 快速确认"这个函数到底有没有被调到"。

这一层最重（估计是 A 到 D 加起来的量），但完全在我们自己的代码里，没有外部依赖。

### 让 AI 来开发

- `skills/carryseed/SKILL.md` 加一章"开发 tweak"：标准循环是 读屏幕确定目标 → `re` 找类和方法 → 写 Tweak.x → `tweak install` → 读屏幕验证 → `log`/`crash` 看问题 → 需要时 `probe`/`debug`。
- MCP 服务暴露同一套工具；危险的（exec、tweak install、debug）归在"Develop"权限下，沿用 0.8 的"能看见、能停"。
- `tests/agent/` 加 tweak 任务（例如"把锁屏时钟改成红色""给设置加一行"），用屏幕判定，量化 agent 的成功率。
- 示例仓库：三四个由 agent 从零做出来的 tweak，连同过程记录，作为文档和宣传素材。

## 分期（每期一个可发布的版本）

| 版本 | 内容 | 内核改动 |
| --- | --- | --- |
| 0.9.0 | A 通路 + B Theos 接入 + `tweak setup`；iPhone Duo 优先（已做完，见下） | 无 |
| 0.9.1 | C 日志流、崩溃符号化、App 安全模式 | 小 |
| 0.9.2 | D 静态逆向（原版缓存、`re` 命令）+ 端口转发 + Frida Gadget | 小（网络中继） |
| 0.9.3 | E gdb-remote 服务端、`probe`、`debug` | 大 |
| 0.9.4 | AI：skill、MCP、agent 测试、示例；18 Pro 和 Duo 上验证 tweak | 视验证结果 |

先后的理由：0.9.0 就让现有 tweak 作者能用；AI 的循环到 0.9.2 就基本成立（装、看屏幕、看日志、Frida 插桩）；调试器价值高但最重，放在通路稳定之后。

## 0.9.0 做完了什么（2026-12-18，在 iPhone Duo 上验证）

- **Duo 能装包了**：`devices.json` 里 iPhone19,4 的 `packages` 打开；rootless Procursus、Sileo、apt 装 ElleKit 1.2 都正常。
- **最大的风险已排除**：ElleKit 在 Duo 的 SpringBoard 里注入成功，`MSHookMessageEx`（ObjC 方法）和 `MSHookFunction`（共享缓存里的 C 函数 `sleep`，原函数可回调）都生效，没有触发远跳的 `brk`。
- **通路**：installd 新增 `-run`（root 或 mobile 跑程序，带超时，回传输出）和 `-kill`；面板 `/api/dev/{push,pull,exec,kill,tweak,tweaks,log}`，只在设备以 develop 启动时开放。
- **装完等结果**：`tweak install` 等 SpringBoard 回来，回答 `loaded` / `not loaded` / `crashed`（面板从 VM 的进程表看 SpringBoard 的进程号和映射的 dylib）。崩了就把刚装的撤掉（`.deb` 用 `dpkg -r`，两条路径都实测过），写 `safe-mode-reset` 让 ikernel 结束安全模式，不用重启 iOS；回答里带崩溃前的最后 40 行输出。实测：正常 7 秒，崩溃 18 秒。
- **日志**（原计划 0.9.1 的一部分，提前了最小版）：ikernel 新增 `--develop`，把 SpringBoard 和各 app 的 stdout/stderr（launchd 给的是 /dev/null）接到 `/private/var/idroid/logs/<bundle>.log`，上一轮留在 `.previous.log`，并设 `OS_ACTIVITY_DT_MODE=1` 让 NSLog/os_log 也进来；面板超过 8 MB 截到最后 1 MB，每次开机清空。`carryseed log [bundle=] [lines=] [match=] [previous=true]`。
- **开关按设备**：Settings > General > “Develop on this device”（默认关），不再是全局的 agent 开关；`carryseed` 命令相对路径按命令自己的目录解析。
- **命令和 MCP**：`tweak setup|install|list|remove`、`log`、`exec`、`push`、`pull`、`kill`。未签名的 dylib 在 Mac 上自动 ad hoc 签名。
- **示例**：`examples/tweaks/LockText`（改锁屏提示文字）和 `examples/tweaks/HingeText`（Duo 专属：锁屏日期行实时显示铰链角度，用 iOS 27.1 的公开 API `UIHingeInteraction`，内外两屏都跟）。
- **文档**：`docs/tweak-development.md`、skill 里 “Developing a tweak” 一章、博客、首页；面板的 13 个新单元测试。
- **没验证的**：真正的 Theos 工程（这台 Mac 没装 Theos；用 `dpkg-deb` 在 iOS 里打的包验证了 `.deb` 路径）；RootHide 下的开发命令（`tweak setup` 明确拒绝）；iPhone 14、iPad 上没实际跑；`tweak new`（模板）没做，示例目录先顶着。
- **0.9.1 剩下的**：崩溃报告和符号化、单个 app 的安全模式、`tweak install` 对 app（非 SpringBoard）的加载确认。

## 0.9.1 做完的（2026-12-18）

拿第三方源 apt.benjweaver.dev 实测（Duo，rootless + ElleKit）：

- **Mavericks Dock 1.0.1**：装上、注入、不崩（`loaded`）；Duo 的 Dock 是竖在右侧的浮动 Dock，它没有可见效果（它改的是普通 iPhone 底部的 Dock）。
- **Graviboard 0.1.4**：SpringBoard 起不来（原因见下面 0.9.2：是我们自己的开发模式造成的死锁，不是缺 CoreMotion）。
- **由此发现并修掉的问题**：0.9.0 对这种情况回答 `loaded`（进程在、dylib 映射了），屏幕却一直转圈，也不会自动撤回。0.9.1 新增第四种结果 `hung`：installd 的 `-alive` 向 SpringBoard 问它自己的进程号，20 秒内不答就算卡死，撤掉刚装的 tweak（`.deb` 用 `dpkg -r`），在 VM 里结束卡住的 SpringBoard，launchd 重新拉起。实测 Graviboard：15 秒回答 `hung`、`removed`、`recovered: true`；正常 tweak 仍是 7 秒 `loaded`。
- **新示例 `examples/tweaks/Crease`**：受 Graviboard 启发但用 Duo 独有的传感器。内屏主屏幕上，图标、小组件和 Dock 里的 app 随铰链合拢滑向折痕（带倾斜、缩小、远处的晚一拍），摊平弹回；外屏不动。没有任何 hook，只有 `UIHingeInteraction` 和 transform。
- **还欠的**：见 0.9.2。

## 0.9.2 做完的（2026-12-18）

- **Graviboard 卡死的真正原因**：不是没有 CoreMotion（运动传感器的服务从 0.5 起就有，Mac 端 `MotionSensors.swift` 一直在送“静止的手机”）。是 0.9.0 的开发模式给 SpringBoard 和 app 设了 `OS_ACTIVITY_DT_MODE=1`：这样 `os_log` 在进程内拼消息，要拿 dyld 的锁；Graviboard 的构造函数（主线程握着 dyld 的锁）等 CoreMotion 的线程，那个线程正好在 `os_log` 里等同一把锁。去掉这个环境变量后 Graviboard 正常加载。代价：`carryseed log` 里只有 NSLog 和 stderr/stdout，纯 `os_log` 的行没有了。0.9.1 的 `hung` 检测保留，对别的卡死仍然有用。
- **Graviboard 在 iOS 27 的 Duo 上仍然触发不出来**（常开、状态栏长按都试了；它用到的类里只有 `SBDock` 不存在）。它标的是 iOS 15 起，没在 27 上适配过；不再追。
- **`carryseed tilt pitch= roll=` 和 `carryseed shake`**（也是 MCP 工具）：改变“手机怎么拿着”，摇一下。实测：Duo 上 `CMDeviceMotion` 的重力随 tilt 变（pitch 90 → g = 0,-1,0；pitch 45 roll 30 → 0.354,-0.707,-0.612）；iPhone 14 上 shake 时加速度计和 userAcceleration 的峰值都是 2.48 g。
- **Duo 的原始加速度计和陀螺仪没有数据**（iPhone 14 上有）。Duo 的 locationd 不走 HID 服务，而是找协处理器的端点 `com.apple.aop2.motion…ap.client-fwd`（AFKEndpointInterface），我们没有；上游也没有。device motion 和磁力计在 Duo 上是通的。要做就得弄清那个端点的协议，单独立项。

## 不做

- 解密 App Store 的 App、FairPlay、绕过越狱检测或任何保护；不提供"砸壳"命令。Frida 和 objection 能做的事由用户自己负责，文档写明只用于自己有权测试的 App。
- 不捆绑 Theos、Frida、ipsw、Ghidra：只调用用户装的，或按需下载官方发布。
- 不承诺做成 Xcode 的运行目标：那要实现 Xcode 的设备协议（lockdown、DeviceLink 等），和上面这套无关。0.9.3 之后可以回答"lldb 能连"，这对多数想调试的人已经够了。
- 不往守护进程里注入 tweak（上游也没做完），0.9 之后再看。

## 0.9.3 做完的（2026-12-18）

做 Modern Tweaks 的第一个 tweak（Tumble，mtweak.dev）时碰到的三件事：

- **重装同一个包不重启**：`tweak install file=X.deb` 以前只看过滤文件的日期和大小有没有变；现在包里每个 tweak 的进程都重启（`dpkg -L` 列出包的 dylib）。
- **`tweak remove` 留下包记录**：tweak 是包装的就 `dpkg -r` 整个包（`dpkg -S` 找属主），散装的照旧删两个文件。
- **iPad 能装包**：`devices.json` 里 iPad mini、iPad Air 的 `packages` 打开。iPad mini 实测 rootless、Sileo、ElleKit 1.2、Tumble（竖屏和横屏）正常；iPad Air 没试。
- **发现没修的**：转屏不会转 CoreMotion 的重力（写进了 KNOWN-ISSUES）。

## 0.9.4 做完的（2026-12-18）

做 `mtweak` 命令行（npm 上的 `mtweak`，仓库 moderntweaks/mtweak 的 `cli/`）时连续装会崩溃的 tweak 碰到的：

- **崩溃后留在安全模式**：发现崩溃时安全模式的 SpringBoard 刚启动，听不到重启请求，设备留在安全模式，下一个装的 tweak 也被报成 `crashed` 并拿掉。现在等它能应答再请求，ikernel 没取走复位文件就再请求（`recover_springboard`）；`tweak remove` 在安全模式里也走这条路。
- **`not restarted` 时把 tweak 拿掉**：SpringBoard 一分钟左右崩三次，launchd 会重启 iOS，设备随之停止；以前 tweak 留在里面。
- **没修的**：iOS 自己重启后设备是停止而不是重新启动（写进了 KNOWN-ISSUES）。

## 0.9.5 做完的（2026-12-18）

- **地图小组件黑屏**：MapKit 的截图服务用 GPU 把地图画进 IOSurface 再交给请求方，请求方不加锁直接读；这里 GPU 在主机侧画，只在加锁时把像素同步回来，于是读到全零。现在别的进程查找（lookup）一块 GPU 在用的 surface 时就同步一次（`kernel/iosurface.cpp`）。用两个小程序定位：`MKMapSnapshotter` 走服务是全黑、进程内画正常；一个进程用 Metal 画 IOSurface、另一个进程不加锁读是全零。

## 0.9.6 做完的（2026-12-18）

- **从访达打开的应用里设备启动即停**：访达启动的进程软上限是 256 个文件，krun-vm 继承它；每个用 GPU 画图的 iOS 进程在 krun-vm 里占一个套接字加一对管道，Duo 主屏幕时约 260 个。到上限后新进程连不上 GPU 主机（"no host there"），设备启动中停止。应用启动时把上限提到硬上限（至多 65536）。测试一直从终端启动（上限很高）所以没暴露；用 `ulimit -S -n 256` 复现和验证。

## 0.9.7 做完的（2026-12-18）

- **手动倾斜和摇一摇**：工具栏加 Tilt 按钮（弹出面板：Lean、Upright 两个滑杆，Level、Shake），Device 菜单加 Tilt Left / Tilt Right / Hold Level（⌥⌘←/→/↓，每次 15°）和 Shake（⌃⌘Z）。和 `carryseed tilt`、`shake` 走同一条路。

## 0.9.8 做完的（2026-12-18）

- **双击**：`carryseed tap ... count=2`（MCP 的 `tap` 也有 `count`），两下间隔和手指一样近；`count=3` 是三击。起因是 mtweak 的 skill 让 agent 做"双击某处做某事"的 tweak 时没法验证。

## 0.9.9 做完的（2026-12-18）

- **弹出面板**：Hinge 和 Tilt 面板四周留出内边距（原来文字和按钮贴着圆角边）；Hinge 面板改为往上弹，不再挡住它正在折的屏幕（窗口贴着屏幕顶端、上方放不下时系统仍会翻到下面）。

## 0.9.10 做完的（2026-12-18）

- **Hinge 面板和 Tilt 一个样**：从工具栏的 Hinge 按钮往上弹（0.9.9 里它挂在窗口正中，盖住了 Fold 和 Hinge 按钮）。窗口随折叠变窄时按钮会移动：鼠标按着滑杆时面板留在原地，松开后回到按钮上。拖动这一段没法在后台自动测，只测了命令折叠时面板跟着按钮。

## 0.9.11 做完的（2026-12-19）

**崩溃报告。** 进程因为故障或 abort 死掉时，ikernel 自己在死掉的进程里写一份 `.ips`（Apple 公开文档的格式）到 iOS 自己的 `/var/mobile/Library/Logs/CrashReporter`：异常类型、各线程的帧（镜像 + 偏移）、镜像和 UUID、abort 的话。`carryseed crash list|show`（和 MCP 的 crash 工具）读它。这是有意的替身，不是 XNU 的做法：iOS 的 ReportCrash 靠尸体（corpse）和 Mach 异常，ikernel 两样都没有；`kernel/crashreport.cpp` 的头注释写明了，等有了尸体就拿掉。顺带改对一处：进程给自己发默认动作是"结束并 core"的信号以前不执行，`abort()` 掉进它的 `brk`，父进程看到 SIGTRAP；现在和 XNU 一样是 SIGABRT。

验证过：会 raise 的 tweak 让 SpringBoard 崩两次，留下两份报告，第 12 帧是 `Crash.dylib`；读野指针的程序留下 EXC_BAD_ACCESS、地址 0x10；Xrash（OwnGoal 的崩溃查看器，装在测试 Duo 里）列出这些报告，并把 `Crash.dylib` 标成"崩溃线程栈上的注入 tweak"。没做到：**真正的异常投递**（异常端口还是桩，调试器和 Frida 的 Interceptor 之外的异常处理还不行，留给有人要的时候）；被别的进程发信号结束的进程没有报告；线程名、队列、符号名、bundle id 没有；文件名里的时间是 UTC。

**两个 PR 合了（贡献者的提交原样保留），各跟一个我们的修正提交。** #12 设备列表右键菜单：键盘 / VoiceOver 打开菜单时用选中的那台。#13 窗口不出图时退回面板链路：审查发现计数被无关的事清零、迟到的旧帧把窗口切回来、没有滞后会来回闪、对所有 Mac 改了帧节奏和颜色，都修了，并且只在 Mac 上生效。测试 Duo 和测试 14 上启动、折叠展开、窗口出图正常；黑窗口（issue #6）本身没法在这台 Mac 上复现，等 M1 的人确认。右键菜单在后台点不出来，没有亲眼看过，只编译和读过代码。

**#14（Vision Pro）没有合。** 审查的结论：三分之一的内核和 GPU 改动没有放在 vision 判断后面，会对现有每个机型打开新路径（IOSurfaceSharedEvent、IOSurface 的值、共享纹理、面板链路归属、每次启动一个 boot session UUID、gpu-host 里对 Metal 驱动的 swizzle），其中几处有实在的问题；主机单元测试会链接不过；新文件的许可证头不对；有一个从固件里读出来的 20 字节常量没说来历。已在 PR 里写了审查意见，请作者拆开。

**issue #1（微信启动就崩）**：0.9.11 的测试 iPhone 14 上，8.0.81 能启动，停在登录页，半分钟没有崩，也没有留下崩溃报告。登录没有试（不替人登录）。

## 0.9.12 做完的（2026-12-19，0.9 到此为止）

**iOS 自己重启，设备跟着再起来。** 以前 iOS 自己重启（launchd 在 SpringBoard 连崩几次后、设置里的还原、`reboot`）之后 VM 结束，窗口显示"Linux shut down unexpectedly"，要手动再点开始。现在 Mac 应用读这次启动的控制台日志里 ikernel 的 `reboot()` 那一行：是 restart 就自己再启动（5 分钟内最多 3 次，超过就停下并说明）；是 shut down（iOS 自己的关机）就显示成普通的已停止，不算失败。验证过（测试 Duo，用一个调 `reboot3` 的小程序）：重启后几秒内设备再起来、能应答；连续 4 次在第 4 次停下并给出说明；关机后窗口是"Start iOS"。没验证：SpringBoard 连崩触发的那种重启（这次连杀 6 次 SpringBoard 没触发 launchd 重启）。

## 0.9 剩下的（2026-12-18 整理）

上面的分期表是动手前写的，实际走的路不一样：0.9.1 到 0.9.10 发的是 `hung` 检测、倾斜和摇动、iPad 装包、崩溃恢复、地图小组件、文件数上限、Tilt 按钮、双击和两次面板调整。对照五层：

- **A 通路、B 构建**：做完。构建没有接 Theos，由 Modern Tweaks 的 `mtweak` 承担（只要 iOS SDK）。
- **C 看**：日志有了。没做：崩溃报告带符号（0.9.11）、单个 App 的安全模式。
- **D 找**：`mtweak inspect` 和 `classes` 在运行时回答了"这是谁画的、有哪些方法"，原计划的静态逆向因此不急。没做：端口转发、Frida Gadget。
- **E 调**：ikernel 内置 gdb-remote，没做。
- **AI**：skill 和十次 agent 试验做完，在 mtweak 那边（mtweak.dev/docs/agent）。

接下来的顺序在下一节。Frida 和调试器看反馈再定。下面「要你定的」里第 4 条（先只保证 iPhone 14）已经过时：Duo、iPhone 14 和 iPad mini 都验证过。

## OwnGoal 的六个工具，和接下来的顺序（2026-12-19，用户定）

用户给了六个项目，要求看怎么和我们结合。只读了它们的 README、许可和发布页，**没有安装或运行任何一个**，下面"能不能在 Carryseed 里跑"都是待验证的。

共同点：都是 MIT，同一个团队（OwnGoal Studio / Lakr233），都出 rootless（`iphoneos-arm64`）和 RootHide（`iphoneos-arm64e`）两种包，软件源 `apt.owngoal.dev`；已经在适配 iPhone Duo，源里还有给 vphone 用的 bootstrap 包。它们大量依赖系统内部接口（root 守护进程、launchd 任务、进程信息、Mach 端口、崩溃报告、符号缓存），所以也是检验 ikernel 的样本。

| 项目 | 是什么 | 怎么结合 | 主要不确定 |
| --- | --- | --- | --- |
| Irisin（Lakr233/Irisin） | 包管理器，可替代 Sileo；有命令行 | Sileo 之外的可选项；Apelin 依赖它，第一个验证 | 它的守护进程和安装流程在 ikernel 上是否完整 |
| Xrash（owngoal-dev/Xrash） | 读系统崩溃报告、符号化、指出哪个 tweak 在崩溃线程上；不注入、不 hook | 对应 0.9.11。它只读系统已经写好的报告，关键在我们这边 | iOS 在 Carryseed 里现在是否会写出崩溃报告（我们不投递 Mach 异常，很可能不会） |
| Apelin（owngoal-dev/Apelin） | 设备上的 IDE，agent 在设备里写、编、装 tweak；需要 Irisin | 和 `mtweak` 是两条路：一条在 Mac 上，一条在设备里，都能在 Carryseed 里走 | 要在 iOS 里跑 Apple 的编译器 |
| iGhostVT（owngoal-dev/iGhostVT） | 终端，带命令行和 MCP，可配对远程访问，有 Mac 版 | 设备里的交互式 shell；Mac 版配对后开设备里的终端 | 用 GPU 画；远程配对要 Mac 和设备之间的网络通路 |
| Inspector（owngoal-dev/Inspector） | 进程查看器，带命令行 `inspector` | `carryseed exec` 调它，agent 能看进程、线程、已加载的库 | 依赖的进程和端口信息接口我们实现了多少 |
| Fila（owngoal-dev/Fila） | root 文件管理器，带 WebDAV 共享 | 设备内的文件管理，补充 `push`/`pull` | 共享要从 Mac 连进设备的端口 |

做法：

1. **不捆绑、不搬代码。** 不内置这些包，文档里说明怎么加源。MIT 可以并入 GPL-3.0（保留声明、提交里写来源），但目前没有必要。
2. **每个兼容问题当作一个已知问题修**，修一项发一版，标准是和 XNU 行为一致，不为某个应用开特例。
3. **崩溃报告走系统自己的路。** 不自己写符号化工具：补上异常投递，让 iOS 自己写报告，Xrash 直接可用；`carryseed` 再加把报告取回 Mac 的命令给 agent 用。
4. **补 Mac 到设备的端口转发**（原计划 D 层里就有）。
5. **边界**：Apelin 的 Keystone 扩展是 GPL-2.0，不碰。Apelin 在设备上自己下载 Apple 的编译器和 SDK，是用户在设备里的操作，不进仓库。模型和 GitHub 的登录由用户自己做。不做的事不变（绕过检测、FairPlay、任何保护的绕过）。

顺序（每项先在测试设备上摸底：rootless 的 Duo 和 RootHide 的 iPhone 14；摸底结果可能改变顺序或省掉某一版）：

| 版本 | 内容 | 验收 |
| --- | --- | --- |
| 0.9.11 | 异常投递和崩溃报告；`carryseed` 取回报告 | 故意崩溃的 tweak，Xrash 里能看到报告并指出它 |
| 0.9.12 | iOS 自己重启后设备停掉 | SpringBoard 连崩后设备自己起来 |
| 0.10.0 | Irisin | 装上、加源、装一个包 |
| 0.10.1 | Apelin | 在设备里建一个 tweak 工程，编译、安装、加载 |
| 0.10.2 | Mac 到设备的端口转发 | Fila 的共享能从 Mac 打开 |
| 0.10.3 起 | iGhostVT、Inspector、Fila | 各自能打开并完成基本操作 |
| 靠后 | Duo 的原始加速度计和陀螺仪 | |

用户定（2026-12-19）：0.9 到 0.9.12 为止，不要 0.9.13；从 Irisin 起是 0.10.0，Skydive 改为 0.11.0。

mtweak 那边（并行）：目录收录这六个并写明试到什么程度；Tumble 的 README 加 "Open in Apelin" 按钮；试 Apelin 的"从 GitHub 取 skill"能不能用 mtweak 的 skill；0.9.11 之后 `mtweak install` 报 `crashed` 时附带符号的崩溃栈；文档加一页「设备上的工具」。

## 风险

- **18 Pro、Duo 上 ElleKit 能否工作**没验证过。缓存被改写过（函数开头的 `pacibsp` 可能是 NOP），ElleKit 跨 128 MB 的 hook 靠 `brk` 加 Mach 异常端口，而我们现在不投递异常。iPhone 14 上 0.4 验收时是好的；新机型可能需要给 ikernel 补 `EXC_BREAKPOINT` 投递，或限定只用近跳转。0.9.4 才碰，结果可能是"0.9 只支持 iPhone 14"。
- **exec 的安全性**：在 iOS 里执行任意命令等于完全控制这台虚拟设备（不影响 Mac）。所以单独一级权限、默认关、设备窗口上有提示。
- **gdb-remote 的工作量**估不准，lldb 对协议细节挑剔；先做只读（附加、看栈、读内存），再做断点和单步。
- **原版缓存占空间**（每代机型 4 到 5 GB），做成可选并可删。

## 要你定的

1. **范围**：五层都做，还是先只做 A、B、C（"能装、能看"），D、E 看反响再定？
2. **Frida**：接受"作为 tweak 装 Gadget"这条路吗？它能力很强（也能被用来做我们不做的事），我的建议是接、不捆绑、文档写清边界。
3. **调试器**：同意走"ikernel 内置 gdb-remote"而不是移植 debugserver 吗？
4. **机型**：0.9 先只保证 iPhone 14，可以吗？
5. **AI 优先级**：skill 和 agent 测试放最后（0.9.4），还是从 0.9.0 起每期都带上对应的 skill 章节（我倾向后者，每期多半天）？
