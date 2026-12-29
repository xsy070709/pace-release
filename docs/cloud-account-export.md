# 单账号离线导出

管理员可从 PACE 云数据库导出一个账号的当前内容。命令使用操作系统授予的数据库读取权限，只读打开 SQLite，并在同一读事务中取得记录与附件的一致快照。数据库保持原状。此功能不提供 HTTP 下载入口。

## 运行方式

本机设置 `PACE_CLOUD_DB` 指向要读取的数据库，再指定用户名和私有目录中的新文件。

```sh
python -m pace.cloud_export alice ./alice-export.zip
```

Compose 环境可使用服务端镜像内的同一个命令。`output` 是容器内已有的私有目录中的新文件。

```sh
docker compose exec app python -m pace.cloud_export alice /var/lib/pace/alice-export.zip
```

已停用账号仍可由管理员导出。已退役账号需要显式加 `--include-retired`。只在确认有权访问该账号数据后使用此选项。完成后通过受保护的渠道交付 ZIP，并按留存期限清理服务器上的副本。

目标目录必须已存在且可写。命令先在同一目录写入限制权限的临时文件，再原子创建成品路径。Windows 使用拒绝覆盖的重命名，请选择 ACL 已限制访问的目录。其他系统通过硬链接发布，要求目标文件系统支持硬链接。已有文件、目录或符号链接不会被覆盖。导出或完整性校验失败时不会发布 ZIP。

## ZIP 格式 v1

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | `format` 为 `pace-account-export`，`version` 为 `1`。包含用户名 `username`、退役状态 `retired`、日程权威 `schedule`、记录文件 `records` 和附件清单 `attachments`。 |
| `workspace.json` | 仅在账号仍使用旧日程快照时存在。保留 `data`、`projects`、`countdowns` 和 `seq`。未保存过快照的账号导出 JSON `null`。 |
| `records.jsonl` | UTF-8 JSON Lines，每行一条未删除记录。保留 `kind`、`id`、`version`、`payload`，以及已有的 `legacy_position`。已切换日程的账号在这里导出日程、任务、项目和倒数日。笔记、助手显示历史、记忆和已完成专注记录也在这里。 |
| `attachments/<sha256>` | 当前云笔记引用的原始附件字节。同一摘要只出现一次，附件清单给出 `sha256`、字节数 `size` 和归档 `path`。应用可重新计算 SHA-256 校验文件。 |

`schedule.authority` 为 `legacy` 时，`schedule.snapshot` 指向 `workspace.json`。为 `records` 时，`schedule.namespace` 和 `schedule.legacy_seq` 保留旧 ID 映射，旧快照不写入 ZIP。新旧模式都保留项目关联、系列、附件摘要等载荷引用。附件显示名存放在笔记正文，归档文件名始终使用经校验的摘要。

导出不会复制其他账号、已删除记录、未引用的暂存附件、凭据摘要、会话、邀请、回执、水印密钥或本机设备映射。服务器原来未收到的本机草稿和附件也不在导出范围内。校验失败会停止，并保留数据库原状。典型原因是缺失或损坏的附件、超过云端配额，或旧数据含当前格式无法审核的结构化字段。遇到旧字段时应在隔离副本中核对格式，避免把设备状态或凭据写入导出。

ZIP 含未经改写的用户正文。笔记或助手历史本身可能包含用户写入的秘密或路径，需按私密数据保管。此 ZIP 用于携带当前账号内容。完整服务器灾备仍使用 [SQLite 备份与恢复](../deploy/cloud/README.md#数据备份)，导入和客户端自助下载待后续实现。
