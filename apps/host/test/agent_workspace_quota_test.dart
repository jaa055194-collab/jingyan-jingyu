import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:flutter_agent_harness/io.dart' show LocalExecutionEnv;
import 'package:jingyu_host/src/agent/agent_workspace.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-workspace-quota-');
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentQuotaExecutionEnv env(
    String runId, {
    String ownerId = 'owner',
    AgentWorkspaceQuotaBook? book,
    int runCap = 8,
    int ownerCap = 12,
    int totalCap = 20,
  }) {
    final root = Directory('${directory.path}/$runId')
      ..createSync(recursive: true);
    final quota = AgentWorkspaceQuota(
      workspaceRoot: directory,
      runRoot: root,
      ownerId: ownerId,
      book: book ?? AgentWorkspaceQuotaBook(),
      maxRunBytes: runCap,
      maxOwnerBytes: ownerCap,
      maxTotalBytes: totalCap,
    );
    return AgentQuotaExecutionEnv(
      LocalExecutionEnv(cwd: root.path),
      quota: quota,
    );
  }

  test(
    'actual files, overwrites and appends enforce the per-run byte cap',
    () async {
      final current = env('run');
      expect((await current.writeFile('a.txt', '1234')).isOk, isTrue);
      expect((await current.writeFile('a.txt', '12345678')).isOk, isTrue);
      final tooBig = await current.appendFile('a.txt', 'x');
      expect(tooBig.isErr, isTrue);
      expect(tooBig.errorOrNull?.code, FileErrorCode.permissionDenied);
      expect((await current.readTextFile('a.txt')).valueOrNull, '12345678');
      expect((await current.remove('a.txt')).isOk, isTrue);
      expect((await current.writeFile('a.txt', 'ok')).isOk, isTrue);
      final nestedTooBig = await current.writeBinaryFile(
        'nested/b.txt',
        Uint8List.fromList(List<int>.filled(9, 1)),
      );
      expect(nestedTooBig.isErr, isTrue);
    },
  );

  test(
    'one owner across two run roots and whole-root caps reject before write',
    () async {
      final book = AgentWorkspaceQuotaBook();
      final first = env('run-1', book: book);
      final second = env('run-2', book: book);
      final otherOwner = env('run-3', ownerId: 'other', book: book);
      expect((await first.writeFile('one.txt', '12345678')).isOk, isTrue);
      expect((await second.writeFile('two.txt', '1234')).isOk, isTrue);
      final ownerOver = await second.appendFile('two.txt', 'x');
      expect(ownerOver.isErr, isTrue);
      expect(ownerOver.errorOrNull?.code, FileErrorCode.permissionDenied);
      expect((await second.readTextFile('two.txt')).valueOrNull, '1234');

      expect(
        (await otherOwner.writeFile('three.txt', '12345678')).isOk,
        isTrue,
      );
      final totalOver = await otherOwner.appendFile('three.txt', 'x');
      expect(totalOver.isErr, isTrue);
      expect(totalOver.errorOrNull?.code, FileErrorCode.permissionDenied);
    },
  );

  test(
    'pre-existing real files count, cap leaves reads/deletes available',
    () async {
      final current = env('run');
      File('${directory.path}/run/pre.txt').writeAsStringSync('12345678');
      final tooBig = await current.writeFile('new.txt', 'x');
      expect(tooBig.isErr, isTrue);
      expect((await current.readTextFile('pre.txt')).valueOrNull, '12345678');
      expect((await current.remove('pre.txt')).isOk, isTrue);
      expect((await current.writeFile('new.txt', 'ok')).isOk, isTrue);
    },
  );
}
