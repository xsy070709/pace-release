# PACE 局域网接口 v1

本接口使用 SQLite 测试日历，供原型终端联调。跨系统同步使用[独立的 CalDAV 服务](sync.md)，端口与数据相互独立。

[启动说明](../README.md) · [架构与判断规则](architecture.md) · 交付验收

服务端入口为 [pace/server.py](../pace/server.py)，可直接运行的客户端为 [pace/phone.py](../pace/phone.py)。先在电脑运行 `python -m pace --lan`。默认端口 8765。重启后需重新输入窗口显示的配对码。

## 1. 一次核对

每次只操作日历 A 或 B。以下使用 A。所有请求都带 `Authorization: Bearer <配对码>`。POST 使用 `Content-Type: application/json` 和 `Content-Length`，正文为 UTF-8 JSON 对象，最多 65,536 字节。路径末尾不加斜杠。只在受控内网使用虚构日程。

```mermaid
sequenceDiagram
    participant M as 手机
    participant S as 服务与日历
    participant D as 电脑窗口
    M->>S: 读取当前日历
    S-->>M: 事件与版本 r1
    M->>S: 提交 r1、原文、组别
    S-->>M: 预览、可选项和票据 t
    loop 勾选改变
        M->>S: 发送 t 和当前选项
        S-->>M: 候选总数和时间重叠
    end
    M->>S: 用户确认 t 和最终选项
    alt 版本有效
        S-->>M: 成功回执 r2
        D->>S: 定时读取
        S-->>D: 事件和 r2
    else 原样重试
        S-->>M: 重放已保存的回执
    else 版本已变且无成功回执
        S-->>M: 409 重新读取并核对
    end
```

| 请求 | 必填字段 | 结果 | 修改日程 |
| --- | --- | --- | --- |
| `GET /v1/A` | 无 | `name, year, role, notice, revision, events, conflicts` | 否 |
| `POST /v1/A/preview` | `revision, notice, role` | `revision, ticket, rows, editable, result_count, conflicts` | 否 |
| `POST /v1/A/selection` | `ticket, ids` | `revision, ids, result_count, conflicts` | 否 |
| `POST /v1/A/commit` | `ticket, ids` | `revision, added, moved, count, replayed` | 是，原样重试只返回回执 |

`revision` 和 `ticket` 都是服务端生成的字符串，只能按原值传回。`notice` 在读取时是预置题目。手机粘贴的临时文本不会替换预置题目，也不会发给电脑显示。电脑读回的是已确认的日程。

## 2. 可复现的请求

在桌面选 A，使用“重置本题”恢复 3 条初始记录。将下面的 `<r1>` 换成读取到的 `revision`。下面的短通知保留了 A 题的四个判断，便于手动调试。

```json
{
  "revision": "<r1>",
  "role": "第2组",
  "notice": "第2组答辩由12月24日19:00改到12月23日19:00。第3组答辩调到12月24日20:00。各组请在12月22日21:00前提交答辩PPT。项目报告仍于12月25日22:00截止。"
}
```

预览应返回 `editable = [0, 2]`、`result_count = 4` 和 1 处 30 分钟冲突。预览行包含 `id, kind, title, source, reason, before, after`。`source` 对应通知原句。`before` 和 `after` 各为一个事件或 `null`。本例的第一行如下。

```json
{
  "id": 0,
  "kind": "move",
  "title": "第 2 组答辩",
  "source": "第2组答辩由12月24日19:00改到12月23日19:00",
  "reason": "原时段匹配，沿用原时长 30 分钟",
  "before": {
    "uid": "pace-a0@study.example.invalid",
    "title": "第 2 组答辩",
    "start": "2026-12-24T11:00:00Z",
    "end": "2026-12-24T11:30:00Z",
    "all_day": false
  },
  "after": {
    "uid": "pace-a0@study.example.invalid",
    "title": "第 2 组答辩",
    "start": "2026-12-23T11:00:00Z",
    "end": "2026-12-23T11:30:00Z",
    "all_day": false
  }
}
```

时间戳使用 UTC，屏幕显示北京时间。截止点的起止相同。全天事件使用日期字符串，结束日不包含在内。冲突项包含 `titles`、`uids` 两个长度为 2 的数组及交集的 `start, end, minutes`。活动 UID 在改期前后保持一致。

将下面的 `<t>` 换成预览返回的 `ticket`，发往 `/selection`。本次只选补记。

```json
{"ticket":"<t>","ids":[2]}
```

| 选择 `ids` | `result_count` | `conflicts` | 含义 |
| --- | --- | --- | --- |
| `[]` | 3 | 空 | 全部取消，只能预览 |
| `[0]` | 3 | 30 分钟 | 只改答辩 |
| `[2]` | 4 | 空 | 只新增 PPT 截止 |
| `[0,2]` | 4 | 30 分钟 | 同时接受两项 |

用户重新勾选两项并确认后，将 `{"ticket":"<t>","ids":[0,2]}` 发往 `/commit`。预期成功回执如下。

```json
{"revision":"<r2>","added":1,"moved":1,"count":4,"replayed":false}
```

最后读取 `GET /v1/A`，核对回执版本、答辩 UID、新时间及截止点。若已有后续提交，读取到的版本可能更新，此时按 UID 核实当前值。仅测试回执条数不足以证明读回正确。

## 3. 客户端约束

- 通知最多 5000 个字符，普通通知需有 1 至 40 条语句，组别最多 16 个字符。若未填组别，带组别的句子会要求核实。
- `ids` 是 `editable` 的无重复整数子集，按原始 `row.id` 提交。接口从 0 开始，手机终端从 1 开始显示。A 题在终端输入 `1,3`，B 题输入 `2,4`。不要按筛选后的页面顺序重新编号。
- 只有 `move`、`add` 可以勾选。`same`、`ignore`、`duplicate`、`review` 都要保留原文和原因。客户端不提交事件对象、UID 或修改后的时间。
- 更换原文、组别或日历后丢弃旧预览。快速勾选时，只展示与当前票据和当前选项一致的最后一次响应。确认期间锁定按钮。每份日历最多 300 项，超过容量不能确认。
- 预览表保留最近 100 份。服务重启会丢弃未提交预览。已成功写入同一 SQLite 文件的回执可跨进程重启读取，重置测试题会清除对应回执。

## 4. 失败处理

错误体形如 `{"error":"日历已经变化，请刷新后重新核对"}`。按状态码分支，不依赖中文提示的精确措辞。

| 现象 | 客户端动作 |
| --- | --- |
| 400 | 检查字段、大小及编号。选择为空时禁用确认 |
| 401 | 使用当前窗口配对码重新连接 |
| 404 / 405 | 核对路径和 GET、POST。C 题仅供本机使用 |
| 409 | 票据失效、选项被替换或版本改变。重新读取，重新预览，再征求确认 |
| 确认超时、500 或连接中断 | 保存状态暂时未知。先读回。仍持有原票据时，可原样重试同一组选项。切勿自动替用户确认新预览 |

终端脚本遇到断线会退出，重新运行后先核对现状。接口支持原样重试，终端没有持久化重试队列。`replayed=true` 表示返回原提交结果，最新日历仍以读取为准。

[离线接口测试](../tests/test_contract.py)使用内存传输。[网络自检](../pace/smoke.py)实际连接本机临时端口。两者都不能替代手机与电脑同网实测。
