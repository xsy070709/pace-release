# PACE 增量同步 API v1

`/v1/sync` 通过 HTTPS 使用 `/v1/session` 签发的设备令牌。请求发送 `Authorization: Bearer <token>`，服务端由会话确定账号。默认增量域包含笔记、助手显示历史、记忆和已完成专注记录。日程、待办、项目、倒数日在账号[显式迁移](cloud-schedule-cutover.md)前继续通过 `/v1/workspace` 写入，迁移后统一通过 `/v1/sync` 写入。

## 提交改动

`POST /v1/sync` 接收 `application/json`。下面的请求创建一条笔记。

```json
{
  "epoch": "35a5b7f9-baa9-45d9-9b05-3c81fa877b28",
  "receipt_floor": 0,
  "mutations": [
    {
      "op_id": "2b2bc139-8c44-4408-a86a-8cb205802839",
      "kind": "note",
      "id": "18220f8e-a959-4a76-963e-4940ef5684f0",
      "base_version": 0,
      "payload": {"title": "会议记录", "folder": 0, "rows": [{"text": "周五确认日程"}]}
    }
  ]
}
```

- 先拉取 `epoch` 和 `receipt_floor`。`id` 和 `op_id` 由客户端生成小写规范格式的随机 UUIDv4，并持久化到本地。记录以 `(kind, id)` 标识。一次用户改动分配一个 `op_id`。请求发出后，重试沿用原 `epoch`、`receipt_floor` 和改动内容。
- 新建记录的 `base_version` 为 `0`。更新或删除提交最后一次读取的 `version`，删除使用 `payload: null`。版本从 `1` 开始，逐次递增。删除生成保留原 ID 的 tombstone，过期或新写入均不能复用这个 ID。用户明确选择恢复内容时，客户端以新记录 ID 创建。
- `200` 返回 `{epoch, receipt_floor, results}`。每项包含 `op_id`、`status` 和 `record`。`applied` 返回提交时的记录元数据，`conflict` 返回比较时的服务端记录元数据（记录不存在时为 `null`）。元数据只包含 `kind`、`id`、`seq`、`version` 和 `deleted`。客户端保留自己的草稿，从 GET 读取当前正文并处理冲突。批次中其他匹配版本的改动照常提交。
- 在同一账号和 `epoch` 内，回执尚保留时，跨会话重试会收到原操作的元数据结果。回执可能早于已拉取的版本。改变内容却复用仍保留的 `op_id` 会触发 `409 operation_id_reused`，本次请求整体回滚。冲突解决后的新改动使用新 `op_id`。
- 账号回执满额时按提交顺序淘汰最旧回执，并在批次提交时递增 `receipt_floor`。已保留的回执可凭原水位重放，但过期水位中的未知操作会使整批返回 `409 receipt_window_expired`，防止已淘汰的请求再次执行。收到该错误后保留草稿并拉取最新状态。先核对旧操作是否已经生效，再将仍需提交的改动以新的 `op_id`、当前版本和当前水位提交。并发批次也可能使水位失效。

## 拉取与恢复

首次 `GET /v1/sync` 省略 `cursor`。响应为 `{epoch, receipt_floor, changes, cursor, has_more}`。每条记录包含 `seq`、`kind`、`id`、`version`、`deleted` 和 `payload`。`seq` 按账号分配并递增，可能有空档。按 `(kind, id)` 和版本合并记录，看到 tombstone 时更新本地同步副本并保留尚未解决的草稿。应在成功保存该页后持久化返回的游标。

`GET /v1/sync?cursor=<cursor>&limit=50` 继续拉取。`limit` 可取 1–100，默认 50。游标对账号与 `epoch` 绑定，客户端按不透明字符串原样保存和传回。分页期间上界固定。若还没读到的记录在期间被更新，它的最新状态将出现在下一轮。此接口返回记录的最新状态，可能跳过中间版本。`has_more: false` 时保留返回的游标，下次轮询从该进度继续。`receipt_floor` 反映读取该页时的水位，处理过期请求时应继续拉取，直到涉及的记录完成对账。

