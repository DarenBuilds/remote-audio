# Contributing · 贡献指南

Please keep changes small enough to review and reproduce. Discuss changes to recording scope, pairing compatibility, automatic routing or data retention before implementing them. For security issues use the [private reporting guidance](SECURITY.md).

## Local checks

Use a fresh source directory. The exact toolchain and the full offline procedure are in [Validation](docs/VALIDATION.md). Start with the smallest relevant checks.

```sh
zsh scripts/build-local.sh --unsigned
zsh scripts/test-duplex.sh
zsh scripts/test-brand.sh
zsh scripts/test-system-audio.sh
```

Run `zsh scripts/verify-duplex.sh` followed by `python3 -B scripts/verify-tablet-ui.py` before a release. Do not run concurrent suites on the same checkout. Retain local evidence privately. Report simulator and hardware results separately.

## Send a focused change

- Describe the scenario, expected behavior, actual behavior, OS versions and tests. Keep a failing regression case when practical.
- Keep app names and buttons accessible in Chinese. Check portrait and landscape, call and standby, long warnings and permission denial.
- Use synthetic loopback signals and isolated stores. A user must initiate live audio tests. Do not silently activate a microphone, share system audio, expand a listening address or modify a manual device selection.
- Keep signing assets, local identifiers, profiles, real diagnostics, pairing links, recordings and private addresses out of source and Git history. Check the staged diff and image metadata. Update both READMEs for user-facing changes. Preserve original copyright and dependency notices.
- Keep product code compatible with the MIT license. Do not submit drivers, vendor installers or unlicensed media.

## 中文

请一次提交一项清楚的改动，说明使用场景、预期、实际结果、系统版本和可重复的验证步骤。请先讨论录制范围、配对兼容、自动切换或数据保留方面的变化。安全问题请按[私下报告说明](SECURITY.md)处理。

优先使用合成声音、回环网络和隔离存储。完整命令见上文，按顺序执行。分别记录模拟器结果与真人设备结果。真机通话由设备本人启动，不能擅自切换麦克风、扩大监听范围或分享整机声音。检查横竖屏、较长提示、权限拒绝和无障碍。涉及用户操作的改动需同步更新中英文说明。保留原作者版权与第三方许可。提交前检查暂存差异、图片元数据和历史记录，排除所有私有配置、身份、日志和录音。
