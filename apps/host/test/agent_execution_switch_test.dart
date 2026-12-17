import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/agent/agent_scheduler.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:test/test.dart';

void main() {
  test(
    'disabled host Agent keeps history surfaces without recovery or scheduling',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'agent-execution-switch-',
      );
      addTearDown(() => directory.delete(recursive: true));

      final initial = await buildHost(
        config: HostConfig(dataDir: directory.path),
      );
      final initialDatabase = initial.registry.services.get<Database>();
      await initialDatabase.execute(
        '''
INSERT INTO agent_runs(
  id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
  policy_revision,tools_executed,created_at,updated_at,queue_seq
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
''',
        [
          'queued-before-switch',
          'owner',
          'agent-ai',
          'ai-account',
          'direct',
          'source-before-switch',
          'queued',
          1,
          0,
          '2026-12-17T00:00:00.000Z',
          '2026-12-17T00:00:00.000Z',
          1,
        ],
      );
      await initial.shutdown();

      final disabled = await buildHost(
        config: HostConfig(
          dataDir: directory.path,
          agentExecutionEnabled: false,
        ),
      );
      addTearDown(disabled.shutdown);

      final database = disabled.registry.services.get<Database>();
      final rows = await database.query(
        "SELECT status FROM agent_runs WHERE id='queued-before-switch'",
      );
      expect(rows.single['status'], 'queued');
      expect(disabled.registry.services.get<AgentScheduler>().running, isFalse);
      expect(disabled.agentEvents, isNotNull);
    },
  );
}
