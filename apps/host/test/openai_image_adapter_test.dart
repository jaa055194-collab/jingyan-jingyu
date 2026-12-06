import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/openai_image_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:test/test.dart';

const _secret = 'sk-image-private-key';
const _prompt = 'draw a private lighthouse';
const _upstreamPrivate = 'upstream-private-image-details';
const _pngBytes = <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  1,
  2,
  3,
  4,
];
const _jpegBytes = <int>[
  0xff,
  0xd8,
  0xff,
  0xe0,
  0x00,
  0x10,
  0x4a,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
  0xff,
  0xd9,
];

Map<String, Object?> _imageItem({
  List<int> bytes = _pngBytes,
  String? b64,
  String? mime,
  String? mimeType,
}) => <String, Object?>{
  'b64_json': b64 ?? base64Encode(bytes),
  'mime': ?mime,
  'mime_type': ?mimeType,
};

GuardedResponse _response(Object? payload, {int status = 200}) =>
    GuardedResponse(
      statusCode: status,
      headers: const {},
      body: utf8.encode(jsonEncode(payload)),
    );

GuardedResponse _imageResponse({List<Object?>? data}) => _response({
  'id': _upstreamPrivate,
  'created': 123,
  'data': data ?? [_imageItem()],
});

final class _Requests {
  int count = 0;
  String? method;
  Uri? uri;
  Map<String, String>? headers;
  Object? body;
  late Future<Result<GuardedResponse>> Function() reply;

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    count++;
    this.method = method;
    this.uri = uri;
    this.headers = headers;
    this.body = body == null ? null : jsonDecode(utf8.decode(body));
    return reply();
  }
}

