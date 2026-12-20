# 开发前的源码核对

基准为本机 /Applications/Paste.app 的 Info.plist（5.0.7，13147，com.wiheads.paste）、简中菜单资源和用户已有的激活键与面板高度。没有读取原版历史库，也不依赖 Paste 的进程、资源或账号。对照 [Paste 发布记录](https://pasteapp.io/updates) 中的 5.0 和[早期横向界面](https://pasteapp.io/blog/paste-4-0-your-workflow-amplified-once-again)，取底部横向卡片、来源色、居中分类、搜索、预览、固定与多选粘贴作为本机版的主要交互。

以下为实际阅读过的提交。仅借鉴行为、测试场景与系统 API 的用法，仓库代码和图标没有打包进 MyPaste。

| 项目与阅读版本 | 阅读位置 | 采用的思路 |
| --- | --- | --- |
| [KwikPaste · Apache-2.0](https://github.com/ManSanDADADA/KwikPaste/tree/9fc7d2197f3910036dfa67a7ac0bd3c3dacb3664/crates/kwikpaste-os/src/mac) | permissions.rs、keystroke.rs、panel.rs 及 kwikpaste-core 的 clipboard/read.rs | 在 27.3 分开判断剪贴板读取与目标应用的控制权限，使用目标进程投递，避免粘贴到错误的窗口。保留图片原始格式。 |
| [Ropy · MIT](https://github.com/StudentWeis/ropy/tree/261bdff8d3a1254a85ee691c8c39b5fee992e80a/src/clipboard) | listener.rs、capture.rs 和仓库 dedup_tests.rs | 区分多种表示，重复复制 A、B、A 后复用旧记录，测试删除再复制。 |
| [Clippi · MIT](https://github.com/Ruszero01/clippi/blob/de68290caec9169ac6caae427486388a289a8847/src/platform/clipboard.rs) | changeCount 与 macOS 重试分支 | 复制代次变化后再取数据，避免每次轮询都解码。MyPaste 对写回的确切代次去重。 |
| [vPaste · GPL-3.0](https://github.com/SoeyMoner/vPaste/blob/87c8df2f66ee1b117846cf619257293b15b4529e/src-tauri/src/paste_queue.rs) | paste_queue.rs、clipboard/macos/listen.rs | 参考多条内容的顺序与隐私标记。MyPaste 允许一次选取多张卡片，按显示顺序写回。 |
| [Pesty · MIT，Swift](https://github.com/momenbasel/pesty/tree/bf0fbab3d2f06ed405c8c1029d09142469abff86/Sources/Pesty) | UI/BarWindowController.swift、Monitor/PasteService.swift | 参考非激活 NSPanel 如何接收按键、恢复焦点与定位屏幕。 |
| [Copyosity](https://github.com/vakovalskii/copyosity/blob/f9d75352a8af723a9f0bb9a8200fa121865a9506/src-tauri/src/clipboard_macos/paste.rs) | clipboard_macos/paste.rs | 只比较目标失焦时的处理。这个提交根目录未找到许可证，未复用代码。 |

原生集成采用 [NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard/)、[accessBehavior](https://developer.apple.com/documentation/AppKit/NSPasteboard/accessBehavior-86972) 和 macOS [27.3 授权变更讨论](https://developer.apple.com/forums/thread/860570)。本机 macOS 27.0 SDK 头文件尚未声明 27.3 的目标标识符选项，因此在本机运行时解析该常量，并检查目标进程和剪贴板代次。
