# CarWithin 项目约定

## Android 与 iOS 功能和界面同步（强制）

- 无论需求是否明确提出双端同步，即使只提到 Android 或 iOS、只提供一端截图，每次新增、调整、删除功能或修复问题时，都必须检查另一端，在同一任务中同步适用的功能和界面。若另一端已符合要求，核对即可。
- 实现前对照两端现有逻辑和实际界面。已有共用功能以 iOS 为界面参考，按本次需求同步业务逻辑、连接流程、默认值、首页卡片、子页面入口、返回路径、信息层级、控件顺序、文案和交互。
- 逐项核对两端在未启动、预览中、连接中、运行中、停止和失败等状态下的显示与操作。交付时说明两端的同步和验证结果，标明未验证项。
- 用户明确限定只改一端时遵守该范围。CarPlay、CarLife、权限、后台运行及硬件等平台差异使用各端原生能力处理，保留平台特有功能，并说明必要差异及原因。

## 小牛投屏的平台差异

- iOS 和 Android 均支持「仪表 Wi-Fi」和「兼容 Wi-Fi」（通过蓝牙开启仪表热点，手机加入）。两端同步维护连接流程、车型预设、设置入口、导入恢复及使用说明。地图和骑行仪表投屏也由双端共同支持。
- 仅 iOS 提供「外部 Wi-Fi」（手机加入外部热点）。仅 Android 提供「手机 Wi-Fi」（手机开热点，仪表加入，含临时和系统热点）、Wi-Fi Direct（P2P 直连）和手机屏幕投屏。导入或恢复预设时也要核对平台支持情况。
- Android 连接菜单依次为仪表 Wi-Fi、手机 Wi-Fi、Wi-Fi Direct（P2P）、兼容 Wi-Fi。
- NX Pro、FX Pro、NXT Ultra、FXT Ultra 的 2025 款双端默认使用兼容 Wi-Fi，Android 车型预设副标题显示「手机 Wi-Fi/兼容 Wi-Fi」。NX 风速 Pro 2026 在 iOS 默认使用仪表 Wi-Fi，在 Android 默认使用 Wi-Fi Direct。

## Android Release 本地统一签名

- 每次获准发布 Android Release 时，从 GitHub Actions 下载目标提交成功构建的 `CarWithin-NIU-release-apk`。核对提交、构建产物摘要和 `SHA256SUMS.txt`，仅使用其中的 `*-release-unsigned.apk` 在本机签名。
- 固定使用本机 `%LOCALAPPDATA%\CarWithin-NIU\Signing` 中的发布密钥，别名 `carwithin-release`。唯一允许的签名证书 SHA-256 为 `E37E394992C6E61D382DED86F12EFFF865E823A88ED27CE5A535D2E7F2CD161D`。密钥不可用或证书不一致时停止发布，禁止自动生成或改用其他密钥。
- 发布前核对包名、版本、对齐、APK 签名和证书指纹。Android 仅发布通过验证的本地签名 APK 和对应的 SHA-256。禁止发布 Actions 的临时测试签名包、未签名包、原始压缩包或 Debug 包。
- 密钥库、私钥、密码及其 DPAPI 文件只保存在本机，禁止写入 Git、Actions、发布附件或日志。不得把密码放在命令行参数中。

## 新增车型预设

- 每次新增车型预设，由 GPT（ChatGPT / Codex）负责设计、绘制和修订车型 Logo 线稿，并写入双端图标资源。OpenCode 负责其余代码实现和项目编译，保留 GPT 绘制的图形。
- 参考对应车型的侧视图，沿用列表中的朝向、比例和线宽。保证车底、脚踏和车轮衔接完整，在小尺寸下也能看清车型特征。
- 同步更新 iOS 的模板 SVG、Android 的 VectorDrawable 及两端车型映射。用同一份矢量路径，核对车型预设页实际显示效果。
