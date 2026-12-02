# 宿主备份与数据/密钥迁移工具（host_migrate）

> 状态：可运行的宿主端运维工具。本文是实现与操作说明，格式以
> `apps/host/lib/src/migration/package_format.dart` 为唯一权威实现。
> 相关背景见 [一期备份与恢复现状](../phase-one/backup-restore.md)。

## 1. 目的与适用范围

`host_migrate` 在宿主端完成三件事，不涉及客户端、不新增 HTTP 接口：

1. **生产备份**：把宿主数据目录（SQLite 数据库、媒体附件、环境文件、语音厂商配置、
   当前平台 KEK）导出为一个**口令加密**的迁移包 `*.jyhostpkg`。
2. **数据/密钥迁移**：在另一台机器（Windows → Linux，或反向）导入该包，用包内
   裸 KEK 解开数据库，再以**目标平台**的保护方式重新封装 KEK（Windows DPAPI /
   POSIX 0600 文件）。
3. **恢复演练**：`verify` 校验包完整性与数据库完整性；`drill` 解包到指定目录并
   执行探针（解开 `key_store.wrapped_dek`，再读一条加密消息正文），证明旧数据
   真的可读，而不只是哈希对得上。

工具只在宿主端运行，**不修改**生产数据目录，**不推送/上传**任何数据。

## 2. 快速上手

```powershell
# apps/host 目录下
dart run tool/host_migrate.dart --help

# 生产备份（宿主运行时必须 --online；建议由 systemd timer 调用）
dart run tool/host_migrate.dart export `
  --data-dir C:\jyqa-c0208b7\host-data `
  --out D:\jingyu-host-backups\encrypted-20261203.jyhostpkg `
  --online `
  --passphrase-file C:\secrets\migration-passphrase.txt

# 迁移到新机器（Linux/Windows 均可）
dart run tool/host_migrate.dart import `
  --package /backups/encrypted-20261203.jyhostpkg `
  --data-dir /var/lib/jingyu-host `
  --force

# 只校验
dart run tool/host_migrate.dart verify --package /backups/encrypted-20261203.jyhostpkg

# 恢复演练（不接触正式数据目录）
dart run tool/host_migrate.dart drill `
  --package /backups/encrypted-20261203.jyhostpkg `
  --work-dir /tmp/jingyu-drill-20261203
```

口令来源优先级（**不接受 `--passphrase` 参数，避免口令进入进程 argv**）：

1. `--passphrase-file <文件>`：读取文件内容，去掉 UTF-8 BOM 与一个行尾换行；
2. 环境变量 `JINGYU_MIGRATION_PASSPHRASE`；
3. 终端 stdin 交互输入：Windows 用 `SetConsoleMode` 关闭 `ENABLE_ECHO_INPUT`，
   POSIX 用 `stty -echo` 关闭回显；无法关闭回显时 **fail-closed**（退出 2），
   提示改用口令文件或环境变量。

口令不会出现在 argv、日志、异常信息或测试夹具中；工具输出的只有包路径、包
SHA-256、成员数、表计数等元数据。

## 3. 命令与退出码

| 子命令 | 参数 | 说明 |
|---|---|---|
| `export` | `--data-dir <dir>` `--out <pkg>` `[--online]` `[--include-logs]` `[--passphrase-file <f>]` | 生成加密迁移包（原子写 + `<pkg>.sha256` 旁文件） |
| `import` | `--package <pkg>` `--data-dir <dir>` `[--force]` `[--passphrase-file <f>]` | 恢复/迁移数据并写目标平台 KEK |
| `verify` | `--package <pkg>` `[--passphrase-file <f>]` | 只校验包结构/口令/成员哈希/数据库 `integrity_check`，不写数据目录 |
| `drill` | `--package <pkg>` `--work-dir <dir>` `[--passphrase-file <f>]` | 解包到演练目录 + 探针，保留解包目录供人工检查 |
| `--help` / `-h` | - | 用法说明，退出 0 |

退出码：

| 退出码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 参数错误 / 口令错误 / 目标目录非空等可纠正问题 |
| 3 | 迁移包损坏、包头被篡改、成员 SHA-256 不符、`.sha256` 旁文件不符 |
| 4 | 恢复探针失败（包能解开，但 KEK/数据库/消息正文读不出来） |
| 1 | 其它本地 I/O 或内部错误 |

`verify`/`drill`/`import` 对同一份坏包或错口令给出一致的退出码；错误输出第一行
`error: code=<机器可读码> exit=<退出码>`，第二行是中文说明（不含任何密钥材料）。

## 4. 包格式 v1（`JYHOSTPKG1`）

### 4.1 文件布局

```text
magic            "JYHOSTPKG1\n"                     (11 字节)
u32 BE           headerLength
header JSON      headerLength 字节 UTF-8 明文

