# Third-party notices · 第三方说明

## Remote Microphone

This derivative includes work from [wherexml/remote-microphone](https://github.com/wherexml/remote-microphone) at upstream revision `b629d9a`. The original [MIT license](../LICENSE) is included without changes.

Copyright (c) 2026 Remote Microphone contributors

Remote Audio contributors added downstream playback, system-wide routing and restoration, two-way session control, echo handling, recovery, visual changes, tests and documentation. See the [changelog](../CHANGELOG.md). The project is independently maintained.

## BlackHole

[BlackHole](https://github.com/ExistentialAudio/BlackHole) is an external virtual audio device from Existential Audio Inc. Users obtain and install the 2ch driver independently. This project uses standard Core Audio interfaces and ships no driver sources, compiled BlackHole components or installers.

The [upstream notice and GNU GPL v3 text](BlackHole-LICENSE) apply to BlackHole source. The vendor separately reserves rights in the official binaries, installer, trademarks and artwork. The MIT license for Remote Audio does not grant redistribution rights to those materials.

## Platform and artwork

Apple supplies the OS frameworks, fonts and symbols used by the apps. No Apple SDK is bundled. The [microphone artwork](../assets/brand/README.md) follows the original project's microphone silhouette. No remote desktop, VPN or weather-app logo is used. Mentions of UU and Tailscale describe interoperability only.

## 中文

项目源自 wherexml 的 Remote Microphone，保留原始 MIT 许可及版权。二次开发包括双向播放、整机接管和恢复、回声控制、界面、测试及文档。BlackHole 是独立的虚拟音频设备，用户需自行从上游获取 2ch 版本。其源码受 GPL-3.0 约束，官方二进制、安装器和品牌材料另有权利保留。本项目不分发驱动、安装器或 Apple SDK，也未获得相关厂商背书。
