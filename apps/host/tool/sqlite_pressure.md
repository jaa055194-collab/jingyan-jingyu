# SQLite 压力测试工具（tool/sqlite_pressure.dart）

对宿主的**单条串行 SQLite 连接**施加混合负载，量化写入、同步、搜索、导出、
管理端用量汇总与在线备份互相争抢连接时的延迟、排队与内存表现。全部在进程内
完成：不起 HTTP 服务、不改协议、不访问网络，只用合成数据。

## 用途

- 为后续读连接池 / 写连接拆分等优化提供可对比的基线（`--label=baseline`）。
- 观察长事务（`AdminUsageReader.summary` 的 `BEGIN IMMEDIATE` 全表物化）、
  全量导出、在线备份对前台消息读写延迟的影响。
- 观察备份第二连接与主连接之间的 `SQLITE_BUSY` 竞争。

## 运行

在 `apps/host` 目录下执行：

```sh
# 默认基线：10000 条种子消息、8 个会话、60 秒混合负载
dart run tool/sqlite_pressure.dart --out=baseline.json --label=baseline

# 小规模快速验证
dart run tool/sqlite_pressure.dart --out=smoke.json --label=smoke \
  --messages=500 --duration=10 --writers=2 --sync-readers=2

# 只保留写入与同步，关闭搜索 / 导出 / 用量 / 备份
dart run tool/sqlite_pressure.dart --out=write.json --label=writers-only \
  --searchers=0 --export-interval=0 --usage-interval=0 --backup-interval=0
```

参数（`--help` 可查看同样内容）：

| 参数 | 默认 | 含义 |
| --- | --- | --- |
| `--messages=N` | 10000 | 混合阶段前顺序写入的种子消息数 |
| `--conversations=C` | 8 | 会话数（`perf-conv-<k>`） |
| `--duration=S` | 60 | 混合阶段秒数 |
| `--writers=W` | 4 | 追加写 worker 数 |
| `--sync-readers=R` | 4 | 差集同步读 worker 数 |
| `--searchers=S` | 1 | 搜索 worker 数 |
| `--export-interval=S` | 15 | 全量聊天记录导出周期，0 关闭 |
| `--usage-interval=S` | 15 | 管理端用量汇总周期，0 关闭 |
| `--backup-interval=S` | 45 | 在线备份周期，0 关闭 |
| `--pause-ms=MS` | 0 | 连续 worker（写/同步/搜索）每轮之间的暂停毫秒数 |
| `--out=path` | 必填 | JSON 报告输出位置 |
| `--label=string` | baseline | 报告标签，仅允许 `[A-Za-z0-9._-]{1,64}` |

周期性任务（导出 / 用量 / 备份）在混合阶段**立即先跑一次**，再按周期重复，
因此短时长运行也能覆盖这些负载。到点后停止派发新操作，等待在途操作结束，
随后关闭数据库并写出报告。种子吞吐（msg/s）会打印在 stdout，也写入
`seed.messagesPerSecond`。

连续 worker 的每轮之间都用**零时长定时器**（`Future.delayed`）让出事件循环，
`--pause-ms` 只是在这个让出上再增加暂停。`package:sqlite3` 的调用是同步
FFI，若不加这个定时器让出，纯 `await` 链只会产生微任务，测试进程会饿死
自己的定时器与日志（截止时间、测试超时都无法触发），表现为整个套件静默挂起。

## 指标定义

`workloads.<append|sync|search|export|usage|backup>`：

- `count`：尝试次数（含失败）；`errors`：异常或 `Result` 失败的次数；
  `busyErrors`：其中判定为 `SQLITE_BUSY` 的次数。
- `p50Ms` / `p95Ms` / `p99Ms` / `maxMs`：单次操作端到端耗时（含在串行队列里
  排队的时间），单位毫秒。**P95 采用最近秩（nearest-rank）百分位**：把样本按
  升序排序后取第 `ceil(0.95 × N)` 个样本；空样本为 0。

`database.<query|execute|transaction>`：来自 `SqliteDatabase` 的可选 observer
（`DatabaseOpEvent`），只统计公开入口，事务内部 Tx 操作不重复计数。

- `queueWait*`：调用从提交到真正拿到串行连接开始执行的等待。它是单连接
  拥塞的核心信号：排队 P95 远高于操作自身耗时时，说明连接是瓶颈。
- `durationP95Ms` / `durationMaxMs`：拿到连接后的方法体耗时（事务含提交 /
  回滚）。
- `busyCount`：方法体因 `SQLITE_BUSY` 失败的次数（`resultCode == 5` 或错误
  信息含 `database is locked`）。`SQLITE_BUSY` 表示数据库锁被其他连接持有、
  在 `busy_timeout` 内没能拿到锁；本工具故意用只读第二连接做在线备份来制造
  这种竞争，备份自身的失败计入 `workloads.backup.errors` / `busyErrors`。

`rssBytes.{start,max,end}`：混合阶段开始、每秒采样峰值、结束时的
`ProcessInfo.currentRss`（进程常驻内存，字节）。

其余字段：`schema`（报告结构版本）、`label`、`config`（运行参数，不含输出
路径）、`seededMessages`、`durationSeconds`（混合阶段实测秒数）、
`sqliteVersion`。

## 负载与简化说明

- 写入 / 同步走真实 `SqliteMessageStore`（AES-GCM 列加密、幂等 clientMsgId、
  会话内单调 seq），同步读使用滑动 `afterSeq`，读完一轮后回到 0 重读。
- 搜索只使用 `MessageSearchService` 的**逐会话有界解密扫描**路径，未装配盲索引
  （`BlindIndexService`）：种子写入不维护盲索引 token，盲索引候选恒为空，配上
  只会增加无效开销。
- 导出通过 `ChatHistoryExportSource` 的注入闭包列举会话、可见性恒为 1，因此
  **不需要 social / conversation 等额外表**；可见性判定本身不是本次测量对象。
  每次只调用 `conversations()` 完成分页读取、解密与内存组装，不写归档文件、
  不做哈希打包——测量的正是其中数据库相关的部分；超出其内存上限时按失败
  计入 `export.errors`，不会截断历史。
- 用量汇总使用合成管理员夹具（合成 account / device / refresh_token /
  ai_profile / usage_ledger 行，bearer 只是 22 字符的合成串，库内只存其
  SHA-256），使 `summary()` 走真实的鉴权 + 全账本物化事务；ledger 行数随
  `--messages` 缩放（8–2000 行）。
- 备份复用迁移导出的在线快照方式：`sqlite3.open(..., OpenMode.readOnly)` +
  `backup(target, nPage: -1)`，目标是临时目录里的一次性文件。

## 敏感数据规则（必须遵守）

- **只允许合成数据**：会话、发送者、正文、密钥、bearer、账本行全部是工具内
  硬编码的合成常量，不得接入真实账号、真实消息或真实密钥。
- 结果 JSON **不含服务器地址、主机名、IP、文件系统路径**：`--out` 只决定写入
  位置，不进入报告；stdout 摘要同样只打印计数与耗时（报告行只给文件名）。
- 不要把真实目标机的原始日志、数据库文件、`-wal` / `-shm` 旁路文件或含路径的
  运行输出提交到 GitHub；真实机器上的原始日志只留在本机，需要分享时先脱敏。
