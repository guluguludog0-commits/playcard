# PlayCard

**给 Mac 版网易云音乐补上桌面小组件和程序坞迷你播放器。**
A desktop now-playing card and a Dock-hover mini player for NetEase Cloud Music on macOS.

<p align="center">
  <img src="docs/demo.gif" width="800" alt="PlayCard 演示：桌面卡片切歌、红心、播放模式、拖动进度，以及程序坞悬停迷你播放器">
</p>
<p align="center"><sub>32 秒演示 · <a href="https://github.com/guluguludog0-commits/playcard/releases/latest">高清 MP4 在 Releases 里</a> · 32-second demo, full-quality MP4 in Releases</sub></p>

<p align="center">
  <img src="docs/card.png" width="520" alt="PlayCard 桌面卡片">
  &nbsp;
  <img src="docs/popup.png" width="230" alt="程序坞悬停迷你播放器">
</p>

[中文](#中文) · [English](#english)

---

## 中文

安卓手机和 Windows 上的网易云都有能直接切歌的小组件，Mac 版却没有：想暂停、切歌、看封面，只能把窗口切出来。PlayCard 是一个很小的原生 macOS 工具（一个 Swift 文件，不需要 Xcode），补上了这两样东西：

- **桌面卡片**：常驻桌面（在窗口下面，不改壁纸），和系统中号小组件一样宽。
- **程序坞迷你播放器**：鼠标停在程序坞的网易云图标上，就像 Windows 任务栏那样弹出一个带封面和按钮的小窗口。

### 功能

| | 桌面卡片 | 程序坞迷你播放器 |
|---|:---:|:---:|
| 高清专辑封面、歌名、歌手 | ✅ | ✅ |
| 上一首 / 播放暂停 / 下一首 | ✅ | ✅ |
| **红心（喜欢歌曲）** | ✅ | ✅ |
| 播放模式：顺序 → 列表循环 → 单曲循环 → 随机 | ✅ | |
| 同步歌词（来自 [LRCLIB](https://lrclib.net)） | ✅ | |
| 进度条，随时可拖动 | ✅ | |

另外：
- **网易云没开也能用**：点播放，会在后台静默启动网易云并接着上次的歌播放。网易云关着时选的播放模式，会在它启动时自动生效。
- **点程序坞的网易云图标隐藏/显示**：网易云是当前 App 时，点一下它的图标就隐藏（⌘H），再点一下回来，和 Windows 任务栏一样。
- 卡片可以拖到桌面任意位置；菜单栏 🎵 里可以置顶、开关歌词、开关迷你播放器、设置登录时启动。
- 其他播放器（Apple Music、Spotify、浏览器等）的歌也能显示在卡片上，但红心和播放模式只对网易云有效。

### 安装

需要 **macOS 14 Sonoma 或更新版本**，Apple 芯片和 Intel 芯片都支持。

1. 在 [Releases](https://github.com/guluguludog0-commits/playcard/releases/latest) 下载 `PlayCard-x.y.z-universal.zip`，解压后把 **PlayCard.app** 拖进「应用程序」。
2. 第一次打开时，macOS 会提示无法验证开发者（这个 App 没有付费做苹果公证）。打开 **系统设置 → 隐私与安全性**，在页面下方点 **仍要打开**。没有这个按钮的话，在终端运行：
   ```bash
   xattr -cr /Applications/PlayCard.app
   ```
3. 点一下卡片上的播放模式或红心按钮，按系统提示在 **系统设置 → 隐私与安全性 → 辅助功能** 里打开 **PlayCard**。
4. 在网易云的设置里勾选 **使用系统媒体快捷键**，系统才能控制它。

### 权限和隐私

| 权限 / 网络请求 | 用途 |
|---|---|
| 辅助功能 | 点网易云「控制」菜单里的播放模式、喜欢、播放暂停；检测鼠标停在程序坞哪个图标上 |
| `music.163.com` 搜索接口 | 按歌名、歌手查高清封面（网易云交给系统的封面只有 100×100 像素） |
| `lrclib.net` | 按歌名、歌手查同步歌词，可以在菜单栏关掉 |

PlayCard 没有任何统计或上报。封面和歌词缓存在 `~/Library/Caches/local.playcard.desktop`，上限 20 MB，超出会自动删掉最旧的。

### 已知限制

- 网易云**从不显示当前的播放模式**（菜单里没有 ✓，网页界面也不对辅助功能开放），所以 PlayCard 会记住它最后一次设置的模式。如果你在网易云界面里改了模式，点一下卡片的模式按钮就能重新同步。
- 播放模式、红心等操作依赖网易云中文界面「控制」菜单里的菜单名，在网易云 3.1.x 上测试过。网易云以后改版，这部分可能需要跟着更新。
- 读取「正在播放」用的是 macOS 的私有接口（见下文）。苹果以后可能会再收紧，到时需要更新。

### 从源码构建

只需要命令行工具（`xcode-select --install`），不需要 Xcode：

```bash
git clone https://github.com/guluguludog0-commits/playcard.git
cd playcard
./build.sh --install    # 编译、装进「应用程序」并启动
```

- `./build.sh` 只编译到 `build/PlayCard.app`；`./build.sh --release` 生成通用版 zip。
- 演示动图：`PlayCard` 运行时有一个"自动演示"模式（隐藏其他窗口、移动鼠标依次操作卡片和程序坞弹窗，结束后全部恢复），配合 `screencapture -v` 录制。触发方式见源码里的 `runDemo()`。
- 第一次编译时会在 `signing/` 里生成一张**只在本机使用的自签名证书**（放在单独的钥匙串文件里，不碰登录钥匙串，也不会提交到 git）。这样重新编译后，辅助功能授权不会失效。删掉 `signing/` 就能撤销。
- 截图是 `PlayCard --snapshot out.png [--popup]` 用示例数据渲染出来的。

### 工作原理（踩过的坑）

开发过程中，网易云在 Mac 上的不少"怪癖"都是靠实验一点点摸清的：

1. **读取正在播放**：macOS 没有公开接口能读取别的 App 的播放信息，而 macOS 15.4 起私有的 MediaRemote 框架也只回应苹果签名的进程。PlayCard 借助 [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter)：在系统自带的 `/usr/bin/perl` 里加载一个小框架，把实时播放信息以 JSON 流的形式输出。
2. **封面只有 100 像素**：网易云交给系统的封面很小。PlayCard 用歌名、专辑、歌手、时长去网易云搜索接口匹配同一首歌，再请求 360×360 的版本。
3. **系统接口里没有播放模式和红心**：网易云只开放了播放、暂停、切歌、跳进度。PlayCard 改用辅助功能接口点它自己的「控制」菜单。实测「循环播放 ▸ 关 / 全部 / 单曲」和「随机播放」都是直接设定模式，而不是开关切换。
4. **切换播放模式后网易云会"消失"**：它会先发一条不带时间戳的 `playing: false`，然后把自己从系统的「正在播放」里注销，直到下一首开始，而音乐其实一直在放。PlayCard 的应对：
   - 保留最后一首歌的信息；
   - 用 CoreAudio 的 `kAudioProcessPropertyIsRunningOutput` 判断网易云**是否真的在出声**（注意网易云暂停后音频设备还会空转 5～8 秒）；
   - 忽略不带新时间戳的播放状态报告；
   - 拖动进度前先通过菜单快速"暂停再播放"，让它重新注册。
5. **程序坞悬停**：程序坞本身也通过辅助功能接口公开，鼠标在图标间移动时会发出 `AXSelectedChildrenChanged` 通知，据此定位网易云图标并在它上方弹出窗口。

### 搭配 DockDoor

[DockDoor](https://github.com/ejbills/DockDoor) 是一个免费开源的程序坞窗口预览工具，和 PlayCard 可以一起用。为了不让两个弹窗叠在一起，建议在 DockDoor 设置的 **Filters** 里把网易云音乐加进黑名单，网易云图标交给 PlayCard，其他 App 继续用 DockDoor。

### 致谢与声明

- [ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter)（BSD-3-Clause），随 App 打包，许可证见 App 内的 `mediaremote-adapter-LICENSE.txt`
- [LRCLIB](https://lrclib.net)：免费开放的歌词数据库

PlayCard 是个人开源项目，与网易云音乐（网易公司）没有任何关联。「网易云音乐」及其图标是网易公司的商标。

### 许可证

[MIT](LICENSE)

---

## English

The Mac version of NetEase Cloud Music has no desktop widget and no taskbar-style controls. PlayCard adds both: a desktop card the width of a macOS medium widget, and a mini player that pops up when you hover NetEase's Dock icon (like the Windows taskbar). It is a single Swift file and builds with just the Command Line Tools.

### Features

- HD album art, title, artist, synced lyrics ([LRCLIB](https://lrclib.net)), and a progress bar you can drag at any time
- Previous / play-pause / next and a **like (heart)** button, on both the card and the Dock popup
- Play mode button: order → repeat all → repeat one → shuffle
- Works when NetEase is closed: pressing play launches it hidden in the background and resumes the last song
- Click NetEase's Dock icon while it's active to hide it, click again to show it
- Shows other players (Apple Music, Spotify, browsers) too; heart and play mode are NetEase-only

### Install

Requires **macOS 14 Sonoma or later** (Apple silicon or Intel).

1. Download `PlayCard-x.y.z-universal.zip` from [Releases](https://github.com/guluguludog0-commits/playcard/releases/latest) and drag **PlayCard.app** into Applications.
2. The app isn't notarized, so on first launch open **System Settings → Privacy & Security** and click **Open Anyway** (or run `xattr -cr /Applications/PlayCard.app`).
3. Grant **Accessibility** when asked (used to press NetEase's menu items and to detect Dock hovering).
4. In NetEase's settings, turn on **使用系统媒体快捷键** (use system media keys).

### Privacy

No analytics. Network requests go only to NetEase's public search API (for full-size covers) and LRCLIB (for lyrics, can be turned off). Covers and lyrics are cached in `~/Library/Caches/local.playcard.desktop`, capped at 20 MB.

### Build from source

```bash
git clone https://github.com/guluguludog0-commits/playcard.git
cd playcard
./build.sh --install
```

The first build creates a self-signed certificate in `signing/` (its own keychain file, never committed) so macOS keeps the Accessibility permission across rebuilds. `./build.sh --release` produces a universal, ad-hoc signed zip. The demo GIF was recorded with a built-in scripted demo mode (`runDemo()` in the source) and `screencapture -v`.

### How it works

- **Now Playing**: macOS 15.4+ only lets Apple-signed processes use the private MediaRemote framework, so PlayCard uses [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter), which runs inside `/usr/bin/perl` and streams JSON.
- **Covers**: NetEase only gives macOS a 100 px thumbnail; PlayCard matches the track on NetEase's search API and fetches a 360 px cover.
- **Play mode & like**: not exposed to macOS, so PlayCard presses NetEase's own 控制 (Controls) menu through the Accessibility API.
- **NetEase quirks**: after a play-mode change NetEase reports `playing: false` without a timestamp and then withdraws from Now Playing until the next track, while audio keeps playing. PlayCard keeps the last track, uses CoreAudio's `kAudioProcessPropertyIsRunningOutput` as the source of truth for play/pause, ignores reports without fresh timing, and re-registers NetEase (quick pause + play) before seeking.
- **Dock hover**: the Dock's icon list posts `AXSelectedChildrenChanged` as the pointer moves.

Using [DockDoor](https://github.com/ejbills/DockDoor) too? Add NetEase to DockDoor's **Filters** blacklist so the two popups don't overlap.

Not affiliated with NetEase. "网易云音乐 / NetEase Cloud Music" is a trademark of NetEase, Inc. Bundles [mediaremote-adapter](https://github.com/ungive/mediaremote-adapter) (BSD-3-Clause).

### License

[MIT](LICENSE)
