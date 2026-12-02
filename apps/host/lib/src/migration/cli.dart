/// `host_migrate` command-line interface (export/import/verify/drill).
///
/// The CLI never accepts a passphrase on the command line. Sources, in order:
/// `--passphrase-file` > `JINGYU_MIGRATION_PASSPHRASE` > interactive stdin
/// (echo disabled by the tool entry point). Secrets are never printed.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'drill_service.dart';
import 'export_service.dart';
import 'import_service.dart';
import 'kek_codec.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';
import 'probe.dart';
import 'verify_service.dart';

typedef LineSink = void Function(String line);
typedef PassphraseReader =
    Future<List<int>?> Function({required String prompt});

/// Environment variable used as the second passphrase source.
const String passphraseEnvironmentVariable = 'JINGYU_MIGRATION_PASSPHRASE';

/// New exports require at least this many UTF-8 passphrase bytes.
const int minimumExportPassphraseBytes = 12;

final String cliUsage = '''
鲸言鲸语宿主迁移/备份工具（JYHOSTPKG1）

用法:
  dart run tool/host_migrate.dart export --data-dir <目录> --out <包文件>
      [--online] [--include-logs] [--passphrase-file <文件>]
  dart run tool/host_migrate.dart import --package <包文件> --data-dir <目录>
      [--force] [--passphrase-file <文件>]
  dart run tool/host_migrate.dart verify --package <包文件> [--passphrase-file <文件>]
  dart run tool/host_migrate.dart drill --package <包文件> --work-dir <目录>
      [--passphrase-file <文件>]
  dart run tool/host_migrate.dart --help

说明:
  export  生成加密迁移包（也是生产备份）。宿主运行时必须加 --online（SQLite
          online backup）；默认要求宿主已停止且 WAL 旁路文件为空。
  import  在目标机恢复数据，并把裸 KEK 重新封装为目标平台的 KEK。
          目标目录非空时必须加 --force，旧目录会改名为
          <目录>.pre-import-<UTC 时间戳>。
  verify  只校验包结构/口令/成员 SHA-256/数据库 integrity_check，不写数据目录。
  drill   解包到 --work-dir 并执行恢复探针（解 wrapped_dek + 读一条消息正文），
          不接触正式数据目录。

口令来源（按优先级）:
  1. --passphrase-file <文件>（读取文件内容，去掉一个行尾换行）
  2. 环境变量 JINGYU_MIGRATION_PASSPHRASE
  3. 终端 stdin 交互输入（不回显）
  口令不会写入 argv、日志或异常信息。

退出码:
  0  成功
  2  参数错误 / 口令错误 / 目标目录非空等可纠正问题
  3  迁移包损坏 / 哈希不符 / 包头被篡改
  4  恢复探针失败（库可解包但旧数据读不出来）
  1  其它本地 I/O 或内部错误
''';

final class MigrationCli {
  MigrationCli({
    required this.writeOut,
    required this.writeErr,
    this.environment = const {},
    this.readPassphraseFromStdin,
    this.kekCodec,
    this.packageKdf = const Pbkdf2PackageKdf(),
  });

  final LineSink writeOut;
  final LineSink writeErr;
  final Map<String, String> environment;
  final PassphraseReader? readPassphraseFromStdin;
  final HostKekCodec? kekCodec;

  /// Injectable only by tests; the operator tool always uses PBKDF2.
  final PackageKdf packageKdf;

  Future<int> run(List<String> arguments) async {
    try {
      return await _dispatch(arguments);
    } on MigrationException catch (error) {
      writeErr('error: code=${error.code} exit=${error.exitCode}');
      writeErr('error: ${error.message}');
      return error.exitCode;
    } on UnsupportedError {
      writeErr('error: code=platform_kek_unavailable exit=1');
      writeErr('error: 当前构建尚不支持平台 KEK 保护');
      return 1;
    } catch (_) {
      writeErr('error: code=internal exit=1');
      writeErr('error: 未预期的内部错误（不输出口令或密钥）');
      return 1;
    }
  }

  Future<int> _dispatch(List<String> arguments) async {
    if (arguments.isEmpty) {
      writeErr(cliUsage);
      return 2;
    }
    if (arguments.length == 1 &&
        (arguments.single == '--help' ||
            arguments.single == '-h' ||
            arguments.single == 'help')) {
      writeOut(cliUsage);
      return 0;
    }
    final command = arguments.first;
    final rest = arguments.sublist(1);
    switch (command) {
      case 'export':
        return _export(rest);
      case 'import':
        return _import(rest);
      case 'verify':
        return _verify(rest);
      case 'drill':
        return _drill(rest);
      default:
        throw MigrationException.usage(
          'unknown_subcommand',
          '未知子命令 "$command"；使用 --help 查看用法',
        );
    }
  }

