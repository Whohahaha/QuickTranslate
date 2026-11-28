# QuickTranslate

轻量 macOS 菜单栏划词翻译 / 查词（无 Dock 图标）。用力按一个单词就出词典卡片，连按两次 ⌘C 翻译选中的文字；任意语言 → 简体中文，中文 → 英语 / 德语。

*A lightweight macOS menu-bar translator: Force Click a word for a dictionary card, or press ⌘C twice to translate the selection. Uses your own DeepL / OpenAI / Gemini API keys.*

需要 macOS 14+，以及你自己的 API key（DeepL API Free、OpenAI、Gemini 至少一个）。

## 用法

- **用力按**（Force Click）一个单词：在词下方弹出词典卡片；用力按在选区上则翻译整段选区。
  需要「用力点按和触觉反馈」打开；建议把「触控板 → 查询与数据检测器」改成「用三指轻点」，避免系统查询同时弹出。
- **选中文字后快速按两次 ⌘C**：翻译剪贴板里刚复制的文字。
- 弹窗快捷键：esc 关闭 · ⌘↩ 复制 · ⇧⌘↩ 复制并关闭 · ⇥ 英/德切换 · ⌘D 词典/翻译 · ⌘R 重试 · ⌘S 朗读 · ⌘I 维基 · ⌘P 固定 · ⌘, 设置
- **Wikipedia**：短词 / 短语的弹窗右上角有 🌐 按钮（⌘I），在浏览器打开对应条目：简体中文优先（中文维基简繁同站，繁体标题会自动对上，用 zh-cn 显示），没有中文条目就英语，再没有就原文语言的维基；都找不到时打开搜索页。外文词经原文维基的跨语言链接找到中文条目。

## 引擎

- 整句：DeepL API Free → GPT → Gemini（依次回退）
- 短词（≤ 3 个词 / ≤ 6 个汉字）：GPT（默认 `gpt-6-luna`）→ Gemini（默认 `gemini-4-hydrogen`），结构化词典卡片
- API key 存在登录钥匙串的一条记录里（service `local.quicktranslate.apikeys`），在「设置…」里填写和测试

## 构建

需要 Xcode（或 Command Line Tools，见下）。

```bash
./build.sh            # → build/QuickTranslate.app
./build.sh install    # 另外装到 /Applications 并启动
./make-cert.sh        # 一次性：创建本地签名证书 "QuickTranslate Dev"，重编译后辅助功能授权不丢
```

有 Xcode 时用 Xcode 工具链（Command Line Tools 缺 SwiftUI 宏插件）。没有 Team ID，钥匙串按二进制授权：每次重编译后第一次读 key 会弹一次密码框。

## 权限

- 辅助功能：双击 ⌘C 监听、用力按取词
- 输入监控：用力按（listen-only event tap 读取触控板压力）

## 调试

```bash
/Applications/QuickTranslate.app/Contents/MacOS/QuickTranslate --selftest [deepl|openai|gemini]   # 用已保存的 key 跑真实样例
build/QuickTranslate.app/Contents/MacOS/QuickTranslate --snapshot <目录>                          # 把弹窗渲染成 PNG（不联网、不读钥匙串）
build/QuickTranslate.app/Contents/MacOS/QuickTranslate --wiki <词>                              # 打印 Wikipedia 查找到的链接（不读钥匙串）
/usr/bin/log show --last 10m --predicate 'subsystem == "local.quicktranslate"'
```

## 源码

- `ForceClick.swift`：用力按识别（CGEvent 手势事件 type 29 / force 子类型）+ 辅助功能取词
- `DoubleCopyMonitor.swift`：双击 ⌘C
- `PopupPanel.swift` / `DictionaryView.swift`：弹窗与词典卡片
- `Providers.swift` / `Router.swift`：引擎、流式输出、语言与模式判断、提示词
- `Wikipedia.swift`：Wikipedia 条目查找（MediaWiki API + langlinks）
- `Settings.swift` / `SettingsWindow.swift`：钥匙串、偏好设置、设置窗口

## 许可证

[GPL-3.0](LICENSE)
