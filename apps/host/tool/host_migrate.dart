/// Host backup / data-key migration operator tool.
///
/// See `docs/testing/host-migration-tool.md` for the package format, operator
/// workflows, exit codes and limitations.
library;

import 'dart:io';

import 'package:jingyu_host/src/migration/cli.dart';
import 'package:jingyu_host/src/migration/interactive_passphrase.dart';

Future<void> main(List<String> arguments) async {
  final cli = MigrationCli(
    writeOut: (line) => stdout.writeln(line),
    writeErr: (line) => stderr.writeln(line),
    environment: Platform.environment,
    readPassphraseFromStdin: readInteractivePassphrase,
  );
  final code = await cli.run(arguments);
  await stdout.flush();
  await stderr.flush();
  exitCode = code;
}