之后重复加密分块记录（每块明文 1 MiB，最后一块可短）：
u32 BE           recordLength    // 长度字段之后的字节数 = 4 + 12 + ctLen + 16
u32 BE           chunkIndex      // 从 0 递增
12 字节          nonce
ciphertext || 16 字节 GCM tag
```

- 加密算法：AES-256-GCM（pointycastle，纯 Dart，跨平台）。
- 每块 AAD：`UTF-8("JYHOSTPKG1|<packageId>|<chunkIndex>")`。
  分块序号被认证，乱序/重放/删块会失败。
- 派生密钥：PBKDF2-HMAC-SHA256，**600000 轮**，16 字节随机盐，输出 32 字节。

### 4.2 明文 header JSON

```json
{
  "format": "jingyu-host-package",
  "version": 1,
  "createdAt": "2026-12-03T00:10:22.674Z",
  "packageId": "<base64(16 随机字节)>",
  "source": {
    "platform": "windows",
    "hostVersion": "0.1.0",
    "dataDirName": "host-data"
  },
  "database": {
    "userVersion": 0,
    "integrityCheck": "ok",
    "schemaVersion": 1250,
    "migrationCount": 120,
    "tableCounts": { "account": 13, "device": 9, "messages": 1063, "attachments": 49, "...": 0 }
  },
  "kdf": {
    "name": "pbkdf2-hmac-sha256",
    "iterations": 600000,
    "salt": "<base64(16)>",
    "verifier": "<base64(16)>"
  },
  "cipher": { "name": "aes-256-gcm", "chunkSize": 1048576 }
}
```

- header 是明文（可读元数据），但通过清单里的 `headerSha256` 绑定：篡改
  `createdAt`/表计数等字段会在读取清单时被识别（退出 3）。
- `kdf.verifier` = `HMAC-SHA256(派生密钥, "JYHOSTPKG1-kdf-verifier")` 前 16 字节。
  它让工具把「口令错误」（退出 2）与「密文损坏」（退出 3）区分开，且不泄露口令。
- 读取时要求 `iterations` 在 `[100000, 5000000]`、`chunkSize == 1048576`、
  `packageId`/盐/verifier 为规范 base64 且长度正确；其它值一律拒绝（退出 3）。
  写入方**始终**使用 600000。

### 4.3 解密后的成员流

```text
重复成员：
u32 BE  nameLength
name    UTF-8 相对路径
u64 BE  contentSize
content 字节
```

- **首个成员固定为 `manifest.json`**：

  ```json
  {
    "format": "jingyu-host-package-manifest",
    "version": 1,
    "createdAt": "...",
    "packageId": "...",
    "headerSha256": "<hex>",
    "members": [
      {"path": "host.sqlite", "size": 2695168, "sha256": "<hex>", "mode": "0600"}
    ]
  }
  ```

  清单**不含自身**；列出全部负载成员（含 `kek.bin`）。读取时逐个校验成员路径、
  声明大小与 SHA-256，且不允许清单之外的多余成员/尾部数据。
- 成员路径必须是安全相对路径：拒绝绝对路径、`..`、反斜杠、冒号、控制字符、
  Windows 保留设备名、以点/空格结尾的段。
- 导入时额外执行白名单：只允许 `host.sqlite`、`kek.bin`、`host.env`、
  `voice-vendor.json`、`media/**`、`logs/**`；其它成员一律拒绝（退出 3）。

### 4.4 成员内容

| 成员 | 是否必需 | 说明 |
|---|---|---|
| `manifest.json` | 是 | 首个成员，自带成员清单 |
| `host.sqlite` | 是 | SQLite 一致性快照（不含 `-wal`/`-shm`） |
| `kek.bin` | 是 | **裸 32 字节 KEK**，只存在于加密包内；导入/演练**不会**把它写到磁盘 |
| `host.env` | 否 | 宿主环境文件（可能含 Provider 密钥，整体在加密包内，导入后 0600） |
| `voice-vendor.json` | 否 | 语音厂商本机配置（同上） |
| `media/**` | 否 | 附件本体（`media/<owner>/<id>`） |
| `logs/**` | 否 | 仅在 `export --include-logs` 时包含；顶层 `*.log` 会归入 `logs/<name>` |

明确**不复制**：`host.sqlite.kek`（DPAPI 密文跨机无效）、`host.sqlite-wal`、
`host.sqlite-shm`、`host.sqlite.kek.lock`、`*.sqlite-journal`。

## 5. export 语义

1. 校验数据目录、`host.sqlite`、`output` 不存在（拒绝覆盖）。
2. 生成一致性快照：
   - `--online`：原生 SQLite online backup API（`Database.backup(nPage: -1)`），
     允许宿主运行中导出；随后对快照执行 `PRAGMA integrity_check`。
   - 默认（停机）：若 `host.sqlite-wal`/`-journal` 非空则拒绝（退出 2，提示
     宿主可能正在运行/使用 `--online`），否则复制数据库文件后做完整性检查。
3. 收集成员：`host.sqlite`、`media/**`（递归，拒绝符号链接）、`host.env`、
   `voice-vendor.json`（存在才收）、`--include-logs` 时的日志；通过契约 A 的
   `readKekFile` 解出裸 KEK 放入 `kek.bin`（内存中，仅加密包内）。
4. 先计算所有成员 SHA-256，再写 `manifest.json`，随后**流式**加密写入：
   先写临时文件，成功后 `rename` 到目标路径；失败不留半包。
5. 计算包 SHA-256，写 `<pkg>.sha256`（`sha256sum` 兼容格式：`<hex>  <文件名>`）。
6. 输出摘要：成员数、负载字节数、媒体/日志文件数、DB `integrity_check`、
   schema 版本、迁移条数、关键表计数、源平台、源数据目录名（不含完整路径）。

## 6. import 语义

1. 目标目录检查：路径是符号链接/文件 → 退出 2；非空且无 `--force` → 退出 2。
2. 在目标父目录下创建**临时暂存目录**（权限 0700），解密并逐个校验成员哈希，
   只材料化白名单成员；`kek.bin` 只留在内存。
3. 探针（见 §8）通过后才继续：失败 → 退出 4，暂存目录删除，**目标目录完全不动**。
4. 用契约 A 的 `writeKekFile` 把裸 KEK 写为暂存目录里的
   `<stage>/host.sqlite.kek`（Windows DPAPI / POSIX 0600）。
5. 发布：
   - 目标不存在 → 暂存目录 rename 到目标；
   - 目标是空目录 → 删除空目录后 rename；
   - 目标非空且 `--force` → 先把旧目录改名为
     `<data-dir>.pre-import-<UTC 时间戳>`（冲突自动加序号），再 rename；
     rename 失败会尝试把旧目录改回原名。
6. 输出摘要与探针结果；旧目录路径（如有）会打印供回滚。
7. 首次用新数据启动宿主时，若目标机宿主版本较新，会按既有 migrations 补齐
   缺失表结构；**不要用旧版本二进制读新 schema**。

## 7. verify 语义

- 校验包文件本身 SHA-256；若 `<pkg>.sha256` 旁文件存在则比对（不符 → 3）。
- 校验 magic/header/清单/包头摘要/分块序号/GCM 认证/成员 SHA-256。
- 把 `host.sqlite` 解到系统临时目录做 `PRAGMA integrity_check` 与表计数，
  随后删除临时目录；不写任何数据目录，不执行 KEK/消息探针（那是 `drill`）。

## 8. drill 语义与探针

`drill --work-dir <dir>`：目标目录必须不存在或为空；解包到该目录并**保留**，
便于人工检查（`kek.bin` 不落盘、不写平台 KEK 文件）。

探针在导入/演练中执行，证明旧数据可读：

1. 只读打开 `host.sqlite`（`file:...?immutable=1`，不产生 WAL/SHM）。
2. `PRAGMA integrity_check` 必须为 `ok`；必须存在 `key_store`/`schema_migrations`。
3. 用包内裸 KEK 构造 `AesGcmColumnCipher`，解密 `key_store.wrapped_dek`
   （AAD = `key_store:wrapped_dek:primary`）→ 得到 32 字节 DEK。
4. 用 DEK 解密 1 条 `messages.body`（AAD = `messages:body:<message_id>`，
   规则与 `apps/host/lib/src/messages/sqlite_message_store.dart` 一致，
   该文件只读复用、不修改），并确认明文是 JSON 对象。
5. 统计账号/设备/消息/附件/key_store 数量、schema 版本、迁移条数。
6. 若数据库没有任何消息（全新宿主），`message_body=skipped` 仍视为通过；
   `key_store` 必须存在且可解开。

探针失败一律退出 4（区分于包损坏 3）。

## 9. 安全属性与已知限制

### 9.1 安全属性

- 包内数据（**包括裸 KEK**）只受口令保护：口令 + PBKDF2-600000 派生 AES-256-GCM。
  **口令强度就是备份的强度**；导出要求口令至少 12 个 UTF-8 字节。建议随机生成
  ≥24 字节口令并放入 0600 文件，与备份分开保管。
- 每块独立随机 nonce；AAD 绑定 magic、`packageId`、块序号；包头经清单摘要绑定。
- 路径穿越、绝对路径、Windows 保留名、未知成员、重复成员、符号链接一律拒绝。
- `kek.bin` 只在加密包内；导入/演练解密后只存在内存，导入时立刻用 `writeKekFile`
  转为目标平台保护（Windows DPAPI 当前用户；POSIX `0600`，父目录 `0700`）。
- 目标平台 KEK 与源平台 KEK 是**同一把裸 KEK 的重新封装**，因此迁移后旧数据库
  里的 `wrapped_dek` 仍可解开，无需重新加密所有消息。
- 全程不把敏感内容（口令、明文数据、KEK/DEK 材料）写入 stdout、stderr、异常、
  argv 或测试夹具。

### 9.2 限制

- **没有自动轮转/定时/异地副本**：定时备份需由 systemd timer/计划任务调用
  `export`（Linux 见 `docs/linux-deployment.md`）。本工具不负责保留策略。
- `--include-logs` 只收 `<data-dir>/logs/**` 与顶层 `*.log`（归入 `logs/`）；
  其它运维文件不会自动纳入。
- 非 `--online` 导出只做 WAL 非空检查，不做进程探测；**停机导出前仍应确认宿主
  已停止**（WAL 为空通常意味着已 checkpoint，但这不是强保证）。
- 大包导出/导入时间主要花在 PBKDF2 与纯 Dart AES-GCM 上：Windows 本地实测
  600000 轮 PBKDF2 约 17 秒/次（Dart 纯实现）；数据部分按 1 MiB 分块流式处理，
  内存占用有界。2C2G Linux 会更慢，备份/恢复窗口需预留分钟级时间。
- `verify` 不验 KEK/消息正文（那是 `drill`）；`verify` 通过不代表旧数据一定能解。
- Windows 本地测试覆盖 DPAPI 分支；POSIX 的 `0600` KEK 文件与 `0700` 数据目录
  分支由 Linux CI job（`tool/check_linux.sh`）覆盖，本机 Windows 无法验证。
  POSIX 权限是 best-effort `chmod`（通过 libc FFI）；`writeKekFile` 自行保证
  KEK 文件权限，数据目录权限失败不会导致导入失败，但会削弱本机隔离。
- `import` 不做 schema 降级/升级：数据文件原样落盘，由目标机宿主启动时执行
  缺失的 migrations。跨大版本迁移前应先备份目标机原数据目录。
- 媒体文件按普通文件复制；不解析/不压缩/不校验媒体内容是否可播放。
- 本工具不处理客户端数据、不导出明文 JSON、不替代一期「聊天记录导出」功能。
- 恢复演练的 `--work-dir` 会保留解包结果（含用户数据），演练后应人工删除。
- 迁移包是**离线介质**：不要通过公网/聊天工具传输；传输后先用 `verify` 并核对
  `.sha256`。

## 10. 故障排查

| 现象 | 可能原因 | 处理 |
|---|---|---|
| 退出 2 `wrong_passphrase` | 口令错/换行处理/口令文件内容 | 用 `--passphrase-file` 重试；确认文件只有一行 |
| 退出 2 `host_running_requires_online` | WAL 非空（宿主在写） | 停宿主，或加 `--online` |
| 退出 2 `target_not_empty` | 目标目录已有数据 | 确认后加 `--force`（会保留旧目录） |
| 退出 3 `chunk_auth_failed` / `member_hash_mismatch` | 包被截断/篡改/传输损坏 | 从原始备份重新复制，先 `verify` |
| 退出 3 `sidecar_mismatch` | `.sha256` 旁文件与包不一致 | 重新生成/重新拷贝，检查介质 |
| 退出 3 `member_not_allowed` | 非本工具生成的包/新版本成员 | 用匹配版本的工具；不要手工改包 |
| 退出 4 `key_unwrap_failed` | 包内 KEK 与数据库不匹配 | 包与数据串了；换正确的备份 |
| 退出 4 `message_body_unreadable` | 消息加密规则/数据损坏 | 保留 `drill` 目录并上报，勿覆盖生产数据 |

## 11. 测试与验收（本地实测）

Windows x64、Dart 3.14.0（Flutter 自带 SDK）。测试全部使用临时目录与合成数据；
固定假口令/假 KEK，不含任何真实密钥。

```powershell
cd apps/host
dart analyze --fatal-infos
dart format --set-exit-if-changed lib/src/migration tool/host_migrate.dart test/migration
dart test test/migration
```

覆盖范围：

- 容器：round-trip（含 >1 MiB 多分块）、真实 PBKDF2 向量、600000 轮 header、
  错口令、篡改 header/盐/密文/块序号、截断、尾部多余数据、坏 magic/超长 header、
  路径穿越/绝对路径/重复成员/成员哈希不符、导入白名单、`.sha256` 校验。
- 端到端（临时目录 + 契约 A 的真实平台 KEK）：
  `export → verify → drill → import`，断言：
  DB `integrity_check=ok`、账号/设备/消息计数、`wrapped_dek` 可用包内 KEK 解开、
  消息正文用 DEK 解开、目标目录无 `kek.bin`/WAL/SHM、`--force` 旧目录保留、
  非空目标拒绝、错口令/坏包/错 KEK 的退出码、`--online` 与停机导出的 WAL 规则、
  POSIX 0600/0700 权限（Linux CI）。

实测命令与结果见 §11.1；`apps/host/test/migration/` 下测试是唯一可复现证据。

### 11.1 生产备份副本实测（2026-12-03，Windows x64）

源：工单目录 `backups/prod-20261203-001022`（生产在线备份的**只读副本**，
`host.sqlite-wal` 为 0 字节，因此走默认停机快照路径；生产目录本身未被写入）。
全程使用随机生成的一次性口令文件，口令不写入仓库/日志。

```powershell
dart run tool/host_migrate.dart export --data-dir backups/prod-20261203-001022 `
  --out tmp-migrate/prod-drill.jyhostpkg --passphrase-file tmp-migrate/passphrase.txt
dart run tool/host_migrate.dart verify --package tmp-migrate/prod-drill.jyhostpkg --passphrase-file tmp-migrate/passphrase.txt
dart run tool/host_migrate.dart drill  --package tmp-migrate/prod-drill.jyhostpkg --work-dir tmp-migrate/drill --passphrase-file tmp-migrate/passphrase.txt
dart run tool/host_migrate.dart import --package tmp-migrate/prod-drill.jyhostpkg --data-dir tmp-migrate/restored/host-data --passphrase-file tmp-migrate/passphrase.txt
```

实测结果（退出码均为 0）：

- `export`：52 个成员（`host.sqlite` + 49 个 media + `host.env` + `kek.bin`；
  源副本无 `voice-vendor.json`，故不生成空文件），payload **8,398,107 字节**；
  DB `integrity_check=ok`，schema_version=1206，migrations=86，
  account=13、device=9、messages=1063、attachments=49、key_store=1；
  包 SHA-256 `48aaf8524307256acf03d1605a906759d8813eb69e54538cf0362299ae70af13`，
  `.sha256` 旁文件生成。
- `verify`：`sidecar=ok`，52 个成员 / 8,398,107 字节，DB 完整性/计数同上。
- `drill`：probe `integrity=ok key_store=ok message_body=ok`，计数 13/9/1063/49，
  schema_version=1206，migrations=86；解包目录保留供检查，目录内**无** `kek.bin`。
- `import`：目标目录新建成功，`kek=platform_protected`（目标机 DPAPI），
  probe 与 drill 相同；目标 `host.sqlite` 的 SHA-256 与源副本完全一致
  （`52C750E0316B9F662673A3656C87F8533108A0570EDDAF3FA5C5AA391915CE96`），
  49 个 media 文件逐一 SHA-256 一致，目标目录无 `kek.bin`、无 `-wal`/`-shm`；
  另用 `readKekFile('<target>/host.sqlite.kek')` + `AesGcmColumnCipher` 复核：
  目标机 KEK 可解开 `wrapped_dek`，DEK 可解开一条真实消息正文。
- 说明：本次真实副本只有 `host.env`，没有 `voice-vendor.json`；生产数据目录本身
  未被本工具读写。`--online` 在线导出与非空 WAL 拒绝逻辑由运行中 WAL 夹具测试
  覆盖，未直接对运行中的生产宿主执行导出。

