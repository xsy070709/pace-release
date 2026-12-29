# PACE 云同步服务

## 在电脑上联调

Python 3.10 或更新版本可在本机直接运行测试服务。设置 `PACE_CLOUD_DB` 指向一个独立的 SQLite 文件，准备带 `IP:127.0.0.1` 主题备用名称的测试证书及私钥，再从服务端源码根目录运行。

```powershell
python -m pace.cloud account create pace-demo
python -m deploy.cloud.local_https --cert C:\path\localhost.crt --key C:\path\localhost.key
adb -d reverse --no-rebind tcp:18775 tcp:18775
```

服务仅监听 `127.0.0.1:18775`。测试包同时传入 `--dart-define=PACE_CLOUD_ORIGIN=https://127.0.0.1:18775` 和 `--dart-define=PACE_LOCAL_CLOUD_CERT=<公开证书文件的 Base64>`。测试构建只为预置的回环地址信任该证书，另用独立本机目录。仅使用合成数据和专用账号。测试结束后关闭服务并移除转发 `adb -d reverse --remove tcp:18775`。经局域网演示时使用受客户端信任的 HTTPS 地址。

### 隔离 Android 联调包

提供非空的 `PACE_LOCAL_CLOUD_CERT` 后，Android 构建会显示为「步调 PACE 联调」，包名增加由测试配置名派生的后缀。可用 `--dart-define=PACE_CLOUD_TEST_PROFILE=demo_a` 指定配置名，默认是 `demo`，只允许英文字母、数字、下划线和短横线。更换服务或测试组时请更换配置名。相同配置名会继续使用原来的联调数据。普通构建仍使用 `com.pace.pace` 和原工作区，旧版联调数据不会自动迁移。

用 `flutter build apk` 构建后，先检查实际包名，再用 `adb -s <设备序列号> install -r <APK路径>` 安装到测试设备。同一台设备可以保留普通包和不同配置的联调包。工作区、助手、密钥和通知归各自应用管理。Android 系统日历仍是共享资源，仅选择合成日历，勿用个人日历演示。

核验提醒时，在联调包内添加一条未来日程并开启手机提醒。保存、重开并确认待触发数，改期后观察旧时点是否仍有通知。在息屏状态记录实际送达时间，点击通知后核对日程详情。普通包应保持原数据。系统使用非精确闹钟，计划触发时间和实际送达时间需要分别记录。

### 前台演示速度

本地演示可额外传入 `--dart-define=PACE_DEMO_FAST_SYNC=true`。只有启用该选项、设置了测试证书且连接预置的同一 `https://127.0.0.1` 地址和端口时，成功同步后才会把下一次前台轮询间隔缩短到 700 毫秒。默认间隔仍是 12 秒。换端口、改用其他服务器、未提供证书或未启用选项时都不会加速。保存防抖与失败退避保持原值。轮询间隔不代表对端显示的用时。演示结束后关闭两端，勿在共享服务上增加轮询频率。

### 双客户端自动验收

双客户端自动验收使用空闲回环端口。测试会启动独立 SQLite 服务、创建随机合成账号，并用两份独立数据目录操作 Flutter 登录及日程编辑器。证书和私钥只在本机测试进程使用。

```powershell
cd native
$env:PACE_CLOUD_TEST_CERT_FILE = 'C:\path\localhost.crt'
$env:PACE_CLOUD_TEST_KEY_FILE = 'C:\path\localhost.key'
$publicCert = [Convert]::ToBase64String([IO.File]::ReadAllBytes($env:PACE_CLOUD_TEST_CERT_FILE))
flutter test --dart-define=PACE_CLOUD_ORIGIN=https://127.0.0.1:18777 `
  "--dart-define=PACE_LOCAL_CLOUD_CERT=$publicCert" test/cloud_product_test.dart
