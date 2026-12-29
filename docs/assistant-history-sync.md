# 同账号助手历史与记忆联调（#63）

此分支包含一个可单独审查的服务端扩展。正式环境是否启用由服务维护人决定。下面的验收使用合成账号，勿对线上账号运行测试。

## 登录与轮询

Flutter 在账号原有的增量同步中拉取记录。当前连接的 `GET /v1/sync` 各页均声明 `"assistant_history": 1`，账号、助手和工作区仍一致、助手空闲时，才向该账号的本机助手请求显示记录。旧服务不声明能力时不自动传送助手内容，其他域继续按原约定处理。退出、换号、锁定或登录失效后，旧请求不能写入新工作区。

Windows 通过按账号分开的 SQLite 数据库，Android 通过按账号分开的 SharedPreferences 保存本机标识及同步版本。只为此版本在账号内产生的记录建立随机 ID。匿名和旧版内容、手动导入的旧记录不自动批量上传。以后在该账号中手动更正的记忆视为新的更改。对话按名称与云端会话 ID 对应，同名异 ID、同键异 ID 或两端同时改写同一内容时提示核对，两份内容分别留在本机和账号副本中。

## 同一会话的显示顺序

两端同时离线时，甲先上传的问答可能比乙在本机刚写的问答更早出现在云端。两端按同一 `thread_id` 的 `position` 升序排列。序号相同时按小写记录 UUID 升序排列，后续修改正文导致的同步流水号变化不影响次序。此规则确定展示顺序，无法推断离线期间两台设备的真实发言时间。

Windows 与 Android 把已确认的会话标识和序号与内容摘要分开保存。旧版缺失顺序的记录在下一次核对成功后补齐，即使正文和版本号没有变化。显示时先对已确认的整轮问答排序，再取最后 20 轮。无序号的旧记录、预览和还未同步的本机内容保留原位置。排序不改写本机行号、工具引用、模型上下文或日历回执，不把工具句柄交给接收端。只改变顺序也会触发界面刷新。

## 哪些内容能到另一台设备

沿用[增量同步字段与限制](cloud-incremental-sync.md)。一条 `assistant_turn` 对应一轮已结束的问答。设备授权、工具参数、可执行句柄、日历行和原设备的工作区记录编号不进入回执。接收端不把同步来的对话发送给模型，也不恢复确认按钮或“刚才的那条”引用。已同步的长期记忆仍可按原来的相关性规则用于后续对话。

| 结果 | 随消息传输 | 另一端可看到 |
| --- | --- | --- |
| 日历已保存 | `calendar_write` 含 `state=saved`、`editable_count`、`count` | 原设备日历当时保存的数量 |
| 已核实未写入或保存失败 | `not_written` 两个数量都为 0。`failed` 和 `saved` 要求 1 ≤ 已选数量 ≤ 可选数量 | 原设备当时的结果 |
| 旧记录缺少结构化回执 | 仅显示文本 | 结果未核实。即使模型说“已保存”也不显示成功 |
| 已确认的笔记、项目、倒数日或任务关联 | `workspace_write` 仅含 `entity`、`action`、`count`，问答字段固定为“工作区操作”和“工作区回执” | 原设备操作的类别、动作和数量。原件走各自的同步域 |
| 待确认、保存中、无法判断结果 | 暂不导出这一轮 | 不出现待执行操作，也不据此删除上一份记录 |

回执字段互斥。工作区写入只接受原有实体和动作组合。单次 1 至 20 项，只有删除、关联和解除关联支持多项。服务检查结构和范围。回执表达同账号原设备上报的结果，另一端需在相应页面核对原件是否仍存在。用户在普通对话中输入的个人信息仍可能进入显示文本，常见凭据特征会阻止发送，该检查无法识别所有私密内容。

## 中断和纠错

