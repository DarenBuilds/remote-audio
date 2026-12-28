# Validation · 验证说明

[Home](../README.md) · [中文首页](../README.zh-CN.md) · [Setup](SETUP.md) · [安装配对](SETUP.zh-CN.md)

## Reproduce the offline checks · 复现离线检查

Use a fresh, writable checkout with Xcode selected as the active developer directory, its iOS simulator runtime, the iPad mini (6th generation) device type, Python 3 and the Ruby `xcodeproj` gem. The reference run used macOS 26.5.1, Xcode 26.6, iOS Simulator 26.5 and xcodeproj 1.27.0. Run each command from the source root in sequence. Use the default sample namespace for these checks. No developer account or physical tablet is needed.

在全新的源码目录中按顺序运行以下命令。需要完整 Xcode、可用的 iOS 模拟运行时、iPad mini 6 模拟机型、Python 3 和 Ruby xcodeproj。离线检查使用示例标识，无需登录开发账号或连接真机。请勿同时运行两套测试，它们使用相同的本地端口。

```sh
zsh scripts/build-local.sh --unsigned
zsh scripts/verify-duplex.sh
python3 -B scripts/verify-tablet-ui.py
```

| Evidence · 本地产物 | What it covers · 覆盖范围 |
| --- | --- |
| `artifacts/duplex-report.json` | Pairing, transport, simulated routing, reconnects, stop and background behavior. 配对、传输、模拟接管、重连、停止和后台行为。 |
| `artifacts/brand-mac.json` | Native SwiftUI window bounds and button actions in an isolated test host. Mac 原生界面的尺寸、点击和状态。 |
| `artifacts/ui-tablet.json` and `artifacts/ui-tablet-host.json` | XCUITest taps, pairing recovery with a fixture, start, stop, portrait, landscape and five accessibility audits. 模拟器实际点击、测试配对恢复、开始、停止、横竖屏和五类辅助功能审计。 |
| `artifacts/ui-*.png` | App screenshots from the temporary simulator. 临时模拟器的界面截图。 |

The tests create disposable simulators and exercise the encrypted connection over loopback. Simulated routes, test-only credentials and synthetic audio isolate system devices and private pairing data. The tests do not authorize the Mac's system audio prompt or assess sound quality over cellular. Timing in an offline report describes that run only. The Mac examples in this repository use the native SwiftUI view renderer. The iPad examples and [silent video](media/call.mp4) come from the UI test. The displayed address is masked in the test fixture.

测试创建独立临时模拟器，用回环网络验证加密通信，用模拟设备和合成声音核对音频方向。测试不读取正式配对，不替用户批准系统权限。离线时延不代表蜂窝网络听感。Mac 截图来自原生视图渲染，iPad 截图与无声演示来自模拟器实测，地址由测试环境遮蔽。

## Build 17 offline results · 第 17 版离线结果

| Suite · 检查 | Result · 结果 |
| --- | --- |
| Isolated source snapshot · 独立源码副本 | 553 checks passed across transport, pairing, system audio, interface, lifecycle and recovery. 共 553 项通过。 |
| iPad interface · 平板操作 | Start and stop, portrait and landscape, contrast, tap targets, element descriptions, clipping and traits all passed in the simulator. 模拟器的实际点击、横竖屏与五类辅助功能检查通过。 |
| Independent rebuild · 独立构建 | Both unsigned targets built from the sample configuration and from a separate namespace created with the documented setup tool. 示例配置与自定义示例标识均能构建两端未签名应用。 |
| Earlier versions · 旧版兼容 | The private development checkout also passed 12 cross-version loopback combinations. The public snapshot omits private Git history and those history-dependent jobs. 开发目录另有 12 组跨版本回环测试通过。源码包不附私人历史及依赖历史的脚本。 |

In the isolated run, both directions continued for more than 30 seconds in the simulated background. The wrong key was rejected. No audio ran before the tap or after Stop. When only the tablet microphone carried a test signal, the silent Mac source sent zero reply packets. This checks electronic routing. Physical echo and end-to-end latency require listening on real devices.

隔离运行时，两路在模拟后台持续超过 30 秒。错误配对密钥被拒绝，点击前和停止后均无音频。只有平板麦克风送入合成信号时，静音的 Mac 来源没有发送任何下行音频包。电子回送与扬声器到麦克风的声学回声需要分开判断，实机听感和端到端时延须另测。

[Ready · 准备开始](media/ipad-ready.png) · [In call · 通话中](media/ipad-call.png) · [Stopped · 已停止](media/ipad-stopped.png)

## Device acceptance · 真机验收

