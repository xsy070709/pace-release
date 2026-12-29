# 云笔记附件

附件以原始二进制上传至同一 PACE 云服务。所有请求通过 HTTPS 使用 `/v1/session` 签发的 `Authorization: Bearer <token>`。摘要在账号内标识内容，相同内容在同一账号只占一份存储。另一个账号即使知道摘要也必须独立上传才能引用或下载。

## 二进制接口

| 方法与路径 | 行为 |
| --- | --- |
| `PUT /v1/attachments/{sha256}` | 发送 `Content-Type: application/octet-stream`、`Content-Length` 和完整文件字节。SHA-256 使用 64 个小写十六进制字符。创建返回 `201`，重复上传返回 `200`。两种响应均为 `{sha256, size}`，`size` 为字节数。 |
| `GET /v1/attachments/{sha256}` | 返回完整文件，下载前服务端重新校验摘要。同账号不存在该对象时返回 `404 attachment_not_found`。 |
| `DELETE /v1/attachments/{sha256}` | 删除本账号的无引用对象。删除或已不存在均返回 `204`。仍有笔记引用时返回 `409 attachment_in_use`。 |
| `POST /v1/attachments/gc` | 不带请求体，回收本账号至多 32 个已超过 24 小时保护期的无引用对象，返回 `{deleted}`。可按需要再次调用。 |

每个文件为 1 字节至 8 MiB。每个账号最多 512 个不同摘要和 128 MiB 原始字节，包含已引用文件和暂存文件。重复上传刷新暂存保护期，无需额外配额。最后的引用移除后也有 24 小时保护期。显式删除可立即回收无引用对象。

完整性错误返回 `422 attachment_digest_mismatch`，已存文件损坏返回 `503 attachment_corrupt`。请求或账号超限分别返回 `413 attachment_too_large` 或 `413 attachment_quota_exceeded`。上传按完整文件重试。当前接口不包含分片上传或区间下载。

下载统一使用 `application/octet-stream`、`Content-Disposition: attachment`、`nosniff` 和 `no-store`。服务端不接受可影响渲染的上传 MIME，响应头也不使用笔记中的文件名。客户端应用保存前应校验摘要，预览时根据字节和受支持解码器识别类型。附件的 `media` 仅用于选择展示方式。

## 笔记 schema 2

在现有 `/v1/sync` 的 `note` 记录中，只有附件版笔记需要 `schema: 2`。文本、标题、列表及复选行沿用原格式。附件放在相同的 `rows` 列表中，以保留顺序。

```json
{
  "schema": 2,
  "title": "会议记录",
  "folder": 0,
  "rows": [
    {"text": "会场布置"},
    {
      "kind": "attachment",
      "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
      "filename": "会场.png",
      "media": "image"
    }
  ]
}
```

附件行只接受 `kind`、`sha256`、`filename`、`media`。`media` 取 `image`、`audio`、`video` 或 `file`。文件名是 NFC 规范化的 1–120 字符显示名，禁止控制字符、路径分隔符、平台保留字符及设备名。文件名不用于决定服务器路径，客户端缓存也应以账号与摘要标识。

上传文件后，客户端再用笔记的版本和 `receipt_floor` 提交引用。笔记写入和引用变更在同一 SQLite 事务中提交。若摘要还未上传到当前账号，服务端返回 `409 attachment_missing`，整个批次回滚。若笔记发生 CAS 冲突，引用保持原状。多个笔记可引用同一个摘要，只要还有一条引用，删除和回收都会跳过该对象。

原纯文本笔记继续读写，原字段形状不变。带 `schema: 2` 的笔记即使移除了最后一个附件，保存时仍带该标记。尝试按老格式覆盖会返回 `409 note_schema_downgrade`。尚不支持 schema 2 的客户端应保留本地草稿并将该笔记视为只读；无游标拉取仍会返回这些记录。

## 本地旧笔记迁移

客户端在账号内先持久化旧笔记 ID 与随机云 ID 的对应关系。按原行序映射正文和复选状态，将旧 `tag` 的 `img`、`audio`、`video` 映射为 `image`、`audio`、`video`。仅从旧附件行明确指定的本机附件文件读取字节，上传摘要与内容。本机绝对路径、目录信息、凭据及配置保留在本机。旧版没有存原文件名时，使用明确的显示名，例如 `附件-1.png`，保留原副本。文件缺失、格式无法识别、读取失败或超出限制时，保留整篇本地稿并提示，待附件补齐后再提交整篇云笔记。

备份与恢复继续使用现有 SQLite 工具，记录、引用和二进制取自同一数据库快照。恢复后的设备需重新登录，重新拉取笔记后再下载附件。删除只影响活动数据与之后生成的快照，既有备份可能保留旧文件。备份文件按部署留存策略处置。
