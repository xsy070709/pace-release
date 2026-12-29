# macOS 和 iOS 开发构建

两个 Runner 共用本目录的 EventKit 和钥匙串实现。最低部署版本为 macOS 12 和 iOS 15。安装包版本沿用 `native/pubspec.yaml`。正式发布需完成[签名与设备验收](../../docs/release-management.md)。

## 本机构建

在已配置 Flutter、Xcode、iOS 模拟器和 CocoaPods 的 Mac 上进入 `native/`。本次使用 Flutter 3.50.1、Xcode 27.3 和 CocoaPods 1.17.0。Xcode 使用 Swift Package Manager 解析依赖，`open_filex` 在 iOS 仍需 CocoaPods。

```sh
flutter pub get --enforce-lockfile
flutter build macos --release --no-pub
codesign --verify --deep --strict --verbose=2 build/macos/Build/Products/Release/pace.app
flutter build ios --debug --simulator --no-pub
flutter build ios --release --no-codesign --no-pub
```

- macOS 产物为 `build/macos/Build/Products/Release/pace.app`。本机签名不能代替 Developer ID 签名和公证。切换调试与发布构建后，如果增量编译的产物在验签时提示 `App.framework` 已修改，可执行 `flutter clean`，再从依赖安装开始重建和验签。
- iOS 模拟器产物为 `build/ios/iphonesimulator/Runner.app`。真机构建 `build/ios/iphoneos/Runner.app` 未签名，无法直接安装。要在设备上调试，用 Xcode 打开 `ios/Runner.xcworkspace`，为 Runner 选择开发团队、可签名的应用标识和目标设备。
- 默认应用标识为 `com.pace.pace`。修改标识后，旧应用的工作区和钥匙串密钥不会自动迁移。请勿提交团队配置、证书或账号数据。

## 用测试日历验证

1. 在 Apple 日历准备单独的可写测试日历。需要云同步时，先点步调「概览」右上角的云朵，填写可信的 HTTPS 服务地址并登录测试账号。本地构建默认没有服务地址或私有服务证书。按需通过 `--dart-define=PACE_CLOUD_ORIGIN=https://your-host.example` 指定默认地址。
2. 点云朵右侧带勾的日历，授予完整日历访问权限。勾选测试来源，点「读取并同步」。连续读两次，检查同一条日程只有一份。已登录时，导入内容会进入账号工作区并参与同步，云朵面板显示同步结果。
3. 在步调新建一条整分钟、时长至少 15 分钟的日程。点「写入手机日历」，确认可写的目标后点「继续」。在 Apple 日历核对标题、时间、地点和说明。改名再写回，确认原件已更新且没有新增副本。如有对端修改，先在界面核对差异。
4. 开启增量日程同步的账号可在前台连接日历。已启用自动同步时须先停用它，才能切回手动读写。初次操作请用空白测试账号，留意其他设备的客户端版本和工作区。

读取范围从本地今天零点前 365 天起，到后 731 天的零点止。写入要求整条日程在范围内。全天日程结束日不包含当天。循环与例外、邀请、已取消和无法安全识别的原件会跳过或要求核对。保留系统原件的提醒，不自动传播删除。Apple 端当前未接入后台日历任务、原生通知、桌面小组件或助手服务。

## 回归

```sh
flutter test --no-pub --concurrency=2
flutter test --no-pub -d macos integration_test/apple_channels_test.dart
```

通道测试只验证合成会话和权限状态。iOS 日历写入测试另需指定**全新、未登录个人账号的测试模拟器**。下例中 `SIM_ID` 为该模拟器的 UDID，可通过 `xcrun simctl list devices` 查看。先启动该模拟器并安装上面的模拟器构建，再执行以下命令。若更改了应用标识，授权命令也需对应修改。

```sh
xcrun simctl install "$SIM_ID" build/ios/iphonesimulator/Runner.app
xcrun simctl privacy "$SIM_ID" grant calendar com.pace.pace
flutter test --no-pub -d "$SIM_ID" integration_test/apple_channels_test.dart
flutter test --no-pub -d "$SIM_ID" --dart-define=PACE_EVENTKIT_TEST_SIMULATOR="$SIM_ID" integration_test/apple_eventkit_test.dart
```

写入测试核对模拟器容器路径后，在第一个可写日历新建一条合成日程，验证重试、改名和过期写入保护。测试日程保留在该模拟器内，便于手工核对。未指定模拟器时跳过写入测试。