```

私有证书轮换和迁移手册说明现有客户端的证书固定边界、切换和回滚。

## 公网部署

需要一台持续运行的 Linux 公网服务器和 Docker Compose。证书数据和同步数据分别保存在 Docker 卷中。云服务器需能访问 Docker 镜像仓库、Python 包仓库和 Let's Encrypt 的 ACME 服务，公网需能访问 TCP 80 和 443。按需放行 UDP 443 以使用 HTTP/3。

## 通过域名部署

将域名的 A 记录指向服务器公网 IPv4，如使用 IPv6 则同时配置正确的 AAAA 记录。Caddy 使用域名自动申请并续期 HTTPS 证书。中国内地腾讯云服务器使用域名前，须按腾讯云要求完成备案。

在服务器取得完整的 PACE 代码后，从仓库根目录执行。将示例域名替换成自己的域名。

```sh
cd deploy/cloud
printf 'PACE_DOMAIN=pace.example.com\n' > .env
docker compose up -d --build
docker compose logs --tail=50 caddy app
```

确认 DNS 已生效并检查证书，健康检查应返回 `{"status":"ok"}`，未登录请求应返回 401。

```sh
curl -i https://pace.example.com/healthz
curl -i https://pace.example.com/v1/workspace
```

## 使用公网 IP 临时演示

可从腾讯云免费体验馆领取个人轻量应用服务器，选择可用的中国内地地域。领取前核对订单为 0 元、试用期限覆盖展示日期，并检查自动续费设置。资格、地域和库存以登录后的领取页为准。[腾讯云免费体验馆](https://cloud.tencent.com/act/pro/free)

腾讯云说明，如果域名不解析到中国内地腾讯云服务器，仅使用服务器公网 IP 直接访问测试，可暂不备案。此方式用于临时测试，后续将域名解析到内地服务器时按腾讯云要求办理备案。[腾讯云备案说明](https://cloud.tencent.com/document/api/243/19630)

在服务器的 `deploy/cloud` 目录中，将示例地址换成服务器实际公网 IPv4。腾讯云轻量应用服务器控制台的防火墙和系统防火墙需允许 TCP 80、443 入站。

```sh
printf 'PACE_DOMAIN=203.0.113.10\nCOMPOSE_FILE=compose.yml:compose.ip.yml\n' > .env
docker compose up -d --build
docker compose logs --tail=50 caddy app
curl -i https://203.0.113.10/healthz
curl -i https://203.0.113.10/v1/workspace
```

`203.0.113.10` 是示例地址，测试和客户端连接时均需替换。健康检查应返回 `{"status":"ok"}`，未登录请求应返回 401。客户端服务器地址填写 `https://` 加实际公网 IP。IP 模式由 Let's Encrypt 签发有效期约 160 小时的短期证书，Caddy 持续运行并可访问 ACME 时自动续期。证书申请失败时查看 Caddy 日志，核对公网地址、入站端口和服务器到 ACME 的网络连接。[Let's Encrypt IP 证书说明](https://letsencrypt.org/2026/01/15/6day-and-ip-general-availability)