void main() {
  late _Requests requests;
  late OpenAiCompatibleImageAdapter adapter;

  setUp(() {
    requests = _Requests()..reply = (() async => Ok(_imageResponse()));
    adapter = OpenAiCompatibleImageAdapter.withRequest(requests.request);
  });

  Future<Result<GeneratedImage>> generate({
    String base = 'https://api.example/v1/',
    String apiKey = _secret,
    String model = 'image-model',
    String prompt = _prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
    Duration? timeout,
  }) => adapter.generate(
    baseUrl: Uri.parse(base),
    apiKey: apiKey,
    model: model,
    prompt: prompt,
    negativePrompt: negativePrompt,
    style: style,
    aspectRatio: aspectRatio,
    seed: seed,
    timeout: timeout,
  );

  void expectSafeFailure(Result<GeneratedImage> result, FailureCode code) {
    expect(result.isErr, isTrue);
    final failure = result.failureOrNull!;
    expect(failure.code, code);
    expect(failure.details, isEmpty);
    final exposed = '$result $failure ${failure.message} ${failure.details}';
    expect(exposed, isNot(contains(_secret)));
    expect(exposed, isNot(contains(_prompt)));
    expect(exposed, isNot(contains(_upstreamPrivate)));
  }

  test('GeneratedImage defensively copies and freezes bytes', () {
    final source = List<int>.of(_pngBytes);
    final image = GeneratedImage(mime: 'image/png', bytes: source);
    source[0] = 0;

    expect(image.mime, 'image/png');
    expect(image.bytes, orderedEquals(_pngBytes));
    expect(() => image.bytes[0] = 0, throwsUnsupportedError);
  });

  test('posts the required payload and returns default PNG bytes', () async {
    final result = await generate(base: 'https://api.example/custom/v1///');

    expect(requests.count, 1);
    expect(requests.method, 'POST');
    expect(
      requests.uri.toString(),
      'https://api.example/custom/v1/images/generations',
    );
    expect(requests.headers, {
      'content-type': 'application/json',
      'authorization': 'Bearer $_secret',
    });
    expect(requests.body, {
      'model': 'image-model',
      'prompt': _prompt,
      'n': 1,
      'response_format': 'b64_json',
    });
    expect(result.isOk, isTrue);
    expect(result.value.mime, 'image/png');
    expect(result.value.bytes, orderedEquals(_pngBytes));
    expect(() => result.value.bytes.add(5), throwsUnsupportedError);
    expect('$result', isNot(contains(_upstreamPrivate)));
    expect('$result', isNot(contains(base64Encode(_pngBytes))));
  });

  test('sends all optional fields with the selected aspect size', () async {
    final result = await generate(
      negativePrompt: 'text, watermark',
      style: 'watercolor',
      aspectRatio: '16:9',
      seed: 42,
    );

    expect(result.isOk, isTrue);
    expect(requests.body, {
      'model': 'image-model',
      'prompt': _prompt,
      'n': 1,
      'response_format': 'b64_json',
      'negative_prompt': 'text, watermark',
      'style': 'watercolor',
      'seed': 42,
      'size': '1536x864',
    });
  });

  test('maps every allowed aspect ratio to an exact size', () async {
    const sizes = <String, String>{
      '1:1': '1024x1024',
      '16:9': '1536x864',
      '9:16': '864x1536',
      '4:3': '1152x864',
      '3:4': '864x1152',
    };

    for (final entry in sizes.entries) {
      expect((await generate(aspectRatio: entry.key)).isOk, isTrue);
      final payload = requests.body! as Map<String, dynamic>;
      expect(payload['size'], entry.value, reason: entry.key);
    }
    expect(requests.count, sizes.length);
  });

  test('accepts JPEG magic only with agreeing JPEG metadata', () async {
    const metadata = <Map<String, String>>[
      {'mime': 'image/jpeg'},
      {'mime_type': 'image/jpeg'},
      {'mime': 'image/jpeg', 'mime_type': 'image/jpeg'},
    ];

    for (final itemMetadata in metadata) {
      requests.reply = () async => Ok(
        _imageResponse(
          data: [
            _imageItem(
              bytes: _jpegBytes,
              mime: itemMetadata['mime'],
              mimeType: itemMetadata['mime_type'],
            ),
          ],
        ),
      );
      final result = await generate();
      expect(result.isOk, isTrue);
      expect(result.value.mime, 'image/jpeg');
      expect(result.value.bytes, orderedEquals(_jpegBytes));
    }
  });

  test('accepts every inclusive valid input boundary', () async {
    final result = await generate(
      prompt: 'p' * 4000,
      negativePrompt: 'n' * 4000,
      style: 's' * 100,
      aspectRatio: '1:1',
      seed: 2147483647,
      timeout: const Duration(seconds: 1),
    );

    expect(result.isOk, isTrue);
    expect(requests.count, 1);
  });

  test('rejects invalid connection, credential, and model inputs', () async {
    for (final base in <String>[
      'file:///v1',
      'ftp://api.example/v1',
      'https:///v1',
      'https://$_secret@api.example/v1',
      'https://api.example/v1?key=$_secret',
      'https://api.example/v1#fragment',
    ]) {
      expectSafeFailure(
        await generate(base: base),
        FailureCode.invalidArgument,
      );
    }
    for (final key in <String>['', ' ', 'bad key', 'bad\r\nkey']) {
      expectSafeFailure(
        await generate(apiKey: key),
        FailureCode.invalidArgument,
      );
    }
    for (final model in <String>['', '  ', ' model', 'model ', 'bad\nmodel']) {
      expectSafeFailure(
        await generate(model: model),
        FailureCode.invalidArgument,
      );
    }
    expect(requests.count, 0);
  });

  test('rejects invalid image inputs without making a request', () async {
    for (final prompt in <String>['', ' \n\t ', 'p' * 4001]) {
      expectSafeFailure(
        await generate(prompt: prompt),
        FailureCode.invalidArgument,
      );
    }
    expectSafeFailure(
      await generate(negativePrompt: 'n' * 4001),
      FailureCode.invalidArgument,
    );
    expectSafeFailure(
      await generate(style: 's' * 101),
      FailureCode.invalidArgument,
    );
    for (final ratio in <String>['', '2:1', '1 : 1', '16/9']) {
      expectSafeFailure(
        await generate(aspectRatio: ratio),
        FailureCode.invalidArgument,
      );
    }
    for (final seed in <int>[-1, 2147483648]) {
      expectSafeFailure(
        await generate(seed: seed),
        FailureCode.invalidArgument,
      );
    }
    for (final timeout in <Duration>[
      Duration.zero,
      const Duration(milliseconds: -1),
    ]) {
      expectSafeFailure(
        await generate(timeout: timeout),
        FailureCode.invalidArgument,
      );
    }
    expect(requests.count, 0);
  });

  test('rejects malformed JSON and image envelopes', () async {
    final rawBodies = <List<int>>[
      utf8.encode('{not json: $_secret $_prompt'),
      const [0xff, 0xfe],
    ];
    for (final body in rawBodies) {
      requests.reply = () async =>
          Ok(GuardedResponse(statusCode: 200, headers: const {}, body: body));
      final before = requests.count;
      expectSafeFailure(await generate(), FailureCode.modelUnavailable);
      expect(requests.count, before + 1);
    }

    final payloads = <Object?>[
      null,
      'text',
      [],
      {},
      {'data': null},
      {'data': {}},
      {'data': <Object?>[]},
      {
        'data': [_imageItem(), _imageItem()],
      },
      {
        'data': [null],
      },
      {
        'data': [<Object?>[]],
      },
      {
        'data': [<String, Object?>{}],
      },
      {
        'data': [
          {'b64_json': null},
        ],
      },
      {
        'data': [
          {'b64_json': 123},
        ],
      },
      {
        'data': [_imageItem(b64: '')],
      },
      {
        'data': [_imageItem(b64: 'not valid base64!')],
      },
      {
        'data': [
          _imageItem(bytes: const [1, 2, 3, 4]),
        ],
      },
    ];
    for (final payload in payloads) {
      requests.reply = () async => Ok(_response(payload));
      final before = requests.count;
      expectSafeFailure(await generate(), FailureCode.modelUnavailable);
      expect(requests.count, before + 1);
    }
  });

  test('rejects decoded images larger than eight MiB', () async {
    const maxBytes = 8 * 1024 * 1024;
    final oversized = <int>[
      ..._pngBytes,
      ...List<int>.filled(maxBytes + 1 - _pngBytes.length, 0),
    ];
    requests.reply = () async =>
        Ok(_imageResponse(data: [_imageItem(bytes: oversized)]));

    final before = requests.count;
    expectSafeFailure(await generate(), FailureCode.modelUnavailable);
    expect(requests.count, before + 1);
  });

  test('rejects unsupported formats and MIME disagreement', () async {
    final payloads = <Map<String, Object?>>[
      {
        'data': [_imageItem(mime: 'image/jpeg')],
      },
      {
        'data': [_imageItem(mimeType: 'image/jpeg')],
      },
      {
        'data': [_imageItem(bytes: _jpegBytes)],
      },
      {
        'data': [_imageItem(bytes: _jpegBytes, mime: 'image/jpg')],
      },
      {
        'data': [_imageItem(mime: 'image/png', mimeType: 'image/jpeg')],
      },
      {
        'data': [_imageItem(mime: 'IMAGE/PNG')],
      },
      {
        'data': [
          <String, Object?>{..._imageItem(), 'mime': 7},
        ],
      },
      {
        'data': [
          _imageItem(
            bytes: const [
              0x52,
              0x49,
              0x46,
              0x46,
              0,
              0,
              0,
              0,
              0x57,
              0x45,
              0x42,
              0x50,
            ],
            mime: 'image/webp',
          ),
        ],
      },
    ];

    for (final payload in payloads) {
      requests.reply = () async => Ok(_response(payload));
      final before = requests.count;
      expectSafeFailure(await generate(), FailureCode.modelUnavailable);
      expect(requests.count, before + 1);
    }
  });

  test('maps HTTP statuses safely and never retries', () async {
    for (final status in <int>[401, 403, 429, 400, 500, 503, 302, 201]) {
      requests.reply = () async => Ok(
        _response({
          'error': '$_secret $_prompt $_upstreamPrivate',
        }, status: status),
      );
      final before = requests.count;
      expectSafeFailure(
        await generate(),
        status == 401 || status == 403
            ? FailureCode.forbidden
            : status == 429
            ? FailureCode.rateLimited
            : FailureCode.modelUnavailable,
      );
      expect(requests.count, before + 1);
    }
  });

  test('sanitizes transport failures and exceptions without retry', () async {
    for (final code in <FailureCode>[
      FailureCode.forbidden,
      FailureCode.unavailable,
      FailureCode.rateLimited,
    ]) {
      requests.reply = () async => err(
        code,
        '$_secret $_prompt $_upstreamPrivate',
        {'raw': _upstreamPrivate},
      );
      final before = requests.count;
      expectSafeFailure(
        await generate(),
        code == FailureCode.forbidden
            ? FailureCode.forbidden
            : FailureCode.modelUnavailable,
      );
      expect(requests.count, before + 1);
    }
    for (final error in <Object>[
      TimeoutException('$_secret $_prompt $_upstreamPrivate'),
      StateError('$_secret $_prompt $_upstreamPrivate'),
    ]) {
      requests.reply = () async => throw error;
      final before = requests.count;
      expectSafeFailure(await generate(), FailureCode.modelUnavailable);
      expect(requests.count, before + 1);
    }
  });

  test('a request timeout becomes a safe modelUnavailable failure', () async {
    final never = Completer<Result<GuardedResponse>>();
    requests.reply = () => never.future;

    final before = requests.count;
    expectSafeFailure(
      await generate(timeout: const Duration(milliseconds: 10)),
      FailureCode.modelUnavailable,
    );
    expect(requests.count, before + 1);
  });

  test('production constructor retains guarded URL restrictions', () async {
    final guarded = OpenAiCompatibleImageAdapter(GuardedHttpTransport());
    final result = await guarded.generate(
      baseUrl: Uri.parse('https://localhost/v1'),
      apiKey: _secret,
      model: 'image-model',
      prompt: _prompt,
    );

    expectSafeFailure(result, FailureCode.forbidden);
  });
}