Use your own devices, a private network and a willing participant. Verify the original input, output and alert device before starting. Keep other people’s conversations and private notifications out of the test. Avoid posting local logs or screenshots.

1. **Upgrade and standby.** Install both builds under the same identities as the previous pair. Verify the original pairing without creating a new code. Confirm the Mac remains usable while waiting.
2. **Cellular only.** Unplug the tablet, use 5G and exit remote desktop. With the assistant using the default input, start from the tablet and move beyond the range of the Mac microphone. Speak a fresh sentence and check the reply. Check a second application and a system alert. Listen for delayed self-monitoring and verify the Mac speaker stays quiet.
3. **Stop.** Tap the white button with the square. Check that the microphone icon returns, the Mac can hear and answer locally, and the original audio routes are restored.
4. **Picture only.** Repeat with the remote desktop showing the screen, both audio forwarding options off and the voice app in the background. Force-quit only the tablet voice app after a confirmed reply. Wait for connection expiry, then check the Mac again. Start another call only by an explicit tap.

先记录原输入、播放及提示音设备。保持通知内容可公开，避开其他人的对话。保留升级前签名包，原位升级后确认旧配对和本机待命正常。拔线用 5G，先完全退出远程桌面，再只开画面并关闭电脑声音和麦克风转发。每轮都请远离 Mac 说一句新内容，确认助手能听懂，回复、另一应用和提示音只在 iPad 播放，没有明显自听。第一轮按方块停止，第二轮确认已接通后仅上划退出平板端语音应用。每次都要等本机恢复并实际对答。只看界面或设备名无法证明听感。

## Build 17 device results · 第 17 版真机结果

The two locally signed 0.6.0 (17) apps upgraded the previous Mac 16 and iPad 13 installations in place. The device owner confirmed the original pairing and interface. Two unplugged 5G sessions on an iPad mini 6 used the built-in speaker and microphone. Both sessions started with the Mac's built-in microphone and speakers selected.

| Test condition · 条件 | Remote desktop closed · UU 退出 | Screen and controls only · UU 仅画面 |
| --- | --- | --- |
| Conversation from outside Mac microphone range · 远处对答 | Passed · 通过 | Passed · 通过 |
| Assistant heard only on iPad, no obvious self-echo · 助手仅在平板播放，无明显自听 | Owner confirmed · 本人确认 | Owner confirmed · 本人确认 |
| Remote-only microphone samples while routed · 接管就绪时仅使用远端收音的采样 | 188 of 188 | 59 of 59 |
| Network round trip, median / 95th percentile · 网络往返中位数 / 95 分位 | 35 / 130 ms | 36 / 118 ms |
| Original Mac input and local playback restored · 本机收音与播放恢复 | Tap Stop · 点方块停止 | Swipe app away, confirmed timeout · 上划退出后连接超时 |

The owner heard a short Mac text-to-speech phrase and a system alert only on the tablet in each scenario. The first pair was replayed on request. The second session’s short alert had no independent increase in the tablet's audible render count, so that observation relies on the listener. The first session had a temporary pause. The app released local routes and reacquired them on the same connection before the explicit stop. There were buffer underruns and queue trims. Long-term performance remains untested. Network round trip excludes capture, encoding and playback delays.

本机签名的 0.6.0（17）已分别从 Mac 16 和 iPad 13 原位升级，保留原配对和授权。两轮均为 iPad mini 6 拔线使用 5G、内置麦克风和扬声器。本人确认远处能对答，Mac 保持安静，朗读与系统提示都只在平板听到。第一轮按本人要求重放一次。第二轮短提示音的可听播放计数没有单独增长，该声以听感为证。首轮短暂暂停，先释放本机声音，随后在同一连接恢复接管，最后点击方块停止。记录中有缓冲不足与队列裁剪。两次短测无法推断长期稳定性，网络往返也不能代表端到端音频时延。

## Scope of the evidence · 验证边界

These hardware results cover an upgrade on previously paired devices. A fresh installation, pairing and first call on a different Mac and iPad have not been verified end to end. The source package uses an example namespace. A build using your own identifiers needs its own signing, pairing and device check. The UI audit ran on the simulator. Other device models, long calls, dedicated headphone tuning and a human VoiceOver session were outside this validation. No private diagnostics or personal call content are included.

上述真机验证覆盖已配对设备的原位升级。另一组 Mac 和 iPad 从安装、配对到首次通话的完整流程尚未实机验证。此源码使用示例标识，自行构建后需要独立签名、配对和实机核验。界面审计在模拟器中完成。其他机型、长时间通话、耳机专项与真人 VoiceOver 体验未在本轮验证。包内不包含私有诊断或真人通话内容。
