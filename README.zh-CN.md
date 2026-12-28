<img src="assets/brand/remote-audio-master.png" width="74" align="left" alt="Remote Audio 麦克风">

# Remote Audio · 远程音频

**让 Mac 留在家里，让 AI 助理跟着你走。**

[English](README.md) · [安装与配对](docs/SETUP.zh-CN.md) · [版本记录](CHANGELOG.md) · [安全与隐私](SECURITY.md)

Remote Audio 是家里 Mac 上 Personal Agent 的远程语音入口。配对后，在 iPad 上点一下就能用它收音，听到助手回复、其他应用声音和系统提示音。停止通话或确认断线后，Mac 自动恢复本机收音和播放。

需要看屏幕或操作 Mac 时，让 UU 等远程桌面负责画面和控制，关闭它的电脑声音和麦克风转发。Remote Audio 通过私网独立传送双向音频，外出用 5G 也能通话。

> **重要：使用 Remote Audio 时，请关闭 UU 等远程工具的电脑声音和麦克风转发。** 如果两条音频链路同时开启，可能产生回声或重复播放。UU 仅负责画面和操作，双向音频由 Remote Audio 独立处理。

**v0.6.0（构建 17）· 源码发布。** 请从 Releases 下载源码，按[安装教程](docs/SETUP.zh-CN.md)自行构建、签名和配对。

<table>
  <tr>
    <td valign="top" width="52%">
      <img src="docs/media/mac-ready.png" alt="Mac 已就绪，提示在 iPad 开始通话" width="320"><br>
      <img src="docs/media/mac-call.png" alt="Mac 通话中，可以停止通话" width="320">
    </td>
    <td valign="top">
      <img src="docs/media/ipad-call.png" alt="iPad 正在通话，方块按钮可以停止，双向通话已开启" width="310">
    </td>
  </tr>
</table>

[观看 iPad 开始和停止的无声短片](docs/media/call.mp4) · [查看横屏界面](docs/media/ipad-landscape.png)

图中是构建 17 的实际 SwiftUI 界面。Mac 窗口由应用原生视图渲染，iPad 截图和无声演示来自隔离模拟器，使用合成信号并遮蔽了测试地址。另见[真机验证记录](docs/VALIDATION.md)。

## 一次设置，以后在 iPad 点一下

1. 在同一私有 Tailscale 网络里连接两台设备，为 Mac 单独安装 BlackHole 2ch。按[教程](docs/SETUP.zh-CN.md)自行构建和签名，两端扫码配对。
2. 在 Mac 点「开始通话」，读完范围说明后由本人决定是否「允许并待命」。看到「已就绪」就可以关闭窗口，保留菜单栏应用。
3. 保持 iPad 的「双向通话」开启，点麦克风大圆按钮并说话。通话接通后，跟随系统输入的应用改用远端收音，普通播放在 Mac 静音，声音送往 iPad。
4. 点 iPad 的方块大圆按钮结束，或在 Mac 点「停止通话」。正常停止或确认断开后，恢复原收音和本机播放。中途自行换过输入时，会保留你的选择。

**先确认你愿意共享整台 Mac 的声音。** 通知、网页和其他通话可能包含私人内容。只在本人有权使用的设备上开启，并提前取得相关人员的同意。待命不采集整机音频。配对码包含密钥，请勿截图或转发。

## 适用范围

- 整机音频需要 macOS 14.2 或更新版本、iOS 或 iPadOS 17 以上、BlackHole 2ch 和私网。Mac 需保持唤醒并联网。iPad 可用内置麦克风和扬声器，耳机可选。iOS 端也可为 iPhone 构建。
- 已配对的 Mac 和 iPad mini 6 原位升级后，通过了两轮 5G 对答、主动停止和意外断线恢复测试。其他设备从零安装到首次通话的完整流程、iPhone 真机通话仍待验证。
- 应用通过私网以 DTLS 1.2 和预共享密钥加密传输，不保存录音。接收声音的助手和其他应用按各自隐私政策处理。
- 应用固定使用物理麦克风、设备不可用或无法安全隔离音频时，系统可能中止接管。受保护内容、静音通知、硬件直出声音不保证可传送。参见[兼容性和排查](docs/SETUP.zh-CN.md#兼容性和排查)。
- 界面主要使用简体中文。本次只发布源码，不提供 Mac 安装包、iOS 安装包、TestFlight 邀请或应用商店版本。开发者可参考[验证方法](docs/VALIDATION.md)和[贡献指南](CONTRIBUTING.md)。

## 来源和许可

Remote Audio 基于 [wherexml/remote-microphone](https://github.com/wherexml/remote-microphone) 二次开发，将原版从手机到 Mac 的单向麦克风输入扩展为整机双向音频桥，沿用上游的私网配对和音频编码设计。新增工作包括整机声音下行、双向播放与回声控制、按设备授权、输入接管和恢复、中断重连、配对升级保护及两端界面。

源代码沿用 [MIT 许可](LICENSE)，保留原始版权声明。BlackHole 由用户独立获取，源代码适用 GPL-3.0，官方二进制和安装器另有权利声明。详见[第三方说明](third-party/README.md)。本项目不附带驱动。
