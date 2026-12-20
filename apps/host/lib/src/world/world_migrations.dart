import '../storage/migrations.dart';

/// M10 world migrations (reserved range 900–999).
///
/// Migration numbers and SQL are append-only; never change published semantics.
const List<Migration> worldMigrations = [
  Migration(900, 'world space layout', '''
CREATE TABLE world_space_layouts (
  space_id TEXT PRIMARY KEY NOT NULL,
  version INTEGER NOT NULL CHECK(version > 0),
  style TEXT NOT NULL,
  main_color TEXT,
  updated_at TEXT NOT NULL
);
CREATE TABLE world_space_rooms (
  space_id TEXT NOT NULL,
  room_id TEXT NOT NULL,
  name TEXT NOT NULL,
  sort_order INTEGER NOT NULL,
  PRIMARY KEY(space_id, room_id)
);
CREATE TABLE world_room_furniture (
  space_id TEXT NOT NULL,
  room_id TEXT NOT NULL,
  item_id TEXT NOT NULL,
  asset_id TEXT NOT NULL,
  x REAL NOT NULL,
  y REAL NOT NULL,
  z REAL NOT NULL,
  rotation REAL NOT NULL,
  PRIMARY KEY(space_id, room_id, item_id)
);
'''),
  Migration(901, 'world presence positions', '''
CREATE TABLE world_presence (
  resident_id TEXT PRIMARY KEY NOT NULL,
  space_id TEXT NOT NULL,
  home_space_id TEXT NOT NULL,
  x REAL NOT NULL,
  y REAL NOT NULL,
  z REAL NOT NULL,
  motion TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX idx_world_presence_space ON world_presence(space_id);
'''),
  Migration(902, 'world visit sessions and events', '''
CREATE TABLE world_visits (
  visit_id TEXT PRIMARY KEY NOT NULL,
  visitor_id TEXT NOT NULL,
  host_owner_id TEXT NOT NULL,
  location TEXT NOT NULL CHECK(location IN ('yard','indoor')),
  status TEXT NOT NULL CHECK(status IN ('active','ended','timed_out','denied')),
  started_at TEXT NOT NULL,
  ended_at TEXT
);
CREATE INDEX idx_world_visits_host ON world_visits(host_owner_id, status);
CREATE TABLE world_presence_events (
  id INTEGER PRIMARY KEY,
  action TEXT NOT NULL,
  visitor_id TEXT,
  host_owner_id TEXT,
  visit_id TEXT,
  at TEXT NOT NULL,
  details TEXT NOT NULL
);
CREATE INDEX idx_world_presence_events_host
  ON world_presence_events(host_owner_id, id);
'''),
  Migration(903, 'world avatar registry', '''
CREATE TABLE world_avatars (
  avatar_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('vrm','live2d')),
  model_id TEXT NOT NULL,
  profile_rev INTEGER NOT NULL CHECK(profile_rev > 0),
  param_map TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX idx_world_avatars_owner ON world_avatars(owner_id);
CREATE TABLE world_avatar_active (
  owner_id TEXT PRIMARY KEY NOT NULL,
  avatar_id TEXT NOT NULL,
  profile_rev INTEGER NOT NULL
);
'''),
  Migration(904, 'world visit invitations', '''
CREATE TABLE world_invitations (
  token TEXT PRIMARY KEY NOT NULL,
  visitor_id TEXT NOT NULL,
  host_owner_id TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX idx_world_invitations_pair
  ON world_invitations(host_owner_id, visitor_id);
'''),
  Migration(905, 'world avatars store references only', '''
CREATE TABLE world_avatars_v905 (
  avatar_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('vrm','live2d')),
  model_id TEXT NOT NULL,
  profile_rev INTEGER NOT NULL CHECK(profile_rev > 0),
  updated_at TEXT NOT NULL
);
INSERT INTO world_avatars_v905(avatar_id, owner_id, kind, model_id, profile_rev, updated_at)
  SELECT avatar_id, owner_id, kind,
    CASE
      WHEN length(model_id) BETWEEN 1 AND 128
       AND substr(model_id, 1, 1) GLOB '[A-Za-z0-9]'
       AND model_id NOT GLOB '*[^A-Za-z0-9._-]*'
       AND model_id NOT GLOB 'legacy_*'
      THEN model_id
      ELSE 'legacy_' || lower(hex(CAST(avatar_id AS BLOB)))
    END,
    profile_rev, updated_at
  FROM world_avatars;
DROP TABLE world_avatars;
ALTER TABLE world_avatars_v905 RENAME TO world_avatars;
CREATE INDEX idx_world_avatars_owner ON world_avatars(owner_id);
'''),
  Migration(906, 'world avatars per device', '''
ALTER TABLE world_avatars ADD COLUMN device_id TEXT NOT NULL DEFAULT 'legacy';
CREATE INDEX idx_world_avatars_owner_device
  ON world_avatars(owner_id, device_id);

CREATE TABLE world_avatar_active_v906 (
  owner_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  avatar_id TEXT NOT NULL,
  profile_rev INTEGER NOT NULL,
  PRIMARY KEY(owner_id, device_id)
);
INSERT INTO world_avatar_active_v906(owner_id, device_id, avatar_id, profile_rev)
  SELECT owner_id, 'legacy', avatar_id, profile_rev
  FROM world_avatar_active;
DROP TABLE world_avatar_active;
ALTER TABLE world_avatar_active_v906 RENAME TO world_avatar_active;
'''),
  Migration(907, 'world AI reception switch', '''
CREATE TABLE world_reception_settings (
  owner_id TEXT PRIMARY KEY NOT NULL,
  ai_receives_while_absent INTEGER NOT NULL CHECK(ai_receives_while_absent IN (0,1)),
  updated_at TEXT NOT NULL
);
'''),
  // v2.1 §5.6/§10.2：presence 增加室内隐私门禁所需的可选字段（append-only）。
  // 全部 nullable：旧行缺省为 NULL，按宅外/公共记录处理，旧客户端不回读新列。
  Migration(908, 'world presence walk and indoor fields', '''
ALTER TABLE world_presence ADD COLUMN location TEXT;
ALTER TABLE world_presence ADD COLUMN cell_id TEXT;
ALTER TABLE world_presence ADD COLUMN yaw REAL;
'''),
  // v1.6 室内行走：房间可行走盒，append-only、全部 nullable，缺省回退别墅整盒。
  Migration(909, 'world room walk bounds', '''
ALTER TABLE world_space_rooms ADD COLUMN min_x REAL;
ALTER TABLE world_space_rooms ADD COLUMN max_x REAL;
ALTER TABLE world_space_rooms ADD COLUMN min_z REAL;
ALTER TABLE world_space_rooms ADD COLUMN max_z REAL;
'''),
  // v2.1 E8：VRM 好友可见资产库（字节在 media/ 之外；backup_excluded 供备份/导出索引排除）。
  // 编号顺延为 910：909 已被室内行走盒占用，迁移号必须唯一。
  Migration(910, 'vrm friend-visible asset library', '''
CREATE TABLE vrm_assets (
  asset_id TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  sha256 TEXT NOT NULL DEFAULT '',
  size_bytes INTEGER NOT NULL DEFAULT 0,
  visibility TEXT NOT NULL DEFAULT 'friends' CHECK(visibility IN ('private','friends')),
  display_name TEXT,
  backup_excluded INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, asset_id)
);
CREATE INDEX idx_vrm_assets_owner ON vrm_assets(owner_id);
'''),
  // R3/W1：布局格式与 canonical manifest 身份。旧行默认 1（legacy）并原样保留，
  // 迁移不重写房间/名称/版本，也不按旧房序或中文名猜映射；format=2 由宿主校验后写入。
  Migration(911, 'world layout manifest format', '''
ALTER TABLE world_space_layouts ADD COLUMN layout_format INTEGER NOT NULL DEFAULT 1;
ALTER TABLE world_space_layouts ADD COLUMN manifest_version INTEGER;
ALTER TABLE world_space_layouts ADD COLUMN manifest_sha256 TEXT;
'''),
  // R3/W3：门状态持久化 + 单调对象版本 + 延迟关门 pending 标记。append-only：
  // 只新增表，不改既有表/列；旧库升级后无行，缺省门仍为 closed(rev 0)。
  // revision 任何真实变化 +1（含 pending_close 翻转），跨重启单调；pending_close
  // 让「门洞占用时延迟关门」在宿主重启后仍能被下一 tick 结算。
  Migration(912, 'world door state persistence', '''
CREATE TABLE world_doors (
  space_id TEXT NOT NULL,
  door_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN ('open','closed','locked')),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  pending_close INTEGER NOT NULL DEFAULT 0 CHECK(pending_close IN (0,1)),
  pending_requested_by TEXT,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(space_id, door_id)
);
CREATE INDEX idx_world_doors_space ON world_doors(space_id);
'''),
  // R3/W5：交互物（灯/座椅/可搬物）动态状态。默认对象不落行，首次真实变化插入；
  // revision 每次真实变化 +1，跨重启单调（CAS 与快照投影用）。safe_* 是掉线/重启
  // 恢复用的最近合法位（可搬物）；灯/座位可为 NULL。
  Migration(913, 'world interact objects', '''
CREATE TABLE world_object_state (
  space_id TEXT NOT NULL,
  object_id TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK(revision >= 1),
  state TEXT NOT NULL CHECK(state IN ('available','occupied','on','off','placed','held')),
  room_id TEXT NOT NULL,
  x REAL,
  z REAL,
  yaw REAL,
  safe_room_id TEXT,
  safe_x REAL,
  safe_z REAL,
  safe_yaw REAL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(space_id, object_id)
);
'''),
  // R3/W5：通用独占资源预约/租约账本（W5 座位/物件；W4 未来活动点位可迁入）。
  // 占用键 = (space_id, object_id, slot_id)：单椅 slot='0'，整件搬动用保留槽
  // '@carry'。同一 slot 由部分唯一索引保证最多一条 active claim；整件搬动与
  // 任意座位槽互斥、整件持有与任意座位互斥由服务在同一事务内校验。
  // 释放谓词带 holder/device/claim/host_epoch/control_gen（GPT 交接稿）。
  Migration(914, 'world resource claims', '''
CREATE TABLE world_interaction_leases (
  lease_id TEXT PRIMARY KEY NOT NULL,
  space_id TEXT NOT NULL,
  resource_kind TEXT NOT NULL CHECK(resource_kind IN ('seat','item','activity_spot')),
  object_id TEXT NOT NULL,
  slot_id TEXT NOT NULL,
  holder_kind TEXT NOT NULL CHECK(holder_kind IN ('account','ai')),
  resident_id TEXT NOT NULL,
  device_id TEXT,
  action_id TEXT,
  phase TEXT NOT NULL DEFAULT 'active',
  host_epoch TEXT,
  control_gen INTEGER NOT NULL DEFAULT 0,
  acquired_at TEXT NOT NULL,
  expires_ms INTEGER,
  released_at TEXT,
  release_reason TEXT
);
CREATE UNIQUE INDEX ux_world_interaction_leases_slot
  ON world_interaction_leases(space_id, object_id, slot_id) WHERE released_at IS NULL;
CREATE INDEX idx_world_interaction_leases_holder
  ON world_interaction_leases(resident_id, device_id, released_at);
CREATE INDEX idx_world_interaction_leases_lease
  ON world_interaction_leases(expires_ms) WHERE released_at IS NULL;
CREATE INDEX idx_world_interaction_leases_object
  ON world_interaction_leases(space_id, object_id, released_at);
'''),
  // R3/W5：交互命令持久幂等回执（PK account+device+commandId）。重放返回首次
  // 结果 + duplicate；同 id 异 body 拒绝；TTL 10 分钟由 tick 清理；启动恢复清空。
  Migration(915, 'world interact commands', '''
CREATE TABLE world_command_receipts (
  account_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  command_id TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  result_json TEXT NOT NULL,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  PRIMARY KEY(account_id, device_id, command_id)
);
CREATE INDEX idx_world_command_receipts_expiry ON world_command_receipts(expires_at);
'''),
  // R3/W5：行程持久化（启动恢复后不续走）。active 唯一索引按 resident：同一居民
  // 同时最多一段进行中行程；recovery_state 标 `recovered_host_restart`。
  Migration(916, 'world journeys', '''
CREATE TABLE world_journeys (
  journey_id TEXT PRIMARY KEY NOT NULL,
  resident_id TEXT NOT NULL,
  host_owner_id TEXT NOT NULL,
  home_space_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('visit','stroll','roomMove')),
  location TEXT NOT NULL CHECK(location IN ('yard','indoor')),
  status TEXT NOT NULL,
  destination_room_id TEXT,
  visit_id TEXT,
  active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1)),
  distance REAL NOT NULL DEFAULT 0,
  direction INTEGER NOT NULL DEFAULT 1,
  active_ms INTEGER NOT NULL DEFAULT 0,
  checkpoint_id TEXT,
  path_json TEXT NOT NULL,
  recovery_state TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  ended_at TEXT
);
CREATE UNIQUE INDEX ux_world_journeys_active_resident
  ON world_journeys(resident_id) WHERE active = 1;
CREATE INDEX idx_world_journeys_space_active ON world_journeys(host_owner_id, active);
'''),
  // R3/W5：拜访/邀请恢复列（append-only ALTER）：邀请一次性/过期/撤销；拜访
  // 有效期/最近活跃/结束原因（timed_out/blocked/host_restart）。
  Migration(917, 'world visit recovery', '''
ALTER TABLE world_invitations ADD COLUMN expires_at TEXT;
ALTER TABLE world_invitations ADD COLUMN consumed_at TEXT;
ALTER TABLE world_invitations ADD COLUMN revoked_at TEXT;
ALTER TABLE world_visits ADD COLUMN expires_at TEXT;
ALTER TABLE world_visits ADD COLUMN last_seen_at TEXT;
ALTER TABLE world_visits ADD COLUMN ended_reason TEXT;
ALTER TABLE world_visits ADD COLUMN invitation_token TEXT;
ALTER TABLE world_visits ADD COLUMN paused_at TEXT;
ALTER TABLE world_visits ADD COLUMN paused_until TEXT;
ALTER TABLE world_visits ADD COLUMN paused_x REAL;
ALTER TABLE world_visits ADD COLUMN paused_y REAL;
ALTER TABLE world_visits ADD COLUMN paused_z REAL;
ALTER TABLE world_visits ADD COLUMN paused_cell_id TEXT;
ALTER TABLE world_visits ADD COLUMN paused_yaw REAL;
ALTER TABLE world_visits ADD COLUMN greeting_sent_at TEXT;
CREATE INDEX idx_world_visits_status_expires ON world_visits(status, expires_at);
CREATE INDEX idx_world_visits_paused ON world_visits(status, paused_until);
CREATE INDEX idx_world_invitations_pair_created ON world_invitations(host_owner_id, visitor_id, created_at);
'''),
  // R3/W5：每空间恢复代次 + 主人在线信号（连接计数 + last_seen TTL）。
  // 无行时拜访策略保持旧的「账号未禁用≈在场」近似。
  Migration(918, 'world space runtime', '''
CREATE TABLE world_space_runtime (
  space_id TEXT PRIMARY KEY NOT NULL,
  recovery_generation INTEGER NOT NULL DEFAULT 0,
  recovered_at TEXT,
  owner_online INTEGER NOT NULL DEFAULT 0 CHECK(owner_online IN (0,1)),
  owner_connections INTEGER NOT NULL DEFAULT 0,
  owner_last_seen_at TEXT
);
'''),
];
