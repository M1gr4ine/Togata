# 翻译 API 迁移

桌面端从「存储与隐私」进入，手机端从「我的 → 设备与资料」进入。选择「迁移翻译 API」。[设置入口](settings.dart)仅在用户操作时读取保险库、剪贴板或文件。手机使用系统文件选择器，桌面复制或读取整段密文，二者可用 UTF-8 文本文件互传。

1. 在原设备选择配置，按需开启「同时导出所选配置的密钥」，并输入两遍独立长口令。口令至少 8 个字符，无法恢复。密文和口令请分开传递。
2. 在新设备解锁并核对服务地址和模型。选择要导入的配置，按需开启「同时导入所选配置的密钥」。改选配置后需重新开启此项。
3. 确认后，新增配置在本机加密保存，默认停用。原配置和默认项不变。相同配置跳过，同名但内容不同的配置自动编号。最多保留 20 项。请到「字幕翻译 API」核对后手动启用。

[配置合并](api.dart)只处理 `togata.translation-api` 第 1 版。只传递名称、服务地址、模型和用户明确选择的密钥。设备标识、启用状态、默认项与观看记录均不迁移。原有的桌面 `Vault`、移动端 `MobileTranslationStore` 继续负责本机读写。

[共享编解码器](codec.dart)同时供历史同步调用。通过 `PortableBridge` 调用 [Rust 模块](../../stream/core/src/portable.rs) 的 `portableSeal` 和 `portableOpen`。两者均接收 `passphrase`，分别接收 `data` 或 `envelope`，结果在 `value`。第 1 版使用 aws-lc-rs 的 PBKDF2-HMAC-SHA256 和 AES-256-GCM，固定 600000 次迭代。口令保留首尾空白，不写入文件。迁移模块只接受通过认证并且符合独立结构的配置数据。

## 离线复测

按[构建与测试](../../BUILDING.md)配置本机工具链，准备依赖缓存。在项目根目录的 x64 开发者环境运行以下命令。Flutter 测试使用隔离目录和模拟系统通道。独立 Dart 程序核验 Windows 本机动态库，无需启动播放器。

```powershell
dart analyze lib/portable test/ultra_portable_test.dart test/ultra_portable_ffi.dart
flutter test --no-pub --reporter expanded test/ultra_portable_test.dart
$dir = '_work/ultra-portable'
New-Item -ItemType Directory -Force -Path "$dir/media" | Out-Null
cargo test --offline --locked --lib --manifest-path stream/core/Cargo.toml --target-dir "$dir/core" portable::tests
cargo rustc --offline --locked --lib --manifest-path stream/core/Cargo.toml --target-dir "$dir/core" --crate-type cdylib
Copy-Item -LiteralPath "$dir/core/debug/togata_core.dll" -Destination "$dir/media/togata_core.dll"
dart compile exe test/ultra_portable_ffi.dart --output "$dir/check.exe"
& "$dir/check.exe"
```
