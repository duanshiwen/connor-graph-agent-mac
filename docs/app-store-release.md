# Mac App Store / TestFlight 发布

本文件记录商店构建流程，不表示已完成 Apple 上传验证或可以立即提交审核。

## 构建配置

- Scheme：`ConnorGraphAgentMacApp-AppStore`；Configuration：`AppStore`。
- 与现有 Debug / Release / Ad-hoc DMG 独立，沿用当前 Bundle ID `com.shiwen.connor-graph-agent-mac` 和项目版本号。
- AppStore 配置不继承旧的 `65H6S5LS3P` 团队。必须使用福强段提供的真实 Team ID；如果原 Bundle ID 已属于其他团队，需由持有人确定可注册的新 ID 或转移方案，并同时更新 App 记录及构建设置。
- 开启 App Sandbox 和 Hardened Runtime，不启用调试授权、关闭库验证、任意文件访问或临时沙盒例外。
- 按功能声明网络客户端、OAuth 本地回调服务器、用户选择的文件读写、安全书签、摄像头、音频输入、联系人、日历和位置权限。系统授权仍需用户同意。
- 同时构建 arm64 / x86_64；Rust 搜索 dylib 同样按两个 Rust target 编译并合并。dylib 在进程内加载，无需子进程继承权限。
- 主 App 包含 `Configuration/PrivacyInfo.xcprivacy`，声明偏好、容器/用户选择文件时间戳及计时所用 API 原因。它不是完整的数据收集声明，也不替代 App Store Connect 的 App 隐私表；依赖 SDK 的声明仍须分别检查。

## 沙盒行为

Application Support 使用系统 API，商店版数据进入应用容器。不会自动读取或搬移原 Ad-hoc 版 `~/Library/Application Support/Connor`，两个版本的数据不能视为自动迁移完成。

设置和聊天中的目录选择保留 NSOpenPanel 返回的安全作用域 URL，保存书签并在启动时恢复；输入路径、使用旧会话目录或最近目录时，尚未授权的目录会要求重新选择。OS 文件访问授权不替代会话本身的工具策略。

商店版显式拒绝任意 Shell、外部 stdio MCP 和命令行附件解析器；使用内置文件工具、原生附件解析和远程 MCP。此限制仅由商店版 Info.plist 分发标记启用。系统自带的 ZIP/预览/Git 等子进程仍继承系统沙盒限制，必须实测，不承诺所有命令在沙盒内可用。未下载、注入或包装外部解释器以绕过沙盒。

## 无证书归档检查

需要 Xcode、可用的 SwiftPM/Cargo 依赖、rustup stable，以及以下 Rust targets：

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
Scripts/package-macos-app-store.sh archive --unsigned
```

产物默认位于 `.build/app-store/Connor.xcarchive`。这个产物仅验证编译和包结构，没有有效分发签名，不能上传、导出或用于证明沙盒运行正常。已有归档不会被覆盖；重建时使用新的 `--archive-path`。

## 签名、导出及上传

福强段处理证书资源权限，在该团队注册 App ID，并在 App Store Connect 创建相同 Bundle ID 的 macOS App。需要可用的 Apple Development/Distribution 签名及相应 Mac 安装包分发签名能力；由 Xcode 自动管理签名，不在仓库存储证书、私钥或口令。

将 `TEAM_ID_FROM_ACCOUNT_HOLDER` 替换为真实的十位 Team ID，将版权替换为实际权利人，并为每次上传递增 build number：

```sh
export CONNOR_APP_STORE_TEAM_ID=TEAM_ID_FROM_ACCOUNT_HOLDER
export CONNOR_APP_COPYRIGHT='Copyright © 2026 实际版权持有人'
Scripts/package-macos-app-store.sh archive --build-number 150 \
  --archive-path "$PWD/.build/app-store/Connor-150.xcarchive"
Scripts/package-macos-app-store.sh export \
  --archive-path "$PWD/.build/app-store/Connor-150.xcarchive"
```

导出默认只写本地 `.build/app-store/export`。只有明确选择 `upload` 才会上传：

```sh
Scripts/package-macos-app-store.sh upload \
  --archive-path "$PWD/.build/app-store/Connor-150.xcarchive"
```

App Store 导出选项采用 `app-store-connect`，`testFlightInternalTestingOnly=false`，因此不会把构建锁定成仅限内部测试。导出和上传前检查 AppStore 标记、隐私资源、用途文案、所有 Mach-O 架构、嵌入搜索库、签名完整性、主程序沙盒授权、签名团队和描述文件到期时间。Xcode/Apple 仍会执行各自的服务端验证。

## 提交审核前仍需完成

以下是实际送审门槛，不能以“已配置沙盒”代替：

- [ ] 福强段团队的签名权限、真实 Team ID、App ID、描述文件及 App Store Connect macOS App 记录。
- [ ] 使用真实团队签名归档并通过 Xcode 导出/Apple 上传验证，处理完成后能在 TestFlight 看到构建。
- [ ] 签名沙盒版本实测：首次启动、退出重启、目录书签恢复/失效重授权、附件导入导出、会话持久化、Rust 搜索、WKWebView、网络与 OAuth 本地回调；联系人、日历、位置、相机、麦克风和语音分别测试允许/拒绝路径。
- [ ] 旧版数据的用户主动迁移方案及验证。禁止为迁移申请任意文件访问。
- [ ] 账号删除的 UI、密码复核、客户端与后端接口现已实现，见 [六端账号注销契约](account-deletion.md)。送审前仍须部署后端迁移与接口、核对保留规则，并在真实账号/设备上验收。
- [ ] 完整且可访问的隐私政策、第三方 AI 数据使用告知与同意、实际 App 隐私数据收集披露、第三方 SDK 隐私/签名核查。
- [ ] 审核账号及说明、截图、描述、支持 URL、年龄分级、版权、分发地区，以及按真实加密用途填写出口合规；配置没有预填“不使用加密”。
- [ ] 若选择中国大陆，按 Connect 当前要求提供 AIGC/安全评估/备案材料；欧盟分发按实际身份填写交易商状态。

## 本次验证记录（2026-12-11）

- 修正后的完整 AppStore 无签名归档成功：`.build/app-store/Connor-account-deletion-20261211.xcarchive`。最终归档的结构检查通过，确认商店分发标记、权限用途文案、隐私清单及嵌入搜索库；主程序、Rust 搜索 dylib、MailCore 共三个 Mach-O 均含 arm64 / x86_64。验证后用户已清理构建目录并确认无需重新生成，因此当前不保留本地归档文件。
- 首次归档缺失的自定义分发标记已改由 `Configuration/AppStore-Info.plist` 生成，最终产物已通过验证；旧 `.build/app-store/Connor.xcarchive` 不作为交付产物。
- Mac 账号与同步恢复定向回归：`swift test --jobs 2 --filter 'AppUserIdentityStoreTests|AccountSyncRecoveryTests'`，49 项通过。没有运行完整单元测试集。
- Shell 语法、所有新增 plist / entitlement / scheme 的解析检查及 `git diff --check` 通过。打包脚本参数错误、无签名导出拒绝、已有归档保护、无效归档拒绝检查通过。
- 无签名归档没有验证签名、描述文件、沙盒实际运行、Apple 上传或 App Review。仍须使用福强段团队权限完成上述送审清单；账号删除后端也需先部署。

## 参考资料

- [Apple：配置 macOS App Sandbox](https://developer.apple.com/documentation/xcode/configuring-the-macos-app-sandbox)
- [Apple：沙盒文件访问](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)
- [Apple：分发测试和正式版本](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases)
- [Apple：Required reason API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)
- [Apple：App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
