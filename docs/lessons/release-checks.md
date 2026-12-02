# 发布验收

## 两条曾漏测的交互路径

旧验收把模型的 `bash` 工具、RPC Bash 和 TUI 的 `!` 当成同一项。普通 `echo` 即使通过，用户键入的 Shell 别名仍可能因为没有加载交互配置而失效。PTY 回归会写入一份含 `ll` 别名的配置，键入 `!ll` 并检查结果，同时验证 `!!` 的上下文边界和忙时排队。 [PTY 回归](../../tests/check_tui_scroll.py) · [Shell 执行入口](../../src/ni/tools.nim)

`/copy` 与鼠标拖选走不同入口。全屏开启鼠标上报后，终端把拖动交给 Ni。旧版只处理滚轮，因此 `/copy` 正常时仍无法拖选。PTY 回归分别核对历史正文和未提交的中文草稿，Windows 原生测试检查高亮和终端恢复。 [PTY 回归](../../tests/check_tui_scroll.py) · [Windows 控制台测试](../../tests/check_windows_console.py) · [Herdr 鼠标路由](https://github.com/herdrdev/herdr/blob/v0.9.5/src/client/shell/mouse.rs)

## 发布验收

1. 用待发布的代码运行 `nimble test`，编译嵌入示例并执行 CI 中适用于当前平台的独立脚本。记录提交、Nim 版本、操作系统和 CPU 架构。 [CI 配置](../../.github/workflows/ci.yml)
2. 在 macOS 和 Linux 终端分别走模型 `bash`、RPC Bash、`!别名` 和 `!!`。核对流式输出、退出码、取消、排队和会话上下文。分别测试 `/copy`、历史拖选和草稿拖选，核对实际剪贴板文本。
3. 在支持的终端和复用器里验证全屏与普通模式、中文编辑、滚动触顶触底、流式期间滚动、窗口缩放和退出恢复。在 Herdr 中检查状态栏识别与鼠标转发。遇到闪烁时保存中间画面和原始 PTY 输出。 [TUI 踩坑记录](tui-rendering.md) · [Ni TUI 约定](../../AGENTS.md)
4. 用实际待发布的 Windows x64 和 ARM64 运行包分别测试原生控制台、ACP、HTTP 和打包依赖。记录 CMD 与 Windows Terminal 的 IME 候选窗口、系统剪贴板、管道和退出恢复。 [Windows 兼容性复测](windows-console.md)
5. 改到会话、权限或适配器时，用实际客户端复测对应入口。会话覆盖恢复、分支和回退预览。ACP 覆盖编辑器取消和权限卡。HTTP 覆盖事件重连和对话框响应。 [ACP 编辑器实测](acp-acceptance.md)

当期覆盖和待补验证见 [main 状态与能力缺口](../../TODO.md)。
