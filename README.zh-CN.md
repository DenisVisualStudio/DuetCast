<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="DuetCast 图标">
</p>

<h1 align="center">DuetCast</h1>

<p align="center">
  <b>让两台 Mac 同步播放同一首歌。</b><br>
  在一台上选好音乐 App，两边都点 Connect，就一起响。不用账号，没有服务器，不改音量。
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" alt="两台 Mac 上的 DuetCast，已同步">
  </picture>
</p>

## 功能

- **点两下就连上**：两台都点 Connect。找到多台 Mac 时由你选。
- **用你原来的 App**：Spotify、Apple Music、TIDAL、浏览器或其他正在运行的 App。只共享选中的那个，另一台不用安装它。
- **音量不变**：不碰系统音量，也不碰音乐 App 的音量。
- **不压缩**：32 位浮点，保持音源自己的采样率。
- **两边都能控制**：Spotify 和 Apple Music 可播放、暂停、切歌；Spotify 还能播放复制的单曲链接。
- **断线自动重连**。
- **可以细调**：配对码、各种时限、缓冲、误差校正，以及每台单独的 Sync 滑块。

## 安装

1. 从[最新版本](https://github.com/DenisVisualStudio/DuetCast/releases/latest)下载 `DuetCast.dmg`，已用 Developer ID 签名并经 Apple 公证。
2. **两台 Mac 都**拖进「应用程序」，版本要一样。
3. 两台连到同一个局域网，打开 DuetCast。

需要 Apple 芯片和 macOS 14.4 或更新。

## 使用

1. 在放音乐的那台选好 App。
2. 两台都点 **Connect**。
3. 如果某个音箱仍偏早或偏晚，在那台上调 **Sync** 滑块。

首次使用时系统会请求：本地网络（找到另一台并传声音）、系统音频录制（采集选中的 App）、自动化（控制 Spotify 或 Apple Music）。

## 怎么对齐

- **每段声音都带着“该播的时刻”**：硬件采集时间加一小段缓冲。两台都等到那一刻才播，包括放音乐的那台。
- **两台的时钟每秒比对十次**，收听方据此换算成自己的时间。
- **扣掉各自的输出延迟**，以声卡报告的数值为准。
- **误差慢慢追回**，播放速度最多变化 0.4%。
- **缓冲自动调整**：声音来晚了马上加，有富余再慢慢减。

## 隐私

声音经局域网从一台直接传到另一台，全程加密。没有服务器、统计和账号。

**配对码默认关闭**，所以搜索期间，同一网络里的其他 DuetCast 也能连上来。和别人共用网络时，请在设置里打开 Confirm pairing code，并只在可信的网络里使用。

## 已知限制

- 一次只能连两台。
- 对齐精度是在一台 Mac 上开两个实例测的：相差不到 0.5 毫秒，缓冲约 40 毫秒。两台 Mac 经 Wi-Fi 的对齐还没有测量，缓冲可能更大。
- 蓝牙音箱、播放中切换输出、睡眠唤醒还没有充分测试。有些蓝牙音箱报的延迟不准，要用 Sync 微调。
- 欢迎在 [Issues](https://github.com/DenisVisualStudio/DuetCast/issues) 里反馈实际使用情况。

## 从源码构建

```bash
brew install xcodegen
git clone https://github.com/DenisVisualStudio/DuetCast.git
cd DuetCast
SIGN_ID="Apple Development" zsh build.sh ./build
```

`SIGN_ID` 填你钥匙串里的任一代码签名证书。

DuetCast 与 Apple、Spotify 及其他音乐服务没有关联。许可证：[MIT](LICENSE)
