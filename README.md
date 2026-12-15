<p align="center"><img src="icon/icon_1024.png" width="128" alt="100Recorder"></p>

<h1 align="center">100Recorder <small>百录</small></h1>

<p align="center">免费开源的 macOS 菜单栏录屏、录音工具：录教程时能标注、放大、显示按键，录完在本机转文字、出字幕、导出 MP4 / MOV / GIF</p>

<p align="center"><a href="https://prompt2app.dev/apps/100recorder/">官网下载</a> · <a href="https://github.com/prompt2app/100Recorder">GitHub</a> · <a href="https://gitee.com/prompt2app/100recorder">Gitee</a></p>

---

录操作教程、产品演示、会议内容时，Mac 自带的录屏只能“录下来”：想圈个重点、放大一块区域、让观众看到按了什么快捷键，或者录完配上字幕，都得再开别的软件。100Recorder 把这些放进了一个菜单栏小工具：选好范围就录，边录边讲，录完直接出文字稿和字幕。

- **录屏 + 录音二合一**：要画面就录屏（全屏 / 单个窗口 / 拖选区域），只要声音就录音（MP3 / M4A / WAV）
- **边录边讲清楚**：画箭头、圆框、文字标注，圆形局部放大、整幅慢推，显示鼠标点击和快捷键
- **本机转文字**：录完一键生成文字稿，点句子回听、直接改；导出 TXT、SRT，或把字幕烧进视频（8 种样式）
- **录前心里有数**：试音 5 秒、常用方案一键套用、开录前提示「本次将录入」哪些内容
- **录制记录**：按文件名搜索以前的录屏录音，继续编辑文字稿和导出
- **隐私**：语音识别在本机完成，不上传录音；不用注册、没有广告

> ✨ 本项目通过 **[Prompt2App](https://prompt2app.dev)** 在线生成：一句话描述想要的软件，AI 自动写出完整工程并打包。想要类似的软件？[一句话生成一个 →](https://prompt2app.dev/create)
> <br/>
> Generated online with **[Prompt2App](https://prompt2app.dev)** — describe the app you want in one sentence and AI builds it.

## 截图

**录完在本机生成文字稿，点句子回听、直接改，一键把字幕写进视频**

![文字稿与字幕](screenshots/transcript-light.png)

**夜间外观**

![夜间外观](screenshots/transcript-dark.png)

**设置：快捷键、保存位置、录制增强都能改**

<img src="screenshots/settings.png" width="640" alt="设置">

## 功能

### 录屏

| 功能 | 说明 |
|---|---|
| 录制范围 | 按 `F` 录当前显示器全屏，单击窗口只录该窗口，或拖出一个区域 |
| 声音 | 麦克风、电脑声音可分别开关，开录前可看音量指示、试音 5 秒 |
| 画质和格式 | 清晰度、帧率可调；MP4（分享）、MOV（Mac 工作流）、GIF（短动图，无声音） |
| 摄像头 | 把自己的出镜画面作为小窗录进去 |
| 倒计时、定时停止 | 倒计时给你准备时间，设置时长到点自动停止 |
| 显示光标、点击、按键 | 快捷键和常见功能键显示在画面左下角，普通打字不显示 |
| 常用方案 | 把声音、画质、录制选项存成「教程讲解」这类方案，下次直接选 |

### 录制时

- **标注**：直线、箭头、椭圆、矩形、菱形、文字、橡皮擦，按住 `Shift` 画正圆、正方形；可撤销重做，画好的图形能直接拖动
- **圆形局部放大**（`⌥Z`）：单击画面放大一块区域，可换方形、调倍率
- **整幅慢推**（`⌥⇧Z`）：单击后录制画面缓慢推近，再点别处平滑移过去
- **打点**（`⌥M`）：给重要步骤留个时间书签，录完在结果窗口一点就跳回去
- **暂停 / 继续**：临时准备资料或跳过等待时间
- 控制条可拖动、可隐藏，不会录进成片

### 录完

- 原片停录即保存，结果窗口可回看、按打点跳转
- **生成文字稿**：可选麦克风、电脑声音或混合音轨；点句子回听，直接改字、查找替换、手动补句
- **导出文字**：复制全文、TXT、带时间的 SRT 字幕，都不重新编码视频
- **字幕写进视频**：8 种样式，统一设置位置或单独拖动某一句
- **声音放大**：原片声音小时边听边调，导出时写进新文件
- **导出 MP4 / MOV / GIF**，可勾选压缩；导出另存，不改原片

### 录音

菜单栏「开始录音」或 `⌘T`，浮条显示计时和波形；可录电脑声音、选麦克风、降噪；录完可生成文字稿并导出 TXT。

## 默认快捷键

| 操作 | 快捷键 |
|---|---|
| 开始 / 停止录屏 | `⌥W` |
| 暂停 / 继续录屏 | `⌥P` |
| 开始 / 结束标注 | `⌥⇧A` |
| 圆形放大 | `⌥Z` |
| 整幅慢推 | `⌥⇧Z` |
| 打点 | `⌥M` |
| 显示 / 隐藏控制条 | `⌥⇧H` |
| 开始 / 停止录音 | `⌘T` |
| 暂停 / 继续录音 | `⌥⇧P` |

快捷键都可以在「设置」里修改或清除。默认录屏保存在 `~/Movies/录屏`，录音保存在 `~/Music/录音`。

完整使用说明见 [Recorder使用说明.md](Recorder使用说明.md)。

## 下载

- 官网：<https://prompt2app.dev/apps/100recorder/>（国内：<https://prompt2app.cn/apps/100recorder/>）
- GitHub：[Releases](https://github.com/prompt2app/100Recorder/releases/latest)

已做苹果公证，解压后把 100Recorder 拖进「应用程序」打开。

## 系统要求

- macOS 15 或更高版本（Apple 芯片）
- 首次使用需授权：屏幕录制、麦克风、语音识别；显示按键需要辅助功能权限（菜单栏「权限引导」可逐项检查）

## 从源码构建

```bash
brew install lame          # MP3 编码（LGPL，动态链接并随包附带）
git clone https://github.com/prompt2app/100Recorder.git
cd 100Recorder
./scripts/build.sh         # 输出 dist.noindex/100Recorder.app 和 100Recorder.dmg
```

`build.sh` 默认用本机自签名证书「Recorder Local Signing」签名，可通过 `SIGN_IDENTITY` 换成别的证书。

技术栈：Swift 6 / SwiftUI + AppKit，ScreenCaptureKit 录屏，AVFoundation 录音和导出，Speech 框架本机语音识别，LAME 编码 MP3。

## 许可证

[AGPL-3.0](LICENSE)。MP3 编码用的 LAME 是 LGPL，动态链接并随包附带。

## 反馈

使用中遇到问题或有建议，欢迎提 [Issue](https://github.com/prompt2app/100Recorder/issues)。
