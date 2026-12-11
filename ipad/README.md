# ARGUS — iPad 原生版（Swift + Metal）

网页版（`../web/index.html`）的原生 iPad 复刻：同一套布局、配色、字体（JetBrains Mono）、数据模拟、20 个面板、转盘 / 神经网络 / 光纤 / 径向光流 / 叠加标注，全部用 **Metal** 重写渲染，**ProMotion 120 Hz**。

## 运行

需要 Xcode 26+（本机为 Xcode 27），iPadOS 17+。

1. 在本文件夹（`ipad/`）里运行 `xcodegen generate`（已生成过可跳过；新增源文件后需重新生成）
2. 打开 `PaperLab.xcodeproj`
3. **装到 iPad**：Target `PaperLab` → Signing & Capabilities → Team 选你的 Apple ID；连上 iPad，选中设备，⌘R。首次需在 iPad「设置 → 通用 → VPN 与设备管理」里信任开发者。
4. **在 Mac 上直接跑**（Mac Catalyst，按 iPad 尺寸缩放）：目标选 *My Mac (Mac Catalyst)*，⌘R。
5. **模拟器**：Xcode → Settings → Components 安装 iOS 模拟器后，选 iPad Pro (13-inch) 运行。

着色器以源码形式随包发布、启动时在设备上编译（约 0.5 s，之后系统缓存）。装好 Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`）后也可改为构建期预编译（见下文「预编译着色器」）。

## 真实设备数据

6 个面板读的是这台 iPad 的真实数据，标题标为青色（`Sim/DeviceProbe.swift`，每秒 4 次）：

| 面板 | 真实内容 |
|---|---|
| PROCESS TABLE | 本 App 的线程：名称、CPU%、累计时间、状态、优先级（iPadOS 沙盒看不到其他 App 的进程） |
| CPU / CORE LOAD | 每个核心的实时负载、系统负载均值 |
| MEMORY / PRESSURE | App / Wired / 压缩 / 缓存 / 空闲内存、Swap、内存压力等级 |
| HOST / LIVE TELEMETRY | 帧率、GPU 耗时、热状态、低电量模式等 |
| NETWORK / PACKET FLOW | 各网卡收发字节 / 包数与地址 |
| LATENCY / HISTOGRAM | 到几个公共主机的 TCP 建连耗时（会产生少量网络请求） |

其余 14 个面板仍是模拟数据：GPU 利用率 / 温度 / 功耗、CPU 频率、其他 App 的进程和连接，iPadOS 不允许 App 读取。

## 操作（触控 + 键盘 + 触控板 + Apple Pencil）

| 操作 | 作用 |
|---|---|
| 单指拖动舞台 | 平移（手指下的点始终跟手） |
| 双指捏合 / 旋转 | 以手指为中心缩放 / 旋转转盘 |
| 双击舞台 | 回到自动镜头 |
| 点转盘上的论文 | 选中，所有面板联动高亮；再点空白处取消 |
| 手指按住面板 / Pencil 悬停 / 触控板悬停 | 显示悬停详情、时间十字线 |
| 点面板标题 | 放大面板（检查器）；左右滑动切换面板，点暗处关闭 |
| 竖屏 / 分屏 | 页面可上下滚动；在舞台上竖向滑动滚页面、横向拖动 / 捏合控制镜头 |
| 触控板双指滚动 / 捏合 | 缩放（以光标为中心）；右键拖动旋转，Shift + 拖动俯仰 |
| 键盘 `1`–`5` `A` `C` `Q` `B` `空格` `?` `Esc` `←/→` `+/−` | 与网页版完全相同 |

## 性能设计

- **单一 MTKView、单一主渲染通道**：页眉、面板外框、20 个面板、舞台合成、叠加层全部在一个 4× MSAA 通道里画完（MSAA 与模板缓冲为 *memoryless*，只存在于 GPU tile 内存，不占带宽也不占内存）。
- **面板 = 保留纹理**：每个面板只在“到点”时重绘（与网页版相同的相位锁定调度，30/60 fps），其余帧只合成一个纹理四边形；CPU 吃紧时自动减半面板帧率。
- **Canvas 2D 原生实现**：线条 / 圆 / 圆环为解析抗锯齿，文字来自 Core Text 光栅化的字形图集（¼ 像素子像素定位），非凸填充走模板缓冲；所有顶点直接写入三重缓冲的帧内存池，零拷贝、零锁。
- **舞台**：RGBA16F HDR、半分辨率辉光链、长曝光拖尾、单次合成；GPU 耗时用命令缓冲时间戳精确测量，自适应 LO/MED/HI。
- **功耗与发热**：低电量模式或设备发热（thermal serious）时降到 60 Hz 并限制为 MED，critical 时 30 Hz + LO；暂停且无操作时 30 Hz；常亮防锁屏。

## 实测（MacBook Air M4，Mac Catalyst，iPad 13" 横屏尺寸 1376×1032，Release）

离屏吞吐基准（`-bench 1`，不受垂直同步限制，逐帧连续渲染，含舞台 HI 原生分辨率 + 20 个面板 + 主通道）：

| 场景 | 每帧耗时 | 吞吐 |
|---|---|---|
| BUILD 近景（最重的近景镜头） | 2.3 ms | ≈430 fps |
| VALIDATE 全景 | 3.4 ms | ≈290 fps |
| 影院模式 | 3.5 ms | ≈290 fps |
| 竖屏 1032×1376 | 3.4 ms | ≈290 fps |
| 放大检查器（粒子求解器） | 2.3 ms | ≈430 fps |

120 Hz 每帧预算 8.3 ms，因此在 M4 级 iPad 上有 2.4×–3.6× 余量。各模块 GPU 占比（BUILD 近景）：径向光流 0.8 ms、神经网络 0.5 ms、转盘 0.13 ms、光纤 0.12 ms，其余为合成与面板。CPU 每帧约 1.5–2.5 ms。

自检：`-selfTest gestures`（拖动锚点漂移 0.21 px、捏合 + 旋转结束后 0.00 px、双击回自动镜头）；`-selfTest ui`（按钮、面板标题 → 检查器、滑动翻页、← / 遮罩关闭、点转盘选论文、点空白取消、点 agent 行、帮助、影院模式、阶段条跳转，14/14 通过）。

## 结构

```
ipad/
  project.yml                 xcodegen 工程描述
  PORTING.md                  JS → Swift / GLSL → MSL 移植对照表
  PaperLab/Core               PL 命名空间（core.js）、事件总线
  PaperLab/Sim                全部模拟数据（sim.js 逐行移植，同种子 → 同样的 64 篇论文）
  PaperLab/Render             Metal 上下文、Canvas 2D 实现、字形图集
  PaperLab/Stage              舞台框架（gl.js）+ 5 个舞台模块
  PaperLab/Panels             20 个面板
  PaperLab/UI                 布局（style.css）、页眉、面板外框 / 调度 / 检查器
  PaperLab/App                启动、帧循环、输入、设备遥测
  PaperLab/Shaders            Metal 着色器
```

## 调试启动参数

`-shot 3 -manual 1 -pause 1 -cinema 1 -expand feed -paper P20 -q 2 -solo ring,network`（对应网页版 URL 参数）；
`-snap out.png -snapAfter 6 -quitAfterSnap 1` 截图；`-perfLog perf.txt -perfFor 30` 每秒记录帧率 / CPU / GPU 耗时；`-bench 1 -benchOut b.txt` 离屏吞吐基准（逐个关闭模块对比）；`-selfTest gestures|ui` 自检。
`-redact 1` 给网络地址打码（录屏 / 截图分享时用）；配合 `SIMCTL_CHILD_TZ=UTC xcrun simctl launch …` 可隐藏时区。