恢复数据库会撤销设备会话、更换 `epoch` 和游标签名密钥、清除操作回执，并保留备份中的记录、版本和 tombstone。从曾在回执中保存正文的版本升级时，服务端清除旧回执并更换 `epoch`。旧游标或旧 `epoch` 的合规请求返回 `409 reset_required`。收到该错误或观察到 `epoch` 变化时，客户端暂停上传并保留本地草稿及待同步改动。必要时重新认证，再用无游标拉取重建同步副本，对照当前版本核对本地改动，然后按新 `epoch` 生成新的提交。缺失记录需要核对，不能据此触发系统日历删写。

## 记录字段

对象只接受下表及示例中声明的字段。字符串字段使用 UTF-8，长度上限按 Unicode 码点计。每条 payload 另有 16 KiB 的紧凑 JSON 上限。

| `kind` | 必需的 `payload` 字段 |
| --- | --- |
| `note` | `title`（字符串，最多 200 字符，可为空）、`folder`（整数 0–2）、`rows`（最多 500 行）。每行有 `text` 字符串，可有 `kind`（`paragraph`、`heading`、`bullet`、`check`，默认 `paragraph`）。仅 `check` 行可有布尔 `checked`。 |
| `assistant_turn` | `thread_id`（UUIDv4）、`thread_name`（非空，最多 200 字符）、`position`（正整数）、`user` 与 `assistant`（非空显示文本）。本次拉取各页均声明 `assistant_history: 1` 时，可选填一种[只读操作回执](assistant-history-sync.md)，即 `calendar_write` 或 `workspace_write`。 |
| `memory` | `key`（非空，最多 200 字符）、`value`（非空，最多 4,000 字符）。 |
| `focus_entry` | `day`（有效的本地公历日期，`YYYY-MM-DD`）、`minutes`（1–1440 的整数）。 |

内嵌附件使用 [笔记 schema 2 与独立二进制接口](cloud-note-attachments.md)。原纯文本笔记保持 schema 1 形状。

专注时长偏好使用独立账号记录，客户端须显式启用偏好拉取视图。

整数版本、位置、水位和序号均在 JSON 安全整数范围内。单个请求限 1 MiB 和 50 项改动。每账号限 10,000 个历史记录 ID（含 tombstone）、100,000 条近期操作回执，以及 64 MiB 的当前未删除记录紧凑 JSON。有效删除会释放正文配额并保留有界的 tombstone。回执只保留带密钥的操作摘要和固定字段的结果元数据。

输入超限返回 `413 sync_request_too_large` 或 `413 record_too_large`。批次若使历史 ID 数量或正文占用增长到上限以上，返回 `413 sync_quota_exceeded` 并回滚整批。收到该错误时保留本地草稿，可将删除单独提交以释放正文空间。读操作和仍保留的回执重放继续可用。通常形态错误返回 `400`，缺失或失效会话返回 `401`。

## 客户端接入与数据迁移

- 本地笔记和 Windows 助手记录使用设备内编号，Android 助手对话按名称存储。接入时在账号内持久化旧编号或名称与随机 ID 的映射，导入前确认来源。遇到缺失附件、超限记录或同名对话时保留原本，集中处理迁移。
- 助手历史仅导入适合显示的已完成文本。客户端须剥离待确认预览，保留凭据、设备标识、待执行动作、工具回执引用及消耗状态在原设备。从同步记录恢复历史时只渲染文本，不能重新执行助手工具。普通文本可以包含用户输入的任意内容，导入器也须排除含敏感凭据的原始内容。记忆更正或遗忘若同时改写本机历史，接入时需一并上传对应历史修订。同步删除移除当前记录正文；早先已下载的副本和既有备份仍应按各自留存期限处置。
- 新完成的专注记录逐条分配 ID，并从记录汇总每日时长。旧版只保存逐日总分钟数，须确认导入来源，避免多个设备的汇总重复累加。运行中的计时器和暂停状态留在本机。
- 日程客户端接入使用[迁移与映射契约](cloud-schedule-cutover.md)。系统日历提供方授权和行 ID 放在各设备的本地映射内；外部来源、时区、重复、提醒、删除与回写去重须完成双设备回读验证。