1. 拉取后比对本机快照、上次确认的内容摘要与云端版本。原生助手在同一写事务中复核快照，过期就放弃本轮导入。先落实对方发来的更正或忘记，再重新导出本机对话，防止把旧正文发回去。插入同一对话的新消息会让上一条本机操作的引用失效。
2. 发送前重新拉取能力并复核助手状态。重试只持久化操作 ID、线程 ID、版本、水位和内容摘要。普通笔记或日程队列不能重发助手正文。相同的重试沿用原操作 ID。发现新版本、回执过期或本机变化后重新核对。
3. 新建记录发送前先预留 ID。若原设备在掉线期间清空对话，不会为了重试再上传已撤销的正文。若先前请求稍后生效，下次核对会按版本删除。尚未确认的预留只含摘要和元数据。明确收到删除标记才移除相应版本信息。
4. 云端恢复后沿用原有的重新登录与核对流程。缺失记录不自动授权删写。本次未实现历史冲突的逐条裁决界面，旧备份和未上线的设备也不保证即时擦除。

## 如何复测

在仓库根目录运行 `python -m unittest discover -s tests -p test_assistant_sync.py` 和 `python -m unittest discover -s tests -p test_cloud_sync.py`。按 Android 工程现有单测流程运行 `AssistantScopeIsolationTest`。在 `native` 执行 `flutter test test/assistant_history_test.dart`。

双端测试还需配置专用回环证书。以下 PowerShell 命令从仓库根目录执行。预先设置 `PACE_CLOUD_TEST_CERT_FILE` 为单张涵盖 127.0.0.1 的公开 PEM 证书，`PACE_CLOUD_TEST_KEY_FILE` 为配套的测试私钥文件。不得把私钥拼进证书。只使用可运行本仓库的本机 Python 环境。每轮使用不同的空闲端口。

```powershell
$env:PACE_SYNC_SERVER_ROOT = (Get-Location).Path
$env:PACE_PYTHON = (Get-Command python).Source
$pem = [IO.File]::ReadAllBytes($env:PACE_CLOUD_TEST_CERT_FILE)
if ([Text.Encoding]::ASCII.GetString($pem) -match 'PRIVATE KEY') { throw '请改用公开证书' }
$cert = [Convert]::ToBase64String($pem)
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$listener.Stop()
Set-Location native
flutter test --concurrency=1 "--dart-define=PACE_CLOUD_ORIGIN=https://127.0.0.1:$port" "--dart-define=PACE_LOCAL_CLOUD_CERT=$cert" --dart-define=PACE_DEMO_FAST_SYNC=true test/assistant_history_ui_e2e_test.dart
```

[并发顺序复测](../native/test/assistant_history_order_test.dart)可单独运行。重新分配空闲端口，把最后一条命令的文件名改为 `test/assistant_history_order_test.dart`。此用例无需操作界面。两个独立助手进程先同步共同的一轮，各写一轮后再按甲、乙、甲、乙的次序同步，每页只取一条。旧版乙端依次显示共同问题、乙、甲。修复后两端均显示共同问题、甲、乙。再重启乙端，联网前后顺序一致，三条云记录的版本均为 1。模型回复固定，本例没有写入日历。

两个 Flutter 客户端、两个助手进程和回环 HTTPS 用独立临时目录。模型返回值固定，系统凭据通道使用替身。普通模式去掉快速轮询参数复跑。核对答辩只有一项、口头承诺没有成功回执、重启后无重复写入、记忆能反向更正和遗忘、待确认预览留在原端、重连保留草稿、双向笔记操作各一份、切换到另一账号时没有前一账号的数据。

Android 界面及重启实测记录了回环 HTTPS 下旧文本、相同位置、离线重开、笔记双向回执和换号检查。双端界面用例末段另用空账号检查旧文本不会获得保存成功标记，同一位置按 ID 排列后重启不变。

最终还需用同一测试服务下的 Android 实机与 Windows 正式客户端进行双向验证，并单独核对服务部署、会话撤销和备份恢复。