演示结束前按下方方法备份需要保留的数据，并在腾讯云轻量应用服务器控制台关闭实例自动续费。腾讯云说明实例在待回收期间未续费会被释放，数据清除且不可恢复。确认备份可用后，可按实际需要停止或释放演示资源。[自动续费设置](https://cloud.tencent.com/document/product/1207/46428/) · [计费和回收](https://cloud.tencent.com/document/product/1207/44368)

## 账号

由管理员创建独立账号或发出限时一次性邀请。用户名使用 3 至 32 位小写字母、数字、下划线或连字符，首位为字母。创建和重置时会输出生成的凭据，请通过安全渠道交给用户。[邀请注册、设备会话及账号退役](../../docs/cloud-account-lifecycle.md)

```sh
docker compose exec app python -m pace.cloud account create alice
docker compose exec app python -m pace.cloud account rotate alice
docker compose exec app python -m pace.cloud account disable alice
```

发布前用 `native/build.ps1` 的 `-CloudOrigin` 为两端预置同一个 HTTPS 服务地址。用户在「概览 → 步调账号」使用用户名和生成的口令登录。每次登录签发独立设备会话，最长 90 天。Windows 用 DPAPI 保护本机保存的会话，Android 用系统 Keystore。口令只在登录时使用。正常退出会撤销当前设备会话。若离线退出，应用会立即丢弃本机会话，管理员可通过重置口令撤销服务端上的全部旧会话。重置或停用不影响工作区内容。现有旧版客户端的 HTTPS 口令认证仍可用。新用户可选「使用邀请码注册」，请通过受保护的渠道单独发放一次性邀请码。旧服务器或现有账号继续使用原登录入口。

展示前用测试账号走一遍两端流程。分别登录同一账号，在 Windows 保存一条合成日程，保持 Android 在前台等待自动读回。再从 Android 修改同一事项，等待 Windows 读回并核对只有一条。随后验证离线编辑与重连，以及切换另一测试账号后看不到原账号的日程。

未升级的账号使用带修订号与内容标记的日程快照。客户端仅在本机保存成功后上传，前台约每 12 秒检查一次，失败后退避。两端均有修改或云端版本回退时暂停同步，两份内容分别留在本机和云端。显式选择同步版本前，应用会把当次两份内容写入本机的 `pace-v1.json.conflict-*.json` 文件。日程快照含日程、任务、项目和倒数日。随机关联标记可以随日程同步，设备的日历授权、实际行号和共享映射保留在本机。

配置了[增量接口](../../docs/cloud-incremental-sync.md)和[附件接口](../../docs/cloud-note-attachments.md)时，新建的账号笔记和已完成的专注记录可独立同步。已有本机笔记须另行确认。模型凭据、助手历史、记忆和待确认操作仍由客户端本机处理。服务端支持的记录类型多于当前客户端已自动同步的范围。

[升级日程同步](../../docs/cloud-schedule-cutover.md)会切换整个账号的写入接口。仅在全员同意的合成测试账号上操作。先备份并保留所有设备离线稿，核对各端已同步且均支持新版协议。升级后旧客户端不能继续写入日程快照。恢复备份后先重新登录并核对本机稿，缺失记录不得直接解释为删除。

## 数据备份

管理员可用[单账号离线导出](../../docs/cloud-account-export.md)打包一个账号的当前内容与附件。完整数据库恢复仍使用下述 SQLite 备份。

定期使用 SQLite 在线备份生成一致的数据库文件，并将备份保存到服务器以外的受保护位置。备份包含用户数据和账号凭据的验证信息。下面的命令在服务器上生成 `pace-backup.sqlite3`。

笔记附件的二进制和引用与笔记记录保存在同一个数据库中。容量规划需计入已上传的附件，数据库快照同时恢复记录和文件。[云笔记附件接口与配额](../../docs/cloud-note-attachments.md)

```sh
docker compose exec -T app python /app/backup.py --output /var/lib/pace/pace-backup.sqlite3
```

`--output` 指定容器内私有目录中的新文件。示例文件先写在 Compose 数据卷中，完成后应转存到服务器以外的受保护位置。本机也可设置 `PACE_CLOUD_DB` 后运行 `python deploy/cloud/backup.py --output <新文件>`。

备份只读打开已有源库，检查 PACE 账号表和快照的 SQLite 完整性。备份从同一读快照复制已提交的数据，包括 WAL 中尚未写回主文件的提交。命名文件通过校验后才原子发布，已有路径不会被覆盖。Linux 下成品权限为 `0600`，目标目录须支持硬链接。Windows 使用拒绝覆盖的重命名，请选择 ACL 已限制访问的目录。

不传 `--output` 时，标准输出仍为二进制 SQLite 数据，便于现有脚本捕获。Shell 的 `>` 会在程序校验前打开目标，可能先截断旧备份。保存到本地文件时使用 `--output`，也可避免旧版 PowerShell 改写二进制流。

恢复时先停止服务，确认备份属于本服务并安排停机。恢复脚本会检查备份数据库的完整性，将恢复前的数据库另存于数据卷中的 `cloud.sqlite3.before-restore`，并清除备份中的设备会话。恢复后用户需重新登录。将同一服务迁移到新主机时可保留原 HTTPS 域名与账号工作区的绑定。

```sh
docker compose stop app
docker compose run --rm --no-deps -T app python /app/restore.py < pace-backup.sqlite3
docker compose up -d app
```

恢复后，各设备需重新登录，尚未使用的邀请须重新签发。[增量同步 API v1](../../docs/cloud-incremental-sync.md) 的游标和写入 epoch 会同时更换。客户端需在继续上传前重新拉取并核对本地待同步改动。就地恢复会拒绝回退账号身份、口令或退役状态的备份。迁移到空数据库时，在 `restore.py` 后加 `--new-database`，并在开放服务前完成[账号状态核对](../../docs/cloud-account-lifecycle.md)。

备份和 `.before-restore` 文件可能包含生成时仍存在的正文。恢复到删除或更正之前的时间点会恢复当时的记录状态。按既定留存期处置这些副本，并在重新开放服务前核对恢复点之后需要重新应用的删除和更正。

账号已[切换至日程增量同步](../../docs/cloud-schedule-cutover.md)时，恢复须使用保留同一迁移命名空间的备份。就地恢复会拒绝回退到旧快照写入模式的备份。恢复到新盘前需要从备份清单核对这项条件。

启用稳定项目分组 ID后，就地恢复也要求备份保留已启用项目标记及全部历史分组 ID。

参考 [Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https) 和 [Caddy 的 Docker Compose 配置](https://caddyserver.com/docs/running#docker-compose)。

## Self-service account admission

Deployment defaults to one-time invitations; set `PACE_CLOUD_REGISTRATION_MODE=self_service`
explicitly to permit account/password registration and `PACE_CLOUD_ACCOUNT_LIMIT=50` (1–10000,
includes disabled/retired accounts) to bound admissions. Existing invitations and generated
access keys continue to work; set mode to `closed` to stop creating accounts without interrupting
existing logins. The client discovers the mode at `GET /v1/account/register`.
New passwords require 12–128 printable non-space ASCII characters, and are stored as
salted PBKDF2-HMAC-SHA256 (600,000 rounds), never as plaintext. An existing issued access key
continues to use its high-entropy digest. Password accounts obtain a revocable session at
`POST /v1/session`; only the legacy access-key accounts support the old Basic workspace API.
The service bounds registration/login attempts by peer and globally; reverse proxies may share a
peer bucket. Provide deployment-level TLS, rate limits, monitoring, storage quotas, and backup
maintenance before expanding a course deployment to arbitrary public users. No email recovery
is implemented; the administrator can rotate a lost credential with the existing CLI.