  Future<int> _export(List<String> arguments) async {
    final options = _parseOptions(
      arguments,
      valueOptions: const {'--data-dir', '--out', '--passphrase-file'},
      flagOptions: const {'--online', '--include-logs'},
      required: const {'--data-dir', '--out'},
    );
    final passphrase = await _resolvePassphrase(options);
    if (passphrase.length < minimumExportPassphraseBytes) {
      throw MigrationException.usage(
        'passphrase_too_weak',
        '导出包口令至少需要 $minimumExportPassphraseBytes 个 UTF-8 字节',
      );
    }
    final result = await exportHostData(
      ExportRequest(
        dataDir: options['--data-dir']!,
        outputPath: options['--out']!,
        passphrase: passphrase,
        kekCodec: _requireKekCodec(),
        online: options.containsKey('--online'),
        includeLogs: options.containsKey('--include-logs'),
        packageKdf: packageKdf,
      ),
    );
    writeOut('export: package=${result.package.packagePath}');
    writeOut('export: package_sha256=${result.package.packageSha256}');
    if (result.package.sidecarPath != null) {
      writeOut('export: sidecar=${result.package.sidecarPath}');
    }
    writeOut(
      'export: members=${result.package.memberCount} '
      'payload_bytes=${result.package.payloadBytes} '
      'media_files=${result.mediaFileCount} log_files=${result.logFileCount}',
    );
    writeOut(
      _databaseLine('export', result.database.tableCounts, {
        'schema_version': result.database.schemaVersion,
        'migrations': result.database.migrationCount,
      }, result.database.integrityCheck),
    );
    writeOut(
      'export: source platform=${result.header.source.platform} '
      'host_version=${result.header.source.hostVersion} '
      'data_dir_name=${result.header.source.dataDirName}',
    );
    writeOut('export: ok');
    return 0;
  }

  Future<int> _import(List<String> arguments) async {
    final options = _parseOptions(
      arguments,
      valueOptions: const {'--package', '--data-dir', '--passphrase-file'},
      flagOptions: const {'--force'},
      required: const {'--package', '--data-dir'},
    );
    final passphrase = await _resolvePassphrase(options);
    final result = await importHostPackage(
      ImportRequest(
        packagePath: options['--package']!,
        dataDir: options['--data-dir']!,
        passphrase: passphrase,
        kekCodec: _requireKekCodec(),
        force: options.containsKey('--force'),
        packageKdf: packageKdf,
      ),
    );
    writeOut('import: target=${result.targetDir}');
    writeOut('import: package_sha256=${result.packageSha256}');
    if (result.preImportDir != null) {
      writeOut('import: previous_data_dir=${result.preImportDir}');
    }
    writeOut(
      'import: members=${result.memberCount} '
      'payload_bytes=${result.payloadBytes} kek=platform_protected',
    );
    writeOut(_probeLine('import', result.probe));
    writeOut('import: ok');
    return 0;
  }

  Future<int> _verify(List<String> arguments) async {
    final options = _parseOptions(
      arguments,
      valueOptions: const {'--package', '--passphrase-file'},
      flagOptions: const {},
      required: const {'--package'},
    );
    final passphrase = await _resolvePassphrase(options);
    final result = await verifyHostPackage(
      VerifyRequest(
        packagePath: options['--package']!,
        passphrase: passphrase,
        packageKdf: packageKdf,
      ),
    );
    writeOut('verify: package=${options['--package']!}');
    writeOut('verify: package_sha256=${result.packageSha256}');
    writeOut(
      'verify: sidecar=${switch (result.sidecarMatched) {
        true => 'ok',
        false => 'mismatch',
        null => 'missing',
      }}',
    );
    writeOut(
      'verify: members=${result.memberCount} '
      'payload_bytes=${result.payloadBytes}',
    );
    writeOut(
      _databaseLine('verify', result.database.tableCounts, {
        'schema_version': result.database.schemaVersion,
        'migrations': result.database.migrationCount,
      }, result.database.integrityCheck),
    );
    writeOut('verify: ok');
    return 0;
  }

  Future<int> _drill(List<String> arguments) async {
    final options = _parseOptions(
      arguments,
      valueOptions: const {'--package', '--work-dir', '--passphrase-file'},
      flagOptions: const {},
      required: const {'--package', '--work-dir'},
    );
    final passphrase = await _resolvePassphrase(options);
    final result = await drillHostPackage(
      DrillRequest(
        packagePath: options['--package']!,
        workDir: options['--work-dir']!,
        passphrase: passphrase,
        packageKdf: packageKdf,
      ),
    );
    writeOut('drill: work_dir=${result.workDir}');
    writeOut('drill: package_sha256=${result.packageSha256}');
    writeOut(
      'drill: members=${result.memberCount} '
      'payload_bytes=${result.payloadBytes}',
    );
    writeOut(_probeLine('drill', result.probe));
    writeOut('drill: ok');
    return 0;
  }

  HostKekCodec _requireKekCodec() {
    final codec = kekCodec;
    if (codec != null) return codec;
    return platformHostKekCodec();
  }

  Future<List<int>> _resolvePassphrase(Map<String, String> options) async {
    final file = options['--passphrase-file'];
    if (file != null) {
      return _readPassphraseFile(file);
    }
    final fromEnvironment = environment[passphraseEnvironmentVariable];
    if (fromEnvironment != null && fromEnvironment.isNotEmpty) {
      return Uint8List.fromList(utf8.encode(fromEnvironment));
    }
    final reader = readPassphraseFromStdin;
    if (reader != null) {
      final value = await reader(prompt: '迁移口令（输入不回显）: ');
      if (value != null && value.isNotEmpty) return value;
    }
    throw MigrationException.usage(
      'passphrase_required',
      '缺少迁移口令：使用 --passphrase-file、环境变量 '
          '$passphraseEnvironmentVariable 或交互输入',
    );
  }

  Future<List<int>> _readPassphraseFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const MigrationException.usage(
        'passphrase_file_missing',
        '口令文件不存在',
      );
    }
    final bytes = await file.readAsBytes();
    var start = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      start = 3;
    }
    var end = bytes.length;
    if (end > start && bytes[end - 1] == 0x0A) {
      end--;
      if (end > start && bytes[end - 1] == 0x0D) end--;
    }
    final passphrase = Uint8List.fromList(bytes.sublist(start, end));
    if (passphrase.isEmpty) {
      throw const MigrationException.usage('passphrase_empty', '口令文件内容为空');
    }
    if (passphrase.length > 1024) {
      passphrase.fillRange(0, passphrase.length, 0);
      throw const MigrationException.usage(
        'passphrase_too_long',
        '口令文件内容过长（上限 1024 字节）',
      );
    }
    return passphrase;
  }
}

