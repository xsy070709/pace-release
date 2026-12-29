# Android 系统日历联调桥

安装后的原生调试页用于授予日历权限、选择来源日历和手动同步一轮。需要 Android 8.0 或更新系统，以及启用 USB 调试的安卓真机。

## 构建和运行

用 Android Studio 打开本目录，选择已安装的 Android SDK 36，使用 JDK 17 或更新版本。命令行可设置 `ANDROID_HOME` 后执行 `gradlew.bat :app:assembleDebug`。构建使用 Gradle 8.8 和 Android Gradle Plugin 8.6.1。APK 位于 `app/build/outputs/apk/debug/app-debug.apk`。

在 Windows 上从仅含 ASCII 字符的路径运行 `gradlew.bat :app:testDebugUnitTest`，可避开 Gradle 测试进程在中文路径加载测试类失败的问题。

电脑启动同步服务后，连接 USB，在电脑执行以下命令。

```powershell
adb devices
adb install -r app/build/outputs/apk/debug/app-debug.apk
adb reverse tcp:8765 tcp:8765
adb shell am start -n com.pace.calendarbridge/.MainActivity
```

打开调试页，点“授权并读取日历”，授予读取和写入权限。在系统日历应用中选择新建的“Pace Android 来源”日历建立测试日程，然后回到调试页输入本机同步服务的 Bearer token，点“同步一次”。也可从下拉框选择已有系统日历作为来源。

token 仅在当前调试页的内存中使用。应用私有设置保存安装 UUID，生成稳定的 `android:{UUID}:{来源日历ID}`，作为服务的 `source_id`。卸载应用后安装标识重新生成。

## 传输约定

固定调用 `POST http://127.0.0.1:8765/sync`，请求头为 `Authorization: Bearer {token}`。数值回环地址与 USB `adb reverse` 配合，可避免 localhost 的 IPv4/IPv6 解析差异。网络安全配置仅允许该回环地址的 HTTP。

请求体遵循以下结构。

```json
{
  "source_id": "android:installation-uuid:12",
  "events": [
    {
      "id": "123",
      "title": "测试日程",
      "all_day": false,
      "start": "2026-11-26T01:00:00Z",
      "end": "2026-11-26T01:30:00Z"
    }
  ]
}
```

响应为 `{ "events": [...], "outlook_updated": 1 }`，其中每条 `events` 使用相同字段，并由服务提供稳定的 Outlook 源事件 `id`。整个响应通过日期、类型和重复 ID 校验后，才写入安卓日历。

同步读取非删除、非取消的普通日程。重复规则、重复实例、缺少起止值及参会条目会跳过并显示数量。仅含组织者自身的参会记录仍按普通日程处理。上传字段包括 ID、标题、全天标记和起止值。定时日程使用 UTC ISO 时间，允许零时长。全天起止使用 `YYYY-MM-DD`，结束日期为排他边界。

Windows 源日程写入独立的“Pace Windows 接收”本地日历。接收日历从来源选择中排除。以专用接收日历 ID、应用包名和 `CUSTOM_APP_URI=pace://events/{服务事件ID}` 匹配已有条目，内容变化时更新，同步中断后重试可复用已写入条目。

本阶段将两端来源日历的新增和修改同步到另一端接收日历。删除传播、接收日历编辑回写和后台定时同步留待后续接入。真机验收时分别在安卓来源与 Windows 来源创建、修改普通日程，重复同步核对条数，并验证中文、全天及零时长日程。

## 接口依据

