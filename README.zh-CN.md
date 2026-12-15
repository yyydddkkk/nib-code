<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="nib" width="96">
  </picture>
</p>

<h1 align="center">nib</h1>

<p align="center"><strong>一个不妥协的 Coding Agent。</strong></p>
<p align="center">质量。性能。极致轻量。<br>为人与 AI 平等协作的未来而设计。</p>
<p align="center"><a href="README.md">English</a> | 中文</p>

一个静态二进制，包含完整工具链、持久化会话与终端界面。使用 Zig 编写，内嵌 JavaScript 引擎。无需 Node.js、Python 运行时或常驻 daemon。

| **4.16 MiB** | **5.65 MiB** | **8.91 MiB** |
| :---: | :---: | :---: |
| 空闲全屏 TUI RSS | 二进制体积 | 三轮实际工作后 PSS |

<sub>Linux x86-64，源码 <code>68f0c1b</code>，默认 ReleaseFast 构建。<a href="docs/benchmarks.md#linux-memory-iteration">测量详情</a>。</sub>

## 安装

Linux（x86_64、arm64）和 macOS（Apple 芯片）：

```sh
curl -fsSL https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.sh | sh
```

```sh
cd your-project
nib
```

使用 `/provider` 登录，`/model` 选择模型。支持 Codex、Claude、OpenAI、DeepSeek、Grok 或[自己的站点](docs/providers.md)。

<details>
<summary>Windows 预览版、更新与源码构建</summary>

Windows x64 预览版（PowerShell）：

```powershell
irm https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.ps1 | iex
```

安装到 `%LOCALAPPDATA%\nib\bin`。把该目录加入用户 `PATH`，或用完整路径运行 `nib.exe`。参见[预览版限制](docs/windows-cli-preview.md)。

Linux 和 macOS 安装到 `~/.local/bin`，`nib update` 原地升级。`NIB_VERSION` 指定版本，`NIB_INSTALL_DIR` 更换目录。

从源码构建（Zig 0.17）：`zig build -Doptimize=ReleaseFast --prefix ~/.local`。日常开发可[从本地 dev 安装 `nib-dev`](docs/developing.md)。

</details>

## 为什么是 nib

**程序化执行。** 模型编写 JavaScript，在一个 Run 内自由组合工具。一次 Step 完成读取、判断、修改和验证，按需并发。赋予模型能力，而非限定工作流程。

**极致轻量。** 珍惜内存、CPU、启动时间、二进制体积和 Token。减少浪费，而非削减能力。

**上下文洁净。** 保持提示词精简。Skills、Plugins、MCP 和 Hooks 按需启用；安装扩展并不意味着自动向模型注入第三方内容。

**平等协作。** 与具有独立判断力的 Agent 一起工作。看到它实际读了什么、改了什么、执行了什么，按需介入。界面从执行中获取事实，而不是让模型复述。

### 一个 Run

```text
  ▎ Fix the addition function and verify it.

   read math.js
   edit 1 file
     math.js  +1 −1
   bash b1 test "$(cat math.js)" = "export const add = (a, b) => a + b;" · <1s

 Fixed the addition operator in math.js. The check passes.
```

<sub>摘自 nib 0.34.0 的实际 TUI 输出，使用本地 mock Provider 与真实文件、Shell 工具。</sub>

一个脚本，一个工作单元。点击操作或按 Ctrl+O 查看 Run 内容，点击文件行查看真实 diff。无需为每个工具单独发起模型请求。

## 性能

我们测量完整 Agent，而非仅仅测量启动，也关注提示词开销与任务执行效率。以下是已记录的基线，版本与测量条件随结果标注。

### 内存

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-memory-dark.svg">
  <img src="docs/assets/bench-memory-light.svg" alt="十个空闲全屏 TUI：nib ReleaseFast RSS 合计 43.6 MB；其他 Agent 为历史测量值。" width="880">
</picture>

十个空闲全屏 nib 实例的 RSS 合计 **43.6 MB**（十进制 MB）。其他 Agent 沿用历史测量值。默认 Fast 构建完成三轮实际工作后 PSS 为 8.91 MiB，可选混合构建为 7.11 MiB，但部分渲染与解析路径更慢。PSS 按比例分摊共享常驻页。

