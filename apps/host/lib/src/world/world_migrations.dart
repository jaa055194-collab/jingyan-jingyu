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
];
