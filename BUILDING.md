# 源码构建

工具链：Flutter 3.50.x、JDK 21、Android SDK 36、NDK 28.2；Windows 使用 Visual Studio 2022 C++ 构建工具与 Windows SDK。Apple 开发构建须 macOS + Xcode + CocoaPods。

```sh
cd native
flutter pub get --enforce-lockfile
flutter analyze
flutter test
flutter build apk --release --no-pub
flutter build windows --release --no-pub
```

各平台在其受支持的宿主系统执行对应构建命令。普通分发 APK 必须使用自己控制的签名密钥；不同签名不可直接覆盖正式包。Windows 应完整分发 Release 目录与依赖 DLL，正式安装包无需手动复制 DLL。

在包含 Apple Runner 的快照上参考 [Apple 构建](native/apple_shared/README.md)；该文件在早期 v0.7.4 源快照不存在。macOS 和 iOS 需分发签名，macOS 正式分发还需公证。未签名的真机 Runner.app 不能直接安装。

云服务源代码、容器配置及部署说明见 [deploy/cloud](deploy/cloud/README.md)。可独立部署 HTTPS；本仓库不包含生产配置、密钥或数据。通过 `--dart-define=PACE_CLOUD_ORIGIN=https://your-host.example` 配置自有服务。勿用真实账号或真实日历测试。

Python 测试：
```sh
python -m pip install -r requirements.txt -r requirements-sync.txt
python -m unittest discover -s tests
```
