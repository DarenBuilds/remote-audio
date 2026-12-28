# Release notes · 版本记录

## v0.6.0 (build 17) · Source release · 源码发布

Use a paired iPad for microphone input and Mac system playback. Stop or disconnect to restore local audio. See [device results](docs/VALIDATION.md) for the two 5G upgrade tests and [setup](docs/SETUP.md) to build your own copy.

已配对的 iPad 可接管 Mac 收音和整机播放，停止或确认断线后自动恢复。详见[两轮升级实测](docs/VALIDATION.md)和[自行构建教程](docs/SETUP.zh-CN.md)。

Remote Audio now uses the same name and the black, white and orange-gold microphone artwork on both platforms. The Mac window is about 320 × 220 points and grows vertically for longer messages. The QR button is at the top right. Diagnostics, standby controls and version information are in settings. The iPad keeps the established layout and places the version under About. The button hit regions and volume status are accessible to assistive technologies.

两端统一名称、原麦克风图形和黑白橙金配色。Mac 日常界面收紧为标题、状态、主操作和右上角配对，长提示可自动增高。诊断默认折叠。iPad 保留原布局，版本放在配对页的「关于」。沿用原有通话协议和配对恢复机制。自行改用新应用标识的安装需独立配对。

## Earlier development milestones · 早期迭代

| Builds | Changes |
| --- | --- |
| Mac 0.5.0 (16) and tablet 0.4.1 (13) | 全局播放与通知、本人授权和停止恢复。System-wide playback, alerts and consent-based handoff. |
| Mac 0.4.1 (14) and tablet 0.4.1 (13) | 远端接管与实际输出确认。Verified terminal state and local playback suppression for supported assistant apps. |
| 0.4.0–0.4.1 (11–12) | 自动接管、输入恢复和配对升级保护。Automatic input handoff, recovery and pairing safeguards. |
| 0.3.1 (10) | 内置扬声器通话和中断诊断。Speaker support and interruption diagnostics. |
| Upstream Remote Microphone | 手机向 Mac 单向传送麦克风。Phone-to-Mac microphone transport by wherexml and contributors. |

These are development milestones. This source snapshot does not redistribute historical binaries, private history or provisioning profiles. 本源码快照不包含历史安装包、私有提交历史或签名描述文件。
