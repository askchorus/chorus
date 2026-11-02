<p align="center">
  <img src="docs/icon.png" width="112" alt="">
</p>

<h1 align="center">Chorus</h1>

<p align="center">
  <a href="README.md">English</a> · <b>简体中文</b>
</p>

<p align="center">
  一个问题，同时问多个 AI。<br>
  把 ChatGPT、Claude、Gemini 等放在一起，直接对照回答。<br>
  原生 Mac 应用，使用你已有的账号，网页面板无需 API Key。
</p>

<p align="center">
  <a href="https://askchorus.app/?lang=zh"><b>下载 Chorus</b></a> · <a href="https://askchorus.app/?lang=zh">askchorus.app</a>
</p>

<p align="center">
  <sub>已收录于 <a href="https://github.com/jaywcjlove/awesome-swift-macos-apps">Awesome Swift macOS Apps</a></sub>
</p>

![Gemini、ChatGPT 和 DeepSeek 在 Chorus 中并排回答同一个问题](docs/screenshot.png)

[观看 37 秒演示](https://askchorus.app/chorus-promo.mp4?v=20261008)

## 能做什么

- **同时提问**：输入一次，发给多个 AI，回答并排显示，不用来回切换标签页。
- **一键比较**：接入兼容 OpenAI API 的模型，让它读完各个回答，整理共识与分歧。
- **记录偏好**：点击奖杯，选出你觉得最好的回答，慢慢了解哪个 AI 更适合自己的工作。
- **随时快问**：按 ⌘⇧C 打开小输入框，不用离开正在做的事，就能向多个 AI 提问。
- **单独追问**：在输入框里输入 @，选一个 AI 继续聊，其他面板保留原来的回答。
- **发送图片**：把截图粘贴到输入框，同时发给多个 AI。
- **专注模式**：隐藏各网站的顶栏、侧栏和输入框，让面板主要显示对话。

默认提供 ChatGPT、Claude 和 Gemini。还可一键添加 DeepSeek、Grok、Perplexity、Le Chat、Kimi、Manus、Genspark、MiniMax、GLM、Qwen、豆包和元宝，也可以添加其他网站。

Chorus 本身免费、开源。第三方 AI 服务各自的使用额度、订阅和收费规则仍然适用；如果使用 API 模型比较回答，可能产生服务商收取的 API 费用。

## 如何工作

Chorus 打开的是各个 AI 的官方网站，使用你已有的账号登录。发送时，它会把问题填入网站的输入框并发送，再观察页面，判断回答是否结束。问题和回答直接在你的 Mac 与对应网站之间传输，就像使用浏览器一样。

因为依赖网站页面，某个服务改版后，发送或回答完成检测可能暂时失效，需要 Chorus 更新适配。应用支持自动更新。

## 安装

从 [askchorus.app](https://askchorus.app/?lang=zh) 下载，打开 `.dmg`，把 Chorus 拖进「应用程序」文件夹即可。需要 macOS 13 或更新版本，支持 Apple 芯片和 Intel Mac。

当前版本尚未经过 Apple 公证，macOS 首次打开时可能拦截。确认安装包来自本项目后，在提示框里点「完成」，再到「系统设置 → 隐私与安全性」中点「仍要打开」。不要选择「移到废纸篓」。

## 从源码构建

```bash
git clone https://github.com/askchorus/chorus.git
cd chorus
swift build                # 调试构建
swift test
./scripts/build-app.sh     # 生成 build/Chorus.app，使用临时签名
```

需要 macOS 13 或更新版本，以及 Xcode 或 Swift 工具链。

`mcp/` 提供一个 MCP 服务，让 Claude Code、Codex 等编程助手向 Chorus 中打开的 AI 提问并读取回答。此功能默认关闭，详见 [mcp/README.md](mcp/README.md)。

## 反馈

可以发邮件到 [smileduck@duck.com](mailto:smileduck@duck.com?subject=Chorus%20feedback)，或在 [GitHub Issues](https://github.com/askchorus/chorus/issues) 提交问题。

## 许可证

Chorus 是自由软件，采用 [GNU General Public License v3.0](LICENSE)。

「Chorus」名称、应用图标和手绘角色不在该许可证的授权范围内。如果分发修改版，请使用自己的名称和视觉形象。

第三方组件保留各自的许可证：[Sparkle](https://github.com/sparkle-project/Sparkle)（MIT）、资源圆体（[SIL OFL 1.1](scripts/fonts/OFL-ResourceHanRounded.txt)）和 Nunito（[SIL OFL 1.1](promo/fonts/OFL.txt)）。
