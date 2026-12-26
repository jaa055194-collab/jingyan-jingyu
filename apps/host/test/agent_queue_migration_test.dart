import 'dart:io';

import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent_history/agent_history_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// Upgrade-path guard for migration 1303: the run table is rebuilt to add the
/// `queued` status and the durable arrival order, so existing rows (and the
/// child events/approvals that cascade from the parent) must survive.
void main() {
  test('1303 keeps existing runs, events and approvals and admits queued', () async {
    final directory = await Directory.systemTemp.createTemp('agent-queue-1303-');
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    final pre = <Migration>[
      ...allMigrations,
      ...accountsMigrations,
      ...messagesMigrations,
      ...agentMigrations.where((migration) => migration.version <= 1302),
    ];
    final before = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: pre,
    );
    await before.execute(
      '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at
) VALUES('ar-1','owner','agent-ai','ai-account','direct','src-1','running',1,2,'t0','t0')''',
    );
    await before.execute(
      "INSERT INTO agent_run_events(run_id,seq,type,at,payload) VALUES('ar-1',1,'run_started','t0','p')",
    );
    await before.execute(
      '''
INSERT INTO agent_approvals(
 id,run_id,tool_call_id,tool_name,tier,arguments_summary,status,created_at,expires_at
) VALUES('ap-1','ar-1','call-1','bash','exec','encrypted','pending','t0','t1')''',
    );
    await before.close();

    final after = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...agentMigrations,
      ],
    );
    addTearDown(after.close);
    expect(await after.query('SELECT id,status,tools_executed FROM agent_runs'), [
      {'id': 'ar-1', 'status': 'running', 'tools_executed': 2},
    ]);
    expect(
      await after.query('SELECT run_id,seq,type FROM agent_run_events'),
      [
        {'run_id': 'ar-1', 'seq': 1, 'type': 'run_started'},
      ],
    );
    expect(
      await after.query('SELECT id,status FROM agent_approvals'),
      [
        {'id': 'ap-1', 'status': 'pending'},
      ],
    );
    expect(await after.query('PRAGMA foreign_key_check'), isEmpty);

    // The rebuilt table accepts the new status and the durable arrival order.
    await after.execute(
      '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at,queue_seq
) VALUES('ar-2','owner','agent-ai','ai-account','direct','src-2','queued',1,0,'t0','t0',7)''',
    );
    expect(
      (await after.query("SELECT queue_seq FROM agent_runs WHERE id='ar-2'"))
          .single['queue_seq'],
      7,
    );
  });
}
