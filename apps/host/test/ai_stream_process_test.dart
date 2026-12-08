import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/security/process_http.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  setUp(
    () async => temp = await Directory.systemTemp.createTemp('ai-stream-http-'),
  );
  tearDown(() async => await temp.delete(recursive: true));

  Future<String> script(String source) async {
    final file = File('${temp.path}/worker.dart');
    await file.writeAsString(source);
    return file.path;
  }

  ProcessHttpTransport transport(
    String path, {
    Duration timeout = const Duration(seconds: 15),
    int maxResponseBytes = 1024,
    bool autoUncompress = false,
  }) => ProcessHttpTransport(
    executable: Platform.resolvedExecutable,
    workerPath: path,
    timeout: timeout,
    maxResponseBytes: maxResponseBytes,
    autoUncompress: autoUncompress,
  );

  void safeFailure(Result<Object?> result) {
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.details, isEmpty);
    expect('${result.failureOrNull}', isNot(contains('secret-token')));
    expect('${result.failureOrNull}', isNot(contains('private-body')));
  }

  test('relays head first and body frames incrementally', () async {
    final path = await script(r'''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final request = jsonDecode(await stdin.transform(utf8.decoder).transform(const LineSplitter()).first) as Map;
  final safe = request.keys.toSet().difference({'method','url','headers','body','timeout','maxResponseBytes'}).isEmpty &&
    request.length == 6 && request['method'] == 'POST' &&
    request['headers']['Authorization'] == 'Bearer secret-token' &&
    utf8.decode(base64Decode(request['body'])) == 'private-body' &&
    args.toSet().difference({'--stream','--decode-gzip'}).isEmpty &&
    !Platform.environment.values.any((v) => v.contains('secret-token'));
  stdout.writeln(jsonEncode({'t':'head','statusCode':safe ? 200 : 400,'headers':{'content-type':['text/event-stream']}}));
  stdout.writeln(jsonEncode({'t':'data','b':base64Encode(utf8.encode('first '))}));
  await stdout.flush();
  await Future<void>.delayed(const Duration(milliseconds: 400));
  stdout.writeln(jsonEncode({'t':'data','b':base64Encode(utf8.encode('second'))}));
  stdout.writeln(jsonEncode({'t':'end'}));
}
''');
    final result = await transport(path).streamRequest(
      'POST',
      Uri.parse('https://api.example/path'),
      headers: {'Authorization': 'Bearer secret-token'},
      body: utf8.encode('private-body'),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final response = result.value;
    expect(response.statusCode, 200);
    expect(response.headers['content-type'], ['text/event-stream']);
    final chunks = <String>[];
    final watch = Stopwatch()..start();
    Duration? firstAt;
    await for (final chunk in response.body) {
      chunks.add(utf8.decode(chunk));
      firstAt ??= watch.elapsed;
    }
    expect(chunks, ['first ', 'second']);
    // The head and the first frame were usable long before the stream ended.
    expect(watch.elapsed - (firstAt ?? Duration.zero), greaterThan(const Duration(milliseconds: 200)));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a failure frame before the head maps to a safe failure', () async {
    for (final (code, expected) in [
      ('forbidden', FailureCode.forbidden),
      ('unavailable', FailureCode.unavailable),
    ]) {
      final path = await script(
        "import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); stdout.writeln('{\"t\":\"fail\",\"code\":\"$code\"}'); }",
      );
      final result = await transport(path).streamRequest(
        'GET',
        Uri.parse('https://api.example'),
      );
      safeFailure(result);
      expect(result.failureOrNull!.code, expected);
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('malformed or oversized frames fail closed without secrets', () async {
    for (final output in <String>[
      "stdout.writeln('secret-token');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{},\"extra\":1}');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{}}'); stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{}}');",
      "stdout.writeln('{\"t\":\"data\",\"b\":\"AAEC\"}');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{}}'); stdout.writeln('{\"t\":\"data\",\"b\":\"not-base64\"}');",
      "stdout.writeln('{\"t\":\"unknown\"}');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":99,\"headers\":{}}');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{\"x\":\"y\"}}');",
      "stdout.writeln('{\"t\":\"head\",\"statusCode\":200,\"headers\":{}}'); stdout.writeln('{\"t\":\"data\",\"b\":\"${'A' * 400}\"}');",
      "stdout.write('x' * 600000);",
    ]) {
      final path = await script(
        "import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); stderr.writeln('secret-token'); $output }",
      );
      final result = await transport(
        path,
        maxResponseBytes: 8,
      ).streamRequest('GET', Uri.parse('https://api.example'));
      if (result.isErr) {
        safeFailure(result);
        continue;
      }
      // A head that was already delivered must fail the body instead.
      final failure = await result.value.body
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
          .then<Object?>((_) => null, onError: (Object _) => 'failed');
      expect(failure, 'failed', reason: output);
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('an oversized relayed body fails and reaps the child', () async {
    final path = await script('''
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  await stdin.drain<void>();
  await File(${jsonEncode('${temp.path}/pid')}).writeAsString('\$pid');
  stdout.writeln(jsonEncode({'t':'head','statusCode':200,'headers':{}}));
  for (var i = 0; i < 20; i++) {
    stdout.writeln(jsonEncode({'t':'data','b':base64Encode(utf8.encode('0123456789'))}));
    await stdout.flush();
  }
  await Future<void>.delayed(const Duration(seconds: 30));
}
''');
    final result = await transport(path, maxResponseBytes: 16).streamRequest(
      'GET',
      Uri.parse('https://api.example'),
    );
    expect(result.isOk, isTrue);
    var bytes = 0;
    await expectLater(
      result.value.body.forEach((chunk) => bytes += chunk.length),
      throwsA(isA<Object>()),
    );
    expect(bytes, lessThanOrEqualTo(16));
    final pid = int.parse(await File('${temp.path}/pid').readAsString());
    expect(
      Process.killPid(pid, ProcessSignal.sigkill),
      isFalse,
      reason: 'the child must be reaped before the slot is released',
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a deadline after the head errors the body and kills the child', () async {
    final path = await script('''
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  await stdin.drain<void>();
  await File(${jsonEncode('${temp.path}/pid')}).writeAsString('\$pid');
  stdout.writeln(jsonEncode({'t':'head','statusCode':200,'headers':{}}));
  stdout.writeln(jsonEncode({'t':'data','b':base64Encode(utf8.encode('partial'))}));
  await stdout.flush();
  await Future<void>.delayed(const Duration(seconds: 30));
}
''');
    final result = await transport(
      path,
      timeout: const Duration(seconds: 3),
    ).streamRequest('GET', Uri.parse('https://api.example'));
    expect(result.isOk, isTrue);
    final seen = <String>[];
    await expectLater(
      result.value.body.forEach((chunk) => seen.add(utf8.decode(chunk))),
      throwsA(isA<Object>()),
    );
    expect(seen, ['partial']);
    final pid = int.parse(await File('${temp.path}/pid').readAsString());
    expect(Process.killPid(pid, ProcessSignal.sigkill), isFalse);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('cancelling the body stream kills the child', () async {
    final path = await script('''
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  await stdin.drain<void>();
  await File(${jsonEncode('${temp.path}/pid')}).writeAsString('\$pid');
  stdout.writeln(jsonEncode({'t':'head','statusCode':200,'headers':{}}));
  stdout.writeln(jsonEncode({'t':'data','b':base64Encode(utf8.encode('first'))}));
  await stdout.flush();
  await Future<void>.delayed(const Duration(seconds: 30));
}
''');
    final result = await transport(path).streamRequest(
      'GET',
      Uri.parse('https://api.example'),
    );
    expect(result.isOk, isTrue);
    final subscription = result.value.body.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // Cancelling awaits the child's actual exit before the slot is released.
    await subscription.cancel();
    final pid = int.parse(await File('${temp.path}/pid').readAsString());
    expect(Process.killPid(pid, ProcessSignal.sigkill), isFalse);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a child that dies without an end frame fails the body', () async {
    final path = await script(
      "import 'dart:convert'; import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); stdout.writeln(jsonEncode({'t':'head','statusCode':200,'headers':{}})); await stdout.flush(); exit(1); }",
    );
    final result = await transport(path).streamRequest(
      'GET',
      Uri.parse('https://api.example'),
    );
    expect(result.isOk, isTrue);
    await expectLater(
      result.value.body.drain<void>(),
      throwsA(isA<Object>()),
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a deadline before the head returns a safe failure', () async {
    final path = await script(
      "import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); await Future<void>.delayed(const Duration(seconds: 30)); }",
    );
    final result = await transport(
      path,
      timeout: const Duration(milliseconds: 800),
    ).streamRequest('GET', Uri.parse('https://api.example'));
    safeFailure(result);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('streaming and buffered capacity stays bounded and reusable', () async {
    final stalled = await script(
      "import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); await Future<void>.delayed(const Duration(seconds: 30)); }",
    );
    final client = transport(stalled, timeout: const Duration(seconds: 2));
    final running = List.generate(
      4,
      (_) => client.streamRequest('GET', Uri.parse('https://api.example')),
    );
    final watch = Stopwatch()..start();
    safeFailure(
      await client.streamRequest('GET', Uri.parse('https://api.example')),
    );
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 800)));
    for (final result in await Future.wait(running)) {
      safeFailure(result);
    }
    final good = await script(
      "import 'dart:convert'; import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); stdout.writeln(jsonEncode({'t':'head','statusCode':200,'headers':{}})); stdout.writeln(jsonEncode({'t':'end'})); }",
    );
    final reused = await transport(good).streamRequest(
      'GET',
      Uri.parse('https://api.example'),
    );
    expect(reused.isOk, isTrue);
    final relayed = await reused.value.body
        .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
    expect(relayed, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a worker that answers with the buffered envelope still relays', () async {
    final completion = jsonEncode({
      'choices': [
        {
          'message': {'role': 'assistant', 'content': 'ordinary'},
        },
      ],
      'usage': {'prompt_tokens': 7, 'completion_tokens': 3, 'total_tokens': 10},
    });
    final path = await script('''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final request = jsonDecode(await utf8.decoder.bind(stdin).join()) as Map;
  if (request['method'] != 'POST' || !args.contains('--stream')) {
    exitCode = 1;
    return;
  }
  stdout.writeln(jsonEncode({
    'ok': true,
    'statusCode': 200,
    'headers': {'content-type': ['application/json']},
    'body': base64Encode(utf8.encode(${jsonEncode(completion)})),
  }));
}
''');
    final result = await transport(path).streamRequest(
      'POST',
      Uri.parse('https://api.example/v1/chat/completions'),
      body: utf8.encode('{"stream":true}'),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.statusCode, 200);
    expect(result.value.headers['content-type'], ['application/json']);
    expect(utf8.decode(await result.value.body.first), completion);

    for (final (envelope, code) in [
      ('{"ok":false,"code":"unavailable"}', FailureCode.unavailable),
      ('{"ok":false,"code":"forbidden"}', FailureCode.forbidden),
      (
        '{"ok":true,"statusCode":200,"headers":{},"body":"not-base64"}',
        FailureCode.unavailable,
      ),
      (
        '{"ok":true,"statusCode":99,"headers":{},"body":""}',
        FailureCode.unavailable,
      ),
      (
        '{"ok":true,"statusCode":200,"headers":{},"extra":"x"}',
        FailureCode.unavailable,
      ),
    ]) {
      final failing = await script(
        "import 'dart:io'; Future<void> main() async { await stdin.drain<void>(); stdout.writeln('$envelope'); }",
      );
      final rejected = await transport(failing).streamRequest(
        'GET',
        Uri.parse('https://api.example'),
      );
      safeFailure(rejected);
      expect(rejected.failureOrNull!.code, code, reason: envelope);
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('the packaged worker streams only under trusted flags', () async {
    final worker = File('bin/http_worker.dart').absolute.path;
    for (final (arguments, expected) in [
      (<String>['--stream'], {'t': 'fail', 'code': 'forbidden'}),
      (
        <String>['--stream', '--decode-gzip'],
        {'t': 'fail', 'code': 'forbidden'},
      ),
      (<String>['--stream', '--unknown'], {'t': 'fail', 'code': 'unavailable'}),
      (<String>['--stream', '--stream'], {'t': 'fail', 'code': 'unavailable'}),
      (<String>['--unknown'], {'ok': false, 'code': 'unavailable'}),
    ]) {
      final child = await Process.start(Platform.resolvedExecutable, [
        worker,
        ...arguments,
      ]);
      try {
        final stdout = utf8.decoder.bind(child.stdout).join();
        final stderr = utf8.decoder.bind(child.stderr).join();
        child.stdin.writeln(
          jsonEncode({
            'method': 'GET',
            'url': 'http://127.0.0.1',
            'headers': {},
            'body': null,
            'timeout': 1000000,
            'maxResponseBytes': 1024,
          }),
        );
        await child.stdin.close();
        expect(await child.exitCode.timeout(const Duration(seconds: 30)), 0);
        expect(await stderr, isEmpty);
        expect(jsonDecode(await stdout), expected, reason: 'argv: $arguments');
      } finally {
        child.kill();
      }
    }
  }, timeout: const Timeout(Duration(seconds: 120)));
}
