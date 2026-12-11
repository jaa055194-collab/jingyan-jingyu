// Applied allocation (illustrative, append-only): M01 1; M02 100–101;
// M03 200–217; M04 300–307 plus social 310–311 (moments), 320–323 (group
// collaboration: polls/chains/todos/group calendar) and 330–331 (group album
// and group files); M05 500–505 and 506 (AC-12 image first slice); M06 600–613
// and 615–619 (阶段五人格框架 v2.1); M07 700–703 + 710; M09 800–803 plus 810
// (time capsules) and 811 (goals); M10 900–907; M12 1200–1206.
// P1 complete-agent host control plane: 1300–1302.
// 阶段六新增 217（闪照）、320–323、330–331。
// The earlier per-module range sketch did not match the actual versions.
// Check all registered and opt-in migrations before allocating further versions;
// published migration numbers and SQL are append-only, never renumbered.
class Migration {
  const Migration(this.version, this.name, this.sql);
  final int version;
  final String name;
  final String sql;
}

const List<Migration> allMigrations = [
  Migration(1, 'storage foundation', '''
CREATE TABLE schema_migrations (
  version INTEGER PRIMARY KEY,
  name TEXT NOT NULL
);
CREATE TABLE key_store (
  id TEXT PRIMARY KEY,
  wrapped_dek TEXT NOT NULL
);
CREATE TABLE audit_log (
  id INTEGER PRIMARY KEY,
  at TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  action TEXT NOT NULL,
  target_kind TEXT NOT NULL,
  target_id TEXT NOT NULL,
  meta TEXT NOT NULL
);
CREATE INDEX audit_log_target ON audit_log(target_kind, target_id, id);
'''),
];
