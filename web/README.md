# ARGUS — 数据可视化大屏

复刻并增强视频中的 "CLAUDE CODE / PAPER LAB" 数据可视化页面：巨大的旋转数据转盘、内部的神经网络结构、射入转盘的光纤束、向外扇出的径向光流，以及底部/两侧 20 个实时数据面板。默认是彼此联动的模拟数据；**运行本地数据服务后，能从这台 Mac 和 Claude Code 读到的数据全部换成真实数据**（见下文「真实数据模式」），并在每个面板标注 LIVE / MIXED / SIM。模拟数据彼此联动（一次 agent 派发会同时点亮光纤、落在对应论文的转盘扇区、抬高该角度的光流、写入日志、推进进度条……）。

面板一览 —— 视频原有 8 个：调查日志、平流/粒子求解器、方法工作区、差异场、提取路线、验证采样、12 个 agent 调度、方法/参考索引；新增 12 个：进程表、CPU 核心负载、内存压力、**真实**浏览器遥测（帧率、JS 堆、GPU 型号、屏幕、网络……）、GPU 张量核心、模型 token 流、注意力头、训练损失曲线、论文流水线、延迟直方图、网络包流、事件总线追踪。

## 真实数据模式（推荐）

```bash
cd web && node server.mjs
```

然后打开 <http://127.0.0.1:7777>（单文件版：<http://127.0.0.1:7777/dist/argus.html>）。无需安装依赖、无需 sudo。

每个面板标题左侧有来源标记：**LIVE**（绿色发光，真实数据）、**MIXED**（琥珀色，部分真实）、**SIM**（灰色，模拟）。页眉的状态胶囊和 `DATA` 按钮（快捷键 `L`）会打开完整清单，逐项列出哪些字段是真实的。

| 面板 | 来源 | 真实内容 |
|---|---|---|
| PROCESS TABLE | LIVE | `ps`：进程、CPU%、内存、线程数、状态、CPU 时间、优先级；进程启动 / 退出事件；AI 进程（Claude、Codex…）始终列出 |
| CPU / CORE LOAD | LIVE | 每个核心实时负载，P / E 核布局（频率为估算） |
| MEMORY / PRESSURE | LIVE | `vm_stat`：App / Wired / 压缩 / 缓存 / 空闲，Swap，内存压力 |
| HOST / LIVE TELEMETRY | LIVE | 浏览器帧率、JS 堆、GPU、屏幕、网络；电池（`pmset`） |
| NETWORK / PACKET FLOW | LIVE | 网卡收发速率与累计流量；`nettop` 每条连接的进程、TCP 状态、速率 |
| GPU / TENSOR CORES | MIXED | 利用率、统一内存占用、型号（`ioreg`）真实；温度 / 功耗 / 频率按利用率估算（需要 sudo 才能读） |
| MODEL / TOKEN STREAM | LIVE | Claude Code 今日 token、费用估算、tokens/s、上下文、缓存命中、模型、回复文本流 |
| INVESTIGATION FEED | LIVE | 所有 Claude Code 会话（含子 agent）的每次工具调用与提示 |
| LATENCY / HISTOGRAM | LIVE | Claude API 每次请求耗时（SLO 线 60 s） |
| AGENTS / DISPATCH | MIXED | 绿色竖条槽位 = 你真实的 Claude 会话，其余为模拟 |
| EVENT BUS / 舞台 | MIXED | 真实工具调用触发光纤与扇区高亮（同一文件落在同一扇区）；论文转盘为演示 |
| 其余 9 个面板 | SIM | 论文复现题材的演示数据（注意力头、训练曲线等本机读不到） |

Claude 数据来自 `~/.claude/projects/**/*.jsonl` 会话记录：启动时读取最近 24 小时的记录（约 1 GB 时需要十几秒，页眉显示进度），之后只读新增内容；分叉会话复制的历史按消息 ID 去重。费用按公开 API 单价估算，订阅用户实际不按此计费。

隐私：服务只监听 `127.0.0.1`、拒绝其他 Host 头、不发送 CORS 头，其他网站无法读取；数据不离开本机。参数：`--port 7777`、`--backfill-hours 24`；页面加 `?live=0` 强制纯模拟。直接双击 HTML 文件（file://）时没有服务，全部为模拟数据。

## 打开方式

- **直接双击 `dist/argus.html`** —— 单文件版本，字体已内嵌，可离线使用（推荐）。
- 或双击 `index.html` —— 开发版（多文件），需要联网加载字体，不联网会回退到系统等宽字体。

需要支持 WebGL2 的浏览器（Chrome / Edge / Safari 17+ / Firefox）。

## 操作

| 按键 / 操作 | 作用 |
|---|---|
| `1`–`5` | 跳到对应镜头（INGEST / EXTRACT / BUILD / VALIDATE / REVIEW） |
| `A` | 自动镜头开 / 关 |
| `C` | 影院模式（只保留主舞台） |
| `Q` | 切换渲染质量（HI / MED / LO，低帧率时会自动降级） |
| `B` | 辉光（bloom）开 / 关 |
| `空格` | 暂停 / 继续模拟 |
| `?` | 快捷键帮助 |
| 拖拽 | 平移舞台 |
| 滚轮 | 缩放（以光标为中心） |
| `Shift` + 拖拽 | 旋转 / 俯仰（松手约 1 秒后自动回正为正圆俯视） |
| 右键拖拽 | 旋转 |
| `+` / `-`（可按住） | 放大 / 缩小 |
| 双击舞台 | 回到自动镜头 |
| 双指捏合（触控板 / 触屏） | 缩放（以手指位置为中心，Safari 也支持） |
| 悬停转盘 | 显示该论文详情；单击可选中，所有面板联动高亮该论文 |
| 点击面板标题 | 放大面板（检查器模式，显示更多细节） |
| `←` / `→` | 检查器模式下切换上一个 / 下一个面板 |
| `Esc` | 先关闭检查器 / 帮助，再按一次清除选中 |

画质会自适应：默认 HI（按屏幕原生分辨率渲染，Retina 上清晰锐利）；GPU 持续跟不上时自动降级，负载下去后会自动升回 HI。

## URL 参数（调试 / 截图用）

`index.html?shot=3&manual=1` 固定在某个镜头 · `&cinema=1` 影院模式 · `&expand=gpu` 放大某个面板 · `&pause=1` 暂停 · `&q=2` 高画质 · `&solo=ring,network` 只渲染指定舞台模块

## 结构

```
index.html          布局与 20 个面板容器
css/style.css       设计令牌（颜色 / 字体 / 间距）与响应式布局
js/core.js          命名空间 PL：数学、随机数、格式化、事件总线、注册表
js/sim.js           全部模拟数据与事件（唯一数据源；sim.live 标记哪些领域由真实数据接管）
js/live.js          连接 server.mjs，把真实数据写入 sim，绘制 LIVE / MIXED / SIM 标记与数据来源清单
server.mjs          本地数据服务：系统指标 + Claude Code 会话记录，SSE 推送
js/stage/gl.js      WebGL2 框架：相机自动驾驶、HDR + MSAA、辉光、线/点图元
js/stage/*.js       舞台模块：streaks（径向光流）、network（神经网络）、ring（数据转盘）、fibers（光纤束）、overlay（公式标注 / 悬停 / HUD）
js/panels/*.js      20 个面板
js/main.js          启动、主循环、页眉 KPI、快捷键、检查器、真实浏览器遥测
build.mjs           打包成单文件：node build.mjs  →  dist/argus.html
```

修改后重新打包：

```bash
node build.mjs
```