[完整工作内存数据](docs/benchmarks.md#linux-memory-iteration) · [内存实验记录](docs/memory-experiments.md) · [实验性 Lite](docs/benchmarks.md#lite-startup-memory)

### 上下文

nib 0.19.0 的五个模型测试配置每次请求固定输入估算为 **1,882–2,039 tokens**，含实际请求工具定义。仅通用提示词为 1,493 tokens。测试无项目指令、历史记录或已启用扩展。

[完整提示词开销与计数方法](docs/benchmarks.md#current-prompt-footprint)

### 同模型任务执行

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-versus-dark.svg">
  <img src="docs/assets/bench-versus-light.svg" alt="nib 对比 Codex CLI：128 秒 vs 144 秒，每任务 $0.044 vs $0.079，13 vs 19 次请求，输入 192k vs 623k tokens。" width="880">
</picture>

**快 12% · 费用低 44% · 请求少 32% · 双方均 20/20 通过。** 历史对比：2026 年 11 月，nib 0.4 时期构建对比 Codex CLI 0.166.0，gpt-6.1-terra，medium effort，四项任务各重复五次，按 API 价格计费。[完整结果与测量方法](docs/benchmarks.md#comparison-with-codex-cli)。

## 设计哲学

<table>
  <tr>
    <td>01 · 质量与性能不妥协</td>
    <td>06 · 机制优于规则</td>
  </tr>
  <tr>
    <td>02 · 信任与平等协作</td>
    <td>07 · 面向 Agent 的代码</td>
  </tr>
  <tr>
    <td>03 · 极致轻量</td>
    <td>08 · 实测优于猜测</td>
  </tr>
  <tr>
    <td>04 · 独立判断</td>
    <td>09 · 极简与克制</td>
  </tr>
  <tr>
    <td>05 · 上下文洁净</td>
    <td>10 · 相信未来</td>
  </tr>
</table>

> 今日的补丁，可能是明日的枷锁。

我们不追逐潮流。我们相信智能会不断进步，人与 AI 能够共同成长。[阅读完整设计哲学](docs/principles.md)。

## 能力概览

| 类别 | 能力 |
| :--- | :--- |
| 执行 | JavaScript Runs、并发工具、后台任务、子 Agent |
| 会话 | 会话恢复、上下文压缩、[离线 Replay](docs/replay.md) |
| 交互 | TUI、CLI、图片、实时介入、[撤销](docs/undo.md) |
| 模型 | [多 Provider](docs/providers.md)、自定义端点、模型选择、推理强度 |
| 扩展 | [Skills](docs/skills.md)、[Plugins](docs/plugins.md)、[MCP](docs/mcp.md)、[Hooks](docs/config.md#hooks)，按需启用 |
| 控制 | 本地会话日志、可选工作区写入沙箱、显式更新 |

### 日常使用

```sh
nib                          # 交互界面
nib ask '讲讲这个项目的入口'
nib ask                      # 输入一句，执行完就回到 shell
nib -c                       # 继续本目录上次的会话
```

Enter 发送，Shift+Enter 换行，Esc 打断当前轮次，`@` 补全文件路径。独立 Git Worktree 中的 Agent 在按 Esc 后会继续运行。用 `/tasks` 查看进度，`/stop a1` 停止单个 Agent，`/stop all` 停止当前会话的轮次、任务和 Goal。按 Ctrl+S 或输入 `/simple` 切换 Normal 和 Simple 视图。输入 `/` 查看命令，`/help` 查看快捷键。执行期间使用 `/btw <问题>` 单独提问，不调用工具。

项目约定写在 `AGENTS.md`，个人习惯写在 `~/.nib/AGENTS.md`。Linux x86-64 还提供实验性的 [Lite 行式界面](docs/lite.md)。

## 安全

nib 以你的权限运行模型编写的代码。Bash 拒绝明显危险的命令，但这并非完整隔离。在 Linux 和 macOS 上可启用 `[sandbox] mode = "workspace"`，将写入限制在项目、临时目录和构建缓存中。开始前先提交。`/undo` 覆盖 nib 的 edit/write 工具，不覆盖任意 Shell 副作用。

会话日志存放在本机 `~/.nib/sessions`（Unix 权限 0600）。默认不全文录制工具参数与结果；设置 `NIB_RECORD=on` 可开启[离线 Replay](docs/replay.md)。没有遥测或后台更新检查。[配置说明](docs/config.md)。

## 更多

[文档](docs/README.md) · [设计哲学](docs/principles.md) · [基准测试](docs/benchmarks.md) · [Provider](docs/providers.md) · [配置](docs/config.md) · [版本说明](docs/releases/) · [MIT](LICENSE)
