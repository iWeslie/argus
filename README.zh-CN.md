<div align="center">

# ARGUS

**百目 · 一块适用于任何电脑的科幻 FUI 实时遥测大屏**

旋转的数据转盘、神经网络、光纤调度束、径向光流，加上 20 个彼此联动的仪表面板。<br>
网页版用 **WebGL2**，iPad 原生版用 **Swift + Metal（120 Hz）**。零依赖，双击就能跑。

[![License: MIT](https://img.shields.io/badge/license-MIT-black.svg)](LICENSE)
![Web](https://img.shields.io/badge/web-WebGL2-111?logo=webgl)
![iPadOS](https://img.shields.io/badge/iPadOS-17%2B-111?logo=apple)
![Metal](https://img.shields.io/badge/render-Metal%20%C2%B7%20120Hz-111)
![Node](https://img.shields.io/badge/node-%E2%89%A518-111?logo=node.js)
![Dependencies](https://img.shields.io/badge/dependencies-0-111)
[![Live demo](https://img.shields.io/badge/demo-在线体验-111?logo=githubpages)](https://iweslie.github.io/argus/)

[English](README.md) · 简体中文 · [在线演示](https://iweslie.github.io/argus/) · [快速开始](#快速开始) · [演示视频](#演示视频) · [操作](#操作) · [架构与数据流](#架构与数据流) · [iPad 版](#ipad-版)

<a href="docs/media/argus-web-demo.mp4"><img src="docs/media/argus-preview.webp" alt="ARGUS 动态预览（点击观看完整演示视频）" width="100%"></a>

<sub>↑ 动态预览，点击观看 2 分钟完整演示（1080p）</sub>

**[▶ 打开在线演示](https://iweslie.github.io/argus/)**（模拟数据，浏览器里直接跑）

</div>

---

## 为什么是 ARGUS

希腊神话里的 Argus 有一百只眼睛，永远有几只醒着。这块屏也一样：它同时盯着 **64 篇论文 × 12 个 agent × 11 种方法 × 28 个参考场景**，再加上这台电脑的进程、CPU、内存、GPU、网络，以及 AI 编程 agent 的活动。目标是做成任何电脑都能用的遥测大屏：真实数据目前支持 macOS，Linux 和 Windows 是下一步；其他系统上页面照样能跑，显示模拟数据。所有视图共享同一个数据源：一次 agent 派发会同时点亮光纤、落到转盘上对应论文的扇区、抬高该角度的光流、写进日志、推动进度条。

- **电影级舞台**：HDR + MSAA + 辉光 + 长曝光拖尾，5 个镜头自动运镜（INGEST → EXTRACT → BUILD → VALIDATE → REVIEW）
- **20 个仪表面板**：进程表、CPU 核心、内存压力、GPU 张量核心、token 流、注意力头、训练曲线、粒子求解器、差异场、延迟直方图、网络包流、事件总线……每个面板都能点开放大成检查器
- **真实数据模式**：运行本地服务后，能从这台 Mac（以及 Claude Code 的本地日志，如果你用它）读到的数据全部换成真实数据，每个面板标注 `LIVE` / `MIXED` / `SIM`
- **全交互**：平移、缩放、旋转、俯仰、悬停详情、选中论文时全屏联动高亮、影院模式、键盘全覆盖
- **同时支持 iPad**：Swift + Metal 原生重写，触控、Apple Pencil、触控板、键盘都能用，ProMotion 120 Hz
- **零依赖**：网页版没有 npm 包、没有构建框架，单个 HTML 文件即可离线运行

## 截图

<table>
  <tr>
    <td width="50%"><img src="docs/media/web-overview.jpg" alt="总览"><br><sub><b>总览</b> · 转盘 + 神经网络 + 径向光流 + 20 个面板</sub></td>
    <td width="50%"><img src="docs/media/web-ring-closeup.jpg" alt="转盘近景"><br><sub><b>转盘近景</b> · 每个扇区是一篇论文的实时状态卡</sub></td>
  </tr>
  <tr>
    <td><img src="docs/media/web-paper-select.jpg" alt="选中论文"><br><sub><b>选中论文</b> · 悬停出详情卡，所有面板联动高亮</sub></td>
    <td><img src="docs/media/web-inspector.jpg" alt="检查器"><br><sub><b>检查器</b> · 任意面板放大，显示更多细节</sub></td>
  </tr>
</table>

<img src="docs/media/web-cinema.jpg" alt="影院模式"><br>
<sub><b>影院模式</b>（按 <code>C</code>）· 只保留主舞台</sub>

## 演示视频

| | |
|---|---|
| [**网页版完整演示**](docs/media/argus-web-demo.mp4) · 2 分钟 · 1080p | 启动 → 5 个镜头自动运镜 → 滚轮缩放 → 平移 → 旋转 / 俯仰 → 悬停与选中论文 → **逐个翻看全部 20 个面板** → 影院模式 → 快捷键帮助 → 数据来源清单 → 辉光开关 → 回到自动镜头 |
| [**iPad 版完整演示**](docs/media/argus-ipad-demo.mp4) · 1.5 分钟 · iPad Pro 13" 模拟器 | 双指捏合缩放 / 扭转、单指平移、点选论文、检查器左右滑动翻页、影院模式、自动镜头 |

> 演示均为纯模拟数据（`?live=0`），时区固定为 UTC，iPad 网络地址已用 `-redact 1` 打码，不含任何真实的会话内容或个人信息。

## 快速开始

需要 **Node.js 18+**（仅真实数据模式需要）和支持 WebGL2 的浏览器（Chrome / Edge / Safari 17+ / Firefox）。

```bash
git clone https://github.com/iWeslie/argus.git && cd argus
```

**方式一：真实数据模式（推荐，macOS）**

```bash
npm run dev
```

打开 <http://127.0.0.1:7777>。无需 `npm install`，无需 sudo。

**方式二：离线单文件**

直接双击 [`web/dist/argus.html`](web/dist/argus.html)。字体已内嵌，断网也能用，全部为模拟数据。

**方式三：在线版**

打开 <https://iweslie.github.io/argus/>，模拟数据。

**方式四：开发版**

双击 [`web/index.html`](web/index.html)（多文件，字体走 Google Fonts，断网时回退到系统等宽字体）。

### 可用脚本

| 命令 | 作用 |
|---|---|
| `npm run dev` / `npm start` | 启动本地数据服务（`127.0.0.1:7777`），同时托管页面 |
| `npm run build` | 把 `index.html` + CSS + JS + 字体打包成单文件 `web/dist/argus.html` |
| `npm run build:nofont` | 打包但不内嵌字体（更小） |
| `npm run ipad:gen` | 用 xcodegen 重新生成 iPad 工程 |
| `npm run ipad:open` | 用 Xcode 打开 iPad 工程 |

服务参数：`node web/server.mjs --port 7777 --backfill-hours 24`

## 操作

| 按键 / 手势 | 作用 |
|---|---|
| `1`–`5` | 跳到镜头 INGEST / EXTRACT / BUILD / VALIDATE / REVIEW |
| `A` | 自动镜头开 / 关 |
| `C` | 影院模式 |
| `Q` | 渲染质量 HI / MED / LO（帧率不足时会自动降级、恢复后自动升回） |
| `B` | 辉光开 / 关 |
| `空格` | 暂停 / 继续模拟 |
| `?` | 快捷键帮助 |
| 拖拽 / 滚轮 / 双指捏合 | 平移 / 以光标为中心缩放 |
| `Shift` + 拖拽、右键拖拽 | 旋转 / 俯仰（松手约 1 秒自动回正） |
| `+` / `-` | 放大 / 缩小（可按住） |
| 双击舞台 | 回到自动镜头 |
| 悬停 / 单击转盘 | 论文详情 / 选中论文，所有面板联动 |
| 点击面板标题 | 打开检查器；`←` `→` 切换面板，`Esc` 关闭 |

iPad 上的触控操作见 [iPad 版](#ipad-版)。

## 真实数据模式

运行 `npm run dev` 后，页面会通过 SSE 连到本地服务，每个面板标题左侧显示来源：**LIVE**（真实）、**MIXED**（部分真实）、**SIM**（模拟）。页眉的 `DATA` 按钮会列出每个字段的来源。

| 面板 | 来源 | 真实内容 |
|---|---|---|
| PROCESS TABLE | LIVE | `ps`：进程、CPU%、内存、线程、状态；AI 进程（Claude、Codex…）始终列出 |
| CPU / CORE LOAD | LIVE | 每个核心实时负载，P / E 核布局 |
| MEMORY / PRESSURE | LIVE | `vm_stat`：App / Wired / 压缩 / 缓存 / 空闲、Swap、内存压力 |
| HOST / LIVE TELEMETRY | LIVE | 浏览器帧率、JS 堆、GPU、屏幕、网络；电池（`pmset`） |
| NETWORK / PACKET FLOW | LIVE | 网卡速率与累计流量；`nettop` 每条连接 |
| MODEL / TOKEN STREAM | LIVE | Claude Code 今日 token、费用估算、tokens/s、上下文、缓存命中、回复文本流 |
| INVESTIGATION FEED | LIVE | 所有 Claude Code 会话（含子 agent）的每次工具调用 |
| LATENCY / HISTOGRAM | LIVE | Claude API 每次请求耗时 |
| GPU / TENSOR CORES | MIXED | 利用率、显存、型号真实；温度 / 功耗按利用率估算 |
| AGENTS / DISPATCH | MIXED | 真实 Claude 会话占据部分槽位 |
| 其余面板 | SIM | 论文复现主题的演示数据 |

AI agent 数据目前来自 Claude Code 的会话记录 `~/.claude/projects/**/*.jsonl`：启动时回读最近 24 小时，之后只读增量。没有这些记录时，相关面板保持模拟，系统面板照常显示真实数据。

**隐私**：服务只监听 `127.0.0.1`，拒绝其他 Host 头，不发 CORS 头，其他网站读不到；数据不离开本机。录屏或截图分享时，建议加 `?live=0` 切回纯模拟。

### URL 参数

| 参数 | 作用 |
|---|---|
| `?live=0` | 强制纯模拟 |
| `?shot=3&manual=1` | 固定在某个镜头 |
| `?cinema=1` | 影院模式 |
| `?expand=gpu` | 直接放大某个面板 |
| `?paper=P20` | 预选一篇论文 |
| `?layout=34` | 3:4 竖版大屏：两侧面板夹着高舞台，底部 4 × 3（竖屏显示器、3:4 视频） |
| `?pause=1` | 暂停 |
| `?q=2` | 画质（0 / 1 / 2） |
| `?solo=ring,network` | 只渲染指定舞台模块 |

## 架构与数据流

```mermaid
flowchart LR
  subgraph SRC["数据源"]
    SIM["sim.js<br/>64 篇论文 · 12 agent · 11 方法<br/>（唯一数据源）"]
    SRV["server.mjs<br/>ps · vm_stat · nettop · ioreg<br/>~/.claude/projects/*.jsonl"]
  end
  SRV -- "SSE" --> LIVE["live.js<br/>真实数据接管 sim.live"]
  LIVE --> SIM
  SIM -- "dispatch / land / complete<br/>select / hover / xhair" --> BUS(("PL.bus<br/>事件总线"))
  BUS --> STAGE
  BUS --> PANELS
  subgraph STAGE["WebGL2 舞台 · gl.js"]
    direction TB
    S1["10 streaks 径向光流"] --> S2["20 network 神经网络"] --> S3["30 ring 数据转盘"] --> S4["40 fibers 光纤束"] --> S5["50 overlay 标注 / HUD"]
  end
  subgraph PANELS["20 个面板 · 相位锁定调度 30/60 fps"]
    P1["feed · solver · workspace · diff"]
    P2["procs · cores · memory · host · gpu"]
    P3["tokens · attention · training · bus ……"]
  end
  MAIN["main.js<br/>主循环 · 输入 · 检查器"] --> STAGE
  MAIN --> PANELS
```

一次 agent 派发的完整路径：`sim` 发出 `dispatch` → 光纤束点亮一条从神经网络输出节点射向转盘的光纤 → `land` 时论文扇区高亮、该角度的径向光流被抬高、求解器注入涡旋 → `complete` 时验证面板写入结果、进度条前进、事件总线面板留下一条轨迹。同一份 `sim` 也驱动 iPad 版（Swift 逐行移植、同一个随机种子，所以两端会出现同样的 64 篇论文）。

## iPad 版

<img src="docs/media/ipad-overview.jpg" alt="ARGUS iPad 版">

<table>
  <tr>
    <td width="33%"><img src="docs/media/ipad-select.jpg" alt="iPad 选中论文"><br><sub>点选论文，全部面板联动</sub></td>
    <td width="33%"><img src="docs/media/ipad-dispatch.jpg" alt="iPad agent 调度"><br><sub>12 个 agent 沿光纤调度到论文</sub></td>
    <td width="33%"><img src="docs/media/ipad-inspector.jpg" alt="iPad 检查器"><br><sub>检查器：GPU 张量核心</sub></td>
  </tr>
</table>

网页版的原生复刻：同样的布局、配色、字体（JetBrains Mono）、模拟数据和 20 个面板，渲染全部用 **Metal** 重写。单个 MTKView、单个 4× MSAA 主通道，面板按需重绘成纹理，ProMotion **120 Hz**。在 M4 上一帧只要 2.3–3.5 ms（120 Hz 的预算是 8.3 ms）。

**运行**（需要 Xcode 26+、iPadOS 17+、[xcodegen](https://github.com/yonaskolb/XcodeGen)）：

```bash
npm run ipad:gen
```

```bash
npm run ipad:open
```

然后在 Xcode 里选择 iPad 设备或 *iPad Pro 13-inch* 模拟器，按 ⌘R。装到真机时，在 Signing & Capabilities 里选择你的 Team。也可以选 *My Mac (Mac Catalyst)* 直接在 Mac 上运行。

**命令行跑模拟器**：

```bash
xcrun simctl create "ARGUS iPad" com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB
```

```bash
cd ipad && xcodebuild -project PaperLab.xcodeproj -scheme PaperLab -sdk iphonesimulator -destination "platform=iOS Simulator,name=ARGUS iPad" -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

```bash
xcrun simctl boot "ARGUS iPad" && open -a Simulator && xcrun simctl install "ARGUS iPad" ipad/build/Build/Products/Debug-iphonesimulator/PaperLab.app && xcrun simctl launch "ARGUS iPad" com.weslie.paperlab
```

| 触控操作 | 作用 |
|---|---|
| 单指拖动 | 平移（手指下的点始终跟手） |
| 双指捏合 / 扭转 | 以手指为中心缩放 / 旋转 |
| 双击舞台 | 回到自动镜头 |
| 点转盘上的论文 | 选中并联动所有面板 |
| 点面板标题 | 打开检查器，左右滑动翻页，点暗处关闭 |
| 按住面板 / Pencil 悬停 | 显示悬停详情与时间十字线 |
| 外接键盘 | 与网页版快捷键完全一致 |

6 个面板读取 iPad 的真实数据（线程、CPU 核心、内存、帧率 / 热状态、网卡、TCP 建连延迟）。启动参数 `-redact 1` 会给网络地址打码，录屏时使用。更多参数和性能数据见 [ipad/README.md](ipad/README.md)，JS → Swift / GLSL → MSL 的移植对照见 [ipad/PORTING.md](ipad/PORTING.md)。

## 状态与限制

ARGUS 是一个**实验性的展示作品**，在 Apple Silicon（M4）+ Chrome / Safari 上测试。

- **画面里很大一部分是"剧情"，不是你的数据。** 转盘、神经网络和光纤跟随一条模拟的"论文复现"流水线（64 篇论文、12 个 agent）。真实数据模式会接管系统和 AI agent 相关面板（8 个 `LIVE`、2 个 `MIXED`），其余仍是 `SIM`，每个面板都标明了来源。
- **真实数据模式只支持 macOS**，依赖 `ps`、`vm_stat`、`nettop`、`ioreg`、`pmset`。Linux / Windows 上页面能跑，但只有模拟数据。
- **费用是按 token 数估算的**，不是账单。
- **iPad 版需要自己用 Xcode 编译**，没有上架 App Store；它只读 iPad 本机的数据，读不到 Mac 上的数据。

## 目录结构

```
argus/
├── web/                       网页版（零依赖）
│   ├── index.html             布局与 20 个面板容器
│   ├── css/style.css          设计令牌（颜色 / 字体 / 间距）与响应式布局
│   ├── js/
│   │   ├── core.js            PL 命名空间：数学、随机数、格式化、事件总线、注册表
│   │   ├── sim.js             全部模拟数据与事件（唯一数据源）
│   │   ├── live.js            连接本地服务，真实数据接管 sim，LIVE / MIXED / SIM 标记
│   │   ├── main.js            启动、主循环、页眉 KPI、快捷键、检查器
│   │   ├── stage/             WebGL2 舞台：gl.js 框架 + streaks / network / ring / fibers / overlay
│   │   └── panels/            20 个面板
│   ├── server.mjs             本地数据服务（系统指标 + agent 日志，SSE 推送）
│   ├── build.mjs              单文件打包脚本
│   └── dist/argus.html        打包产物（可直接双击）
├── ipad/                      iPad 原生版（Swift + Metal）
│   ├── project.yml            xcodegen 工程描述
│   ├── PaperLab/              源码：Core / Sim / Render / Stage / Panels / UI / App / Shaders
│   └── PORTING.md             移植对照表
├── docs/media/                README 用到的截图、GIF 与演示视频
├── package.json               npm 脚本（无依赖）
└── LICENSE
```

## 开发

- **改完网页代码**：刷新 `index.html` 即可；发布前运行 `npm run build` 更新单文件版。
- **加一个面板**：在 `web/js/panels/` 新建文件，用 `PL.panel('id', { init, frame })` 注册，在 `index.html` 里加一个 `data-panel="id"` 容器。面板通过 `PL.bus.on('dispatch' | 'land' | 'complete' | 'select' …)` 订阅事件，从 `PL.sim` 读取数据。
- **加一个舞台模块**：在 `web/js/stage/` 新建文件，用 `PL.stageModule` 注册并指定 `order`（决定绘制顺序）。
- **调试截图**：URL 参数（网页）或启动参数（iPad：`-shot 3 -manual 1 -snap out.png -snapAfter 6`）。
- **iPad**：新增 Swift 文件后运行 `npm run ipad:gen`。

## 性能

| 平台 | 场景 | 每帧耗时 |
|---|---|---|
| Web · Chrome · M4 | 1920×1080 全部面板 + HI 画质 | 稳定 60 fps |
| iPad · Metal · M4（Mac Catalyst，iPad 13" 尺寸） | BUILD 近景 / VALIDATE 全景 / 影院模式 | 2.3 ms / 3.4 ms / 3.5 ms |

画质自适应：GPU 持续跟不上时自动从 HI 降到 MED / LO，负载下降后自动升回。iPad 版在低电量或设备发热时降到 60 Hz。

## 贡献

欢迎 issue 和 PR。提交前请：

1. 网页版：在 Chrome 和 Safari 里各跑一遍，确认控制台没有报错；运行 `npm run build`。
2. iPad 版：确认模拟器能编译运行；新增文件后重新生成工程。
3. 保持零依赖。

## 许可

[MIT](LICENSE)。字体 JetBrains Mono 使用 [SIL Open Font License](ipad/PaperLab/Resources/OFL.txt)。

ARGUS 是独立项目，与 Anthropic 无关联、未获其背书；"Claude" 和 "Claude Code" 是 Anthropic 的商标。视觉灵感来自一段 "CLAUDE CODE / PAPER LAB" 概念视频；本项目的代码、数据模拟与全部新增面板均为独立实现。
