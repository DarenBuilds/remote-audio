# Security and privacy · 安全与隐私

## Reporting a vulnerability

Please keep reports private. If the repository offers **Security → Report a vulnerability**, use that form. If it is unavailable, request a private reporting channel from the maintainer without posting technical details. If no private route is available, hold the report until a private channel is established. The project does not guarantee a response time.

Include affected versions, normal prerequisites, expected and observed behavior, impact and a minimal example with invented device names and synthetic inputs. Never include a QR code, link, key, account, private IP, full log, diagnostic file, profile, private recording or live device identifier. Do not test another person's devices. Wait for a coordinated fix before public disclosure.

## What the app can do

- The Mac listens only on a qualifying tunnel address. Pairing links contain a secret. A fresh DTLS 1.2 pre-shared key handshake authenticates each session. Tailscale supplies the private network independently. Limit its rules to your devices.
- The Mac can receive microphone input. The user must explicitly allow a paired device to receive system audio. The system mix can include messages and other applications' calls. Stop before handling sensitive material. Keep UU audio and mic forwarding off.
- The apps keep their pairing data in Keychain. Local state can include a paired name, address or acknowledgement. Diagnostic snapshots contain state and counters. The apps do not write call recordings. Other applications can process what they receive. Keep local stores, Xcode logs, simulator data and test attachments private.
- If a device or pairing code is lost, stop the call, revoke the device's system audio authorization, pause standby, remove the lost device's tailnet access and make a new independent pairing on trusted devices. Check the active slot. Recovery records can remain in Keychain. Do not reactivate a compromised pairing. No reset of the login keychain is required.

## 私下报告

若仓库已启用 GitHub 私密漏洞报告，请从 **Security → Report a vulnerability** 提交。若尚未启用，只向维护者询问私下联系渠道，不在公开问题区描述细节。没有安全渠道时请先保留报告。项目无法保证固定的响应时间。

请提供受影响版本、必要条件、预期行为、实际影响和使用虚构设备名及合成输入的最小复现。请勿附二维码、配对链接、真实地址、账号、私钥、设备标识、录音、诊断原件或完整日志。仅在自己的设备上验证，等修复协调后再披露。

Mac 只在符合条件的私网隧道地址上等待连接。每次连接重新完成 DTLS 配对认证。授权整机声音后，其他应用的通知或通话可能被听到。处理敏感内容前请先停止。配对记录存于钥匙串，本机状态和诊断文件也应保密。应用不写入通话录音，其他应用仍可能处理接收的声音。

若遗失设备或泄露配对码，先停止通话，在 Mac 撤销整机授权、暂停待命，从私网移除丢失的设备，再在可信设备上另建独立配对。核对当前设备槽位。旧记录可能为恢复而保留，请勿重新启用泄露的配对。