Map<String, String> _parseOptions(
  List<String> arguments, {
  required Set<String> valueOptions,
  required Set<String> flagOptions,
  required Set<String> required,
}) {
  final values = <String, String>{};
  for (var index = 0; index < arguments.length; index++) {
    final argument = arguments[index];
    if (!argument.startsWith('--')) {
      throw MigrationException.usage(
        'unexpected_argument',
        '不接受位置参数 "$argument"',
      );
    }
    if (argument == '--passphrase') {
      throw const MigrationException.usage(
        'passphrase_on_argv_forbidden',
        '不接受 --passphrase（口令会出现在进程参数中）；'
            '请改用 --passphrase-file 或环境变量',
      );
    }
    var option = argument;
    String? inlineValue;
    final equals = argument.indexOf('=');
    if (equals > 0) {
      option = argument.substring(0, equals);
      inlineValue = argument.substring(equals + 1);
    }
    if (valueOptions.contains(option)) {
      if (values.containsKey(option)) {
        throw MigrationException.usage('duplicate_option', '选项重复: $option');
      }
      final value =
          inlineValue ??
          (index + 1 < arguments.length ? arguments[++index] : null);
      if (value == null || value.isEmpty || value.startsWith('--')) {
        throw MigrationException.usage(
          'option_value_missing',
          '选项缺少值: $option',
        );
      }
      values[option] = value;
      continue;
    }
    if (flagOptions.contains(option)) {
      if (inlineValue != null) {
        throw MigrationException.usage(
          'option_value_unexpected',
          '选项不接受值: $option',
        );
      }
      values[option] = '';
      continue;
    }
    throw MigrationException.usage('unknown_option', '未知选项: $option');
  }
  for (final option in required) {
    if (!values.containsKey(option)) {
      throw MigrationException.usage(
        'missing_option',
        '缺少必需选项: $option（使用 --help 查看用法）',
      );
    }
  }
  return values;
}

String _databaseLine(
  String command,
  Map<String, int> counts,
  Map<String, int> extra,
  String integrity,
) {
  final parts = <String>[
    'integrity=$integrity',
    for (final entry in extra.entries) '${entry.key}=${entry.value}',
    'account=${counts['account'] ?? 0}',
    'device=${counts['device'] ?? 0}',
    'messages=${counts['messages'] ?? 0}',
    'attachments=${counts['attachments'] ?? 0}',
    'key_store=${counts['key_store'] ?? 0}',
  ];
  return '$command: database ${parts.join(' ')}';
}

String _probeLine(String command, ProbeResult probe) {
  return '$command: probe integrity=${probe.integrityCheck} '
      'key_store=${probe.keyStoreUnwrapped ? 'ok' : 'failed'} '
      'message_body=${probe.messageBodyDecrypted ? 'ok' : 'skipped'} '
      'account=${probe.accountCount} device=${probe.deviceCount} '
      'messages=${probe.messageCount} attachments=${probe.attachmentCount} '
      'schema_version=${probe.schemaVersion} migrations=${probe.migrationCount}'
      '${probe.probedMessageId == null ? '' : ' probed_message_id=${probe.probedMessageId}'}';
}
