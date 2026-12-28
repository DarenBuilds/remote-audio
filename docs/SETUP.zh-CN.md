# 在自己的 Mac 和 iPad 上使用

[返回首页](../README.zh-CN.md) · [English](SETUP.md) · [验证与验收](VALIDATION.md)

请从 **v0.6.0** 的 Releases 页面下载并解压 ZIP 或 tar.gz 源码包。[实机记录](VALIDATION.md)覆盖已经配对的设备原位升级。新设备从首次安装、配对到通话的完整流程仍待实机验证。

第一次设置请把两台设备放在身边，先结束其他通话。以下步骤面向自行构建者。若已有同一签名身份的安装，升级前保留两个可用包，记下原输入设备，继续使用原团队和应用标识。重新命名的独立构建会使用自己的存储空间，需要单独配对。

## 1. 准备设备和私网

- Mac 整机通话需要 macOS 14.2 或更高版本。iPad 和 iPhone 目标最低为系统 17。开发需要完整 Xcode、匹配的 iOS SDK、Python 3、Ruby 和 `xcodeproj` gem。可用 `gem install --user-install xcodeproj -v 1.27.0` 安装项目生成器。普通项目也可用 XcodeGen，隔离模拟器测试仍需要 Ruby 生成器。
- 从 [BlackHole 上游](https://github.com/ExistentialAudio/BlackHole) 单独取得并安装 **2ch** 版本。用「音频 MIDI 设置」确认它可见，保留原来的 Mac 默认输入和输出。不要启用麦克风监听。
- 两台设备安装并登录 [Tailscale](https://tailscale.com/kb/1017/install)，确保同一私网允许移动端访问 Mac 的 UDP 48140。应用只绑定当前 Mac 上已启用的 Tailscale IPv4 隧道地址，不需要公网端口映射。不要把地址、配对码、网络配置或私钥贴到问题报告中。

## 2. 自行构建与签名

在解压后的项目根目录运行。未签名产物用于检查代码和资源，不能直接安装到真机。

```sh
zsh scripts/build-local.sh --unsigned
cp -n project.local.example.yml project.local.yml
```

编辑本机的 `project.local.yml`，将 `BUNDLE_PREFIX` 改为自己控制的反向域名，使用小写字母、数字和点。`DEVELOPMENT_TEAM` 填 Xcode 中所选团队的十位标识。不要提交这份文件。以下命令生成一份独立源码副本，在副本内应用你的标识，原始源码保持可复查。

```sh
personal="$(python3 scripts/prepare-personal.py)" && cd "$personal"
zsh scripts/build-local.sh --unsigned
open RemoteAudio.xcodeproj
```

1. 在 Xcode 的账号设置里登录自己的 Apple 账号。依次选择 `RemoteMicMac` 和 `RemoteMicPhone` 目标，在 Signing & Capabilities 选同一团队，开启自动管理签名，确认两个 Bundle ID 分别以 `.mac` 和 `.phone` 结束。两个产品的显示名都是 Remote Audio。
2. 先选 `RemoteMicMac` 和 My Mac 运行。若需要保留自己的开发包，在同一副本运行下面的命令。生成的 ZIP 位于 `build/RemoteAudio17/Local-…`，仅限本机开发用途，解压后可将应用放入个人「应用程序」。同一时间只运行一个 Mac 副本。
3. 数据线连接并解锁 iPad，核对设备后按系统要求信任 Mac，必要时由本人启用开发者模式。在 Xcode 选 `RemoteMicPhone` 和这台设备，运行安装。已有设置和配对应通过同身份原位升级保留，请勿先卸载。

```sh
zsh scripts/build-duplex.sh mac
zsh scripts/package-mac.sh
```

## 3. 配对和授权

1. 在 Mac 点右上角二维码，选 iPad 或 iPhone。首次使用时确认本机 Tailscale 地址，点「另建独立配对…」，阅读提示后点「保留原记录并新建」。如已有同一安装的记录，优先用「恢复配对」，由本人处理钥匙串提示。待命时如需切换配对，先「暂停待命」。
2. iPad 点右上角二维码 →「扫描二维码」，只扫描自己 Mac 上的码。摄像头仅用于扫码。也可在安全环境内粘贴完整配对链接，只有 IP 无法完成配对。核对 Mac 名称和地址。若提示上次配对，确认设备无误后再「继续使用」。
3. Mac 点「开始通话」。只有愿意让该设备在通话期间听到**所有应用和通知**时才点「允许并待命」。已就绪后，iPad 保持「双向通话」开启，点麦克风圆按钮并说话。按系统提示决定是否授予本地网络、麦克风和 Mac 录制系统音频的权限。拒绝后可停下检查，无需重置钥匙串。
4. 移动端显示「通话中」后，测试远处说话、在 iPad 听 Mac 的一段朗读和系统提示音。结束时点带方块的大圆按钮，等图标变回麦克风。到 Mac 前确认本机能正常听说。
5. Mac 菜单栏 →「通话设置与诊断…」可暂停待命、撤销授权或展开诊断。Mac 版本显示在设置底部，移动端在配对页「关于」。iPad 和 iPhone 配对分开保管，一次只使用一台。若关闭「双向通话」，按钮变成「开始传声」，只把麦克风送给 Mac。

## 兼容性和排查

| 现象 | 先做什么 |
| --- | --- |
| 未连接或频繁重连 | 确认 Mac 已唤醒、两端 Tailscale 在线、私网策略允许访问。地址变动后在 Mac 配对面板「确认地址」。 |
| 通话未接通或无声音 | 让语音应用使用系统默认麦克风，检查 BlackHole 2ch、Mac 系统音频录制权限和 iPad 的双向开关。实际权限名称可能随系统版本变化。 |
| 自己的声音重复 | 关闭 UU 的电脑声音与麦克风转发，关闭其他音频监听。内置扬声器依赖设备回声处理能力。 |
| 其他应用抢占声音 | iOS 允许时会恢复。明确停止或被系统长时间中断后需本人重新开始。拔出耳机后先检查当前播放设备。 |
| 结束后本机无声 | 等待断连确认。若原设备已取下，请接回。若出现「恢复本机」，确认愿意改用内置麦克风后点击。应用不会覆盖你手动选定的新输入。 |

Mac 的部署目标为 14.0，双向整机录制依赖 14.2 起提供的 Core Audio process tap。硬件、系统版本和权限可能限制可用性。首次使用请留在设备旁。应用使用全局混音和录制期间静音，不改变系统输出音量。受保护媒体、其他硬件直通和本来就无声的通知不保证可回传。网络延迟、系统后台限制和独立锁定音频设备的应用都会影响体验。

## 分发边界

- [个人免费团队](https://developer.apple.com/help/account/basics/about-your-developer-account/)的设备描述文件通常自签发起 7 天到期，届时需要重新构建安装。开发签名的 IPA 受描述文件和已登记设备限制。
- 如需公开分发 Mac 版，需另行准备合适的 Developer ID 签名、[公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)和干净环境测试。本项目未完成公开分发流程。不要关闭 Gatekeeper 或分享个人开发证书。
- 要自行组织 iOS 测试，加入 Apple Developer Program，准备唯一标识、App Store Connect 应用记录、隐私资料、测试说明及[出口合规判断](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/)。核查源码中的加密声明是否适用。经权利人确认后才可在 Xcode 归档、验证并上传，随后在 App Store Connect 分配测试组。首次外部测试需通过 Beta 审核。单个构建最长测试 90 天，详见 [TestFlight 官方说明](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)。本次没有公开 TestFlight 构建。