日历权限、事件和本地日历创建使用 Android 官方 Calendar Provider 接口。[Calendar Provider](https://developer.android.com/identity/providers/calendar-provider)、[Events](https://developer.android.com/reference/android/provider/CalendarContract.Events)、[Calendars](https://developer.android.com/reference/android/provider/CalendarContract.Calendars)

## Outlook 与 USB 调试桥

现有调试桥可单独用于验证系统日历读写。该桥的 Windows 端使用 Microsoft Graph，安卓端通过 USB 手动发起一轮同步。Pace 首版的自动同步另由 Pace 服务提供。

两端各用一个来源日历和一个接收日历。各自在来源日历创建或修改，另一端在接收日历看到结果。同步标题、起止时间和全天标记。首轮支持普通单次日程和全天日程的新增、更新和重试去重。重复日程、带参会者的会议、跨端删除及接收端反向编辑留待后续联调。

## 准备 Windows Outlook

1. 在 Windows Outlook 的同一个 Outlook.com 或 Microsoft 365 账户下建立两个测试日历，例如 `Pace Windows 来源` 和 `Pace 安卓接收`。确认两个日历均显示在 Windows Outlook。同一轮联调使用专用测试日历。
2. 在 Microsoft Entra 注册一个公共客户端。账户类型须包含实际使用的账户，启用 **Allow public client flows**，添加 Microsoft Graph 的委托权限 `Calendars.ReadWrite`。设备码登录时使用对应的 Microsoft 账户。个人账户可设置 `PACE_OUTLOOK_TENANT=consumers`，组织账户也可填租户 ID。[设备码授权](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-device-code) · [Graph 日历写入权限](https://learn.microsoft.com/en-us/graph/api/calendar-post-events?view=graph-rest-1.0)
3. 在仓库根目录运行以下 PowerShell 命令。登录后从输出中确认两个日历 ID。

   ```powershell
   python -m venv .venv
   .\.venv\Scripts\python.exe -m pip install -r requirements.txt
   $env:PACE_OUTLOOK_CLIENT_ID = '<应用客户端 ID>'
   .\.venv\Scripts\python.exe -X utf8 -m calendar_sync.system_sync calendars
   ```

4. 启动本机服务并完成登录。服务监听 `127.0.0.1:8765`，终端会显示本次运行的安卓桥接码。保留工作目录中的 `pace-sync.sqlite3`，供重启后识别既有 Outlook 镜像。登录和令牌刷新在运行进程内完成。

   ```powershell
   .\.venv\Scripts\python.exe -X utf8 -m calendar_sync.system_sync serve `
       --source '<Pace Windows 来源 ID>' `
       --target '<Pace 安卓接收 ID>'
   ```

## 准备安卓调试桥

1. 使用 Android SDK Platform 36 和 JDK 17 或更高版本。在 Android Studio 打开 `android-bridge` 并运行 `:app:assembleDebug`。命令行也可在该目录运行 `.\gradlew.bat :app:assembleDebug`。安卓设备需为 Android 8.0 或更高版本。
2. 连接启用 USB 调试的安卓设备。用 ADB 安装 APK 和反向转发本机端口。[Android 本地开发服务](https://developer.android.com/develop/ui/views/layout/webapps/access-local-server)

   ```powershell
   adb devices
   adb install -r android-bridge/app/build/outputs/apk/debug/app-debug.apk
   adb reverse tcp:8765 tcp:8765
   ```

3. 打开安卓桥，点击“授权并读取日历”。默认用“Pace Android 来源”创建测试日程。回到安卓桥选定来源日历，输入 Windows 终端显示的桥接码，点击“同步一次”。对端日程会写入“Pace Windows 接收”，可在安卓系统日历的可见日历列表中选中。

## 双向真机验证

| 操作 | 通过条件 |
| --- | --- |
| 在 Windows 来源日历创建一条中文定时日程，在安卓桥发起同步 | 安卓系统日历的 Outlook 接收日历出现相同标题，显示设备本地时区对应的时间 |
| 在安卓来源日历创建一条全天日程，再发起同步 | Windows Outlook 的安卓接收日历显示同一天，结束日期保持排他 |
| 在各自来源日历修改已有日程，重新同步 | 两端接收日历更新原镜像。连续同步两次时条数保持一致 |
| 断开 USB，重新连接并恢复端口映射后同步 | 断开时显示连接错误，恢复后继续同步且条数不增 |

该链路覆盖 Windows Outlook 中经 Graph 授权的 Outlook.com 和 Microsoft 365 云日历。本地 PST、Windows Outlook 中连接的其他服务，以及设备厂商系统日历对 Android Calendar Provider 的显示差异，需要使用对应账号与设备验证。
