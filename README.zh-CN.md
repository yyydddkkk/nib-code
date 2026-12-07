<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="nib" width="96">
  </picture>
</p>

<h1 align="center">nib</h1>

<p align="center"><a href="README.md">English</a> | 中文</p>

**一个完整、轻量的 coding agent。**

一个静态二进制，包含工具链、会话管理和终端界面；无需 Node.js、Python 运行时或常驻 daemon。

nib 以 Run 为工作单位：模型写一段 JavaScript，一步完成读取、修改和验证。界面展示实际发生的操作，而不是让模型再描述一遍。

在 Linux x86-64 上，当前开发版全屏 TUI 的空闲 RSS 为 **4.16 MiB**；可选的体积优化构建完成三轮实际工具任务后，PSS 为 **7.11 MiB**。[实测数据与背后的迭代过程](#内存从空闲到实际工作)。

## 安装

支持 Linux（x86_64、arm64）和 macOS（Apple 芯片）：

```sh
curl -fsSL https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.sh | sh
```

安装到 `~/.local/bin`，`nib update` 原地升级。`NIB_VERSION` 指定版本，`NIB_INSTALL_DIR` 更换目录。

Windows x64 预览版（在 PowerShell 中运行）：

```powershell
irm https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.ps1 | iex
```

安装到 `%LOCALAPPDATA%\nib\bin`。把该目录加入用户 `PATH`，或用完整路径运行 `nib.exe`。平台限制见 [Windows 预览版](docs/windows-cli-preview.md)。

从源码构建（Zig 0.17）：`zig build -Doptimize=ReleaseFast --prefix ~/.local`

日常开发又不想替换正式版时，可[从本地 dev 安装 `nib-dev`](docs/developing.md)。

## 使用

按 Ctrl+S 或输入 `/simple`，可在 Normal 和更安静的 Simple 视图之间切换。

可选的沙箱内 `after_edit` 和 `turn_end` 命令：[hooks 配置](docs/config.md#hooks)。

```sh
cd your-project
nib                          # 交互界面
nib ask                      # 在 nib > 输入一句，执行完就回到 shell
nib ask '讲讲这个项目的入口'
nib -c                       # 继续本目录上次的会话
```

运行 `nib`，用 `/provider` 登录；`/model` 选模型。支持 Codex、Claude、OpenAI、DeepSeek、Grok 或[自己的站点](docs/providers.md)。

Enter 发送，Shift+Enter 换行，Esc 取消。输入 `/` 查看指令：`/provider`、`/model`、`/effort`、`/undo`、`/tasks`、`/skills`、`/status`。`@` 补全文件路径。

执行任务时，使用 `/btw <问题>` 单独提问，不调用工具；Esc 关闭侧栏，不中断当前任务。

`/mcp` 启用 config.toml 中配置的 MCP 服务器。[插件](docs/plugins.md)可以打包 skills、命令和 MCP 服务器：先执行 `nib plugin install <path-or-git-url>`，再用 `/plugins on <name>` 启用。安装的插件默认关闭。

不带参数的 `nib ask` 从终端读一行，只保留最终回答或错误。执行中，状态在 stderr 的同一行刷新。如果 shell 里没有 `n` 命令，可以用 `alias n='nib ask'` 缩短入口。

在 Linux x86-64 上，`nib --lite` 打开实验性的行式界面，用终端自带的滚动历史，不改变默认全屏 TUI。[指令、测量与移植说明 →](docs/lite.md)

项目约定写在 `AGENTS.md`，个人习惯写在 `~/.nib/AGENTS.md`。

## 一个 Run

```text
  Run · edit 2 files · bash
    src/grep.zig +38 −9 · src/tools.zig +2 −1
    read src/grep.zig · read src/tools.zig · grep src
    └─ b1 zig build test · 1s · completed ✓ exit 0

  1 Run · 2 steps · 41s · 6.6k tokens
```

每个脚本一个块：改了什么、读了什么、跑了什么。点击某个 Run 查看 diff、结果和脚本；Ctrl+O 打开最近一个。

## 安全

nib 像你自己一样，以你的权限运行模型写的代码。bash 拒绝明显危险的命令；`[sandbox] mode = "workspace"` 将写入限制在项目、临时目录和构建缓存中（Linux 用 Landlock，macOS 用 sandbox-exec）。开始前先提交。会话日志保存在本机 `~/.nib/sessions`（权限 0600）。默认不全文录制工具参数与返回值；设置 `NIB_RECORD=on` 可开启[离线 replay](docs/replay.md)。

## 内存：从空闲到实际工作

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-linux-memory-dark.svg">
  <img src="docs/assets/bench-linux-memory-light.svg" alt="Linux 全功能 Agent 内存对比（MiB）：正式版 0.32.4、开发版 Fast、混合构建。空闲 RSS 4.33、4.16、3.56；三轮工作后 PSS 8.84、8.91、7.11。" width="880">
</picture>

| Linux x86-64，MiB | 正式版 0.32.4 | 当前开发版 Fast | 当前开发版混合构建 |
| --- | ---: | ---: | ---: |
| 二进制大小 | 5.64 | 5.65 | 3.65 |
| 单个空闲全屏 TUI RSS | 4.33 | 4.16 | **3.56** |
| 十个空闲 TUI PSS 合计 | 14.08 | **11.83** | 12.28 |
| 三轮工具任务完成后 PSS | 8.84 | 8.91 | **7.11** |
| 工具任务 Agent 峰值 RSS | 13.49 | 13.49 | **10.26** |
| 大终端长历史任务完成后 PSS | 9.77 | 9.13 | **7.27** |

五次空闲、七次实际工作测试中位数。工作负载包含文件读写、搜索、Shell 和并发子 Agent；本地 HTTPS mock，不依赖模型速度。PSS 按比例分摊共享常驻页，峰值 RSS 是采样值。开发版指未发布的源码构建 `68f0c1b`。Fast 为默认编译策略；混合构建使用 ReleaseSmall 主程序和 ReleaseFast QuickJS，节省工作内存但部分渲染、解析会变慢。[完整数据与复现方法 →](docs/benchmarks.md#linux-memory-iteration)

### 小不是一次优化的结果

我们持续测量空闲、工作、长历史、断线重连和大输出，而不是只优化启动数字。完整工具链、历史、图片和渲染能力始终保留。

- **少留一份数据：** 将 Run 参数、源代码日志和流式 JSON 的临时内存限制在真正需要的生命周期内。三次长脚本任务结束后节省约 1 MiB。
- **控制峰值，而非丢弃历史：** Chat Completions 逐条编码图片历史，采样峰值从 20.5 MiB 降至 11.0 MiB；发送完成后提前释放请求体，等待模型期间再减少约 4 MiB。
- **压缩每个屏幕单元格：** 短字形内联、完整色彩与样式紧凑存储。大终端滚动测试产生的 56,910 字节输出完全一致，RSS 减少 756 KiB（两次独立迭代）。
- **验证代价：** 测过 ReleaseSmall、混合编译和无用备用信号栈；保留默认 Fast，记录较慢的路径和未达到预期的实验。普通短任务的 Fast 稳态内存基本不变。

[内存实验记录 →](docs/memory-experiments.md) · [完整 Agent 测量方法 →](docs/full-agent-memory.md)

### 十个空闲全屏 TUI 对比

开发版 Fast 的十实例 RSS 合计 **43.6 MB**（非 Lite）；其他 agent 保留历史测量值，未重新测试。这里使用十进制 MB，以保持历史图表口径。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-memory-dark.svg">
  <img src="docs/assets/bench-memory-light.svg" alt="十个空闲全屏实例 RSS：nib 开发版 Fast 43.6 MB；其他 agent 为历史数据。" width="880">
</picture>

## 历史基准

### 实验性 Lite：十个空闲实例

**十个 nib Lite 空闲实例，RSS 合计 1.59 MB。** 在 Linux x86-64 上使用实验链接布局测得的启动数据；其他 agent 沿用历史数据。[测量方法 →](docs/benchmarks.md#lite-startup-memory)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-lite-subpixel-dark.svg">
  <img src="docs/assets/bench-lite-subpixel-light.svg" alt="十个空闲实例的总 RSS（线性比例）：nib Lite 1.59 MB、pi 1,134 MB、Codex CLI 1,164 MB、prime-agent 1,460 MB、Claude Code 1,750 MB、pi 扩展版 1,984 MB、dsh 5,459 MB。插图将 Lite 的柱宽放大 100 倍。" width="820">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-lite-waffle-dark.svg">
  <img src="docs/assets/bench-lite-waffle-light.svg" alt="华夫图显示 Claude Code 的单实例平均 RSS 约为 1,101 个 Lite 实例的平均值；嵌套方块按面积对比 dsh、Claude Code 和 Lite。" width="820">
</picture>

**运行一轮时：** Lite 按需启动 worker，结束即退出，没有常驻 daemon。一次本地 HTTPS 工具测试中，两种布局的整棵进程树 RSS 采样最高值均约为 20 MiB。[运行内存实测 →](docs/benchmarks.md#lite-memory-during-a-turn)


### 提示词长度

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-prompt-dark.svg">
  <img src="docs/assets/bench-prompt-light.svg" alt="提示词 token 数：nib 0.19.0 仅通用部分 1,493。其他 agent 的历史完整数据：pi 纯净版 1,282；pi 日常扩展版 2,417；dsh 6,236；prime-agent 8,891；Codex CLI 10,260；Claude Code 11,275。" width="880">
</picture>

**nib 0.19.0 的通用提示词为 1,493 tokens**，含通用工具说明，不含模型配置和请求工具定义。其他 agent 显示历史完整固定提示词长度，口径不同。[各模型家族的完整固定开销 →](docs/benchmarks.md#current-prompt-footprint)

### 同模型对比：Codex CLI

**快 12% · 费用低 44% · 请求少 32% · 20/20 通过**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-versus-dark.svg">
  <img src="docs/assets/bench-versus-light.svg" alt="nib 与 Codex CLI 同模型对比：耗时 128 秒 vs 144 秒；每个任务费用 $0.044 vs $0.079；请求 13 vs 19；输入 token 192k vs 623k。" width="880">
</picture>

*任务基准：2026 年 11 月 · gpt-6.1-terra、medium · 对比 Codex CLI 0.166.0 共 20 次运行，按 API 价格计费。*


## 更多

[原则](docs/principles.md) · [文档](docs/README.md) · [Provider](docs/providers.md) · [配置](docs/config.md) · [版本说明](docs/releases/) · [MIT](LICENSE)
