import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Safe failures from a direct ASR/TTS provider. Details never contain the
/// endpoint, credential, audio, transcript or provider response body.
enum DirectVoiceFailure {
  invalidInput,
  unavailable,
  timeout,
  rejected,
  invalidResponse,
  closed,
}

class DirectVoiceException implements Exception {
  const DirectVoiceException(this.kind);

  final DirectVoiceFailure kind;

  @override
  String toString() => 'DirectVoiceException(${kind.name})';
}

/// Explicit ASR provider configuration. No model or credential is inferred
/// from the chat provider or from an ambient host session.
class DirectAsrConfig {
  factory DirectAsrConfig({
    required String endpoint,
    required String model,
    required String apiKey,
  }) {
    _validateEndpoint(endpoint);
    _validateText(model, 'ASR model');
    _validateKey(apiKey, endpoint);
    return DirectAsrConfig._(endpoint: endpoint, model: model, apiKey: apiKey);
  }

  const DirectAsrConfig._({
    required this.endpoint,
    required this.model,
    required this.apiKey,
  });

  final String endpoint;
  final String model;
  final String apiKey;
}

/// Explicit TTS provider configuration, including the one fixed voice and the
/// wire/audio formats. The caller must deliberately choose every value.
class DirectTtsConfig {
  factory DirectTtsConfig({
    required String endpoint,
    required String model,
    required String apiKey,
    required String voice,
    required String responseFormat,
    required String mime,
  }) {
    _validateEndpoint(endpoint);
    _validateText(model, 'TTS model');
    _validateText(voice, 'fixed voice');
    _validateText(responseFormat, 'response format', maxLength: 32);
    _validateText(mime, 'audio MIME', maxLength: 128);
    if (!mime.contains('/')) {
      throw ArgumentError('audio MIME is invalid');
    }
    _validateKey(apiKey, endpoint);
    return DirectTtsConfig._(
      endpoint: endpoint,
      model: model,
      apiKey: apiKey,
      voice: voice,
      responseFormat: responseFormat,
      mime: mime,
    );
  }

  const DirectTtsConfig._({
    required this.endpoint,
    required this.model,
    required this.apiKey,
    required this.voice,
    required this.responseFormat,
    required this.mime,
  });

  final String endpoint;
  final String model;
  final String apiKey;
  final String voice;
  final String responseFormat;
  final String mime;
}

class DirectVoiceRequest {
  const DirectVoiceRequest({
    required this.uri,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final Map<String, String> headers;
  final Uint8List body;
}

class DirectVoiceResponse {
  const DirectVoiceResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List body;
}

/// Narrow injectable HTTP boundary. Production uses a fresh direct HttpClient
/// per request; tests use an in-memory fake and never open a socket.
abstract interface class DirectVoiceTransport {
  Future<DirectVoiceResponse> send(DirectVoiceRequest request);
  Future<void> close();
}

abstract interface class DirectSpeechToText {
  Future<String> transcribe(Uint8List bytes, {required String mime});
  Future<void> close();
}

abstract interface class DirectTextToSpeech {
  Future<DirectVoiceSpeech> synthesize(String text);
  Future<void> close();
}

class DirectVoiceSpeech {
  const DirectVoiceSpeech({required this.bytes, required this.mime});

  final Uint8List bytes;
  final String mime;
}

/// OpenAI-compatible multipart ASR and JSON TTS over explicitly configured
/// direct HTTPS endpoints. No HostConnection, host URL/token, ambient proxy,
/// redirect, retry, fallback model, or audio playback is used here.
class DirectVoiceApi implements DirectSpeechToText, DirectTextToSpeech {
  DirectVoiceApi({
    required this.asr,
    required this.tts,
    DirectVoiceTransport? transport,
    this.timeout = const Duration(seconds: 30),
  }) : _transport = transport ?? _HttpDirectVoiceTransport() {
    if (timeout <= Duration.zero) {
      throw ArgumentError('timeout must be positive');
    }
  }

  static const _maxJsonBytes = 1024 * 1024;
  static const _closed = DirectVoiceException(DirectVoiceFailure.closed);
  static const _invalidInput = DirectVoiceException(
    DirectVoiceFailure.invalidInput,
  );
  static const _invalidResponse = DirectVoiceException(
    DirectVoiceFailure.invalidResponse,
  );
  static const _rejected = DirectVoiceException(DirectVoiceFailure.rejected);
  static const _timeout = DirectVoiceException(DirectVoiceFailure.timeout);
  static const _unavailable = DirectVoiceException(
    DirectVoiceFailure.unavailable,
  );

  final DirectAsrConfig asr;
  final DirectTtsConfig tts;
  final Duration timeout;
  final DirectVoiceTransport _transport;
  final _closeSignal = Completer<void>();
  bool _isClosed = false;

  @override
  Future<String> transcribe(Uint8List bytes, {required String mime}) async {
    if (_isClosed) throw _closed;
    if (bytes.isEmpty ||
        bytes.length > maxVoiceUtteranceBytes ||
        !voiceUtteranceMimeTypes.contains(mime) ||
        ((mime == 'audio/wav' || mime == 'audio/x-wav') &&
            !_looksLikeWav(bytes))) {
      throw _invalidInput;
    }
    final endpoint = Uri.parse(asr.endpoint);
    final boundary = _newBoundary();
    final body = BytesBuilder(copy: false);
    void addText(String value) => body.add(ascii.encode(value));
    addText(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="model"\r\n\r\n'
      '${asr.model}\r\n',
    );
    addText(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; '
      'filename="utterance.wav"\r\n'
      'Content-Type: $mime\r\n\r\n',
    );
    body.add(bytes);
    addText('\r\n--$boundary--\r\n');
    final response = await _send(
      DirectVoiceRequest(
        uri: endpoint,
        headers: {
          'authorization': 'Bearer ${asr.apiKey}',
          'accept': 'application/json',
          'accept-encoding': 'identity',
          'content-type': 'multipart/form-data; boundary=$boundary',
        },
        body: Uint8List.fromList(body.takeBytes()),
      ),
    );
    if (response.body.isEmpty || response.body.length > _maxJsonBytes) {
      throw _invalidResponse;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.body));
    } on Object {
      throw _invalidResponse;
    }
    final text = decoded is Map<String, Object?> ? decoded['text'] : null;
    if (text is! String ||
        text.trim().isEmpty ||
        text.length > maxVoiceTranscriptChars ||
        text.contains(asr.apiKey)) {
      throw _invalidResponse;
    }
    return text.trim();
  }

  @override
  Future<DirectVoiceSpeech> synthesize(String text) async {
    if (_isClosed) throw _closed;
    if (text.trim().isEmpty ||
        text.length > maxVoiceTranscriptChars ||
        text.contains(tts.apiKey)) {
      throw _invalidInput;
    }
    final body = utf8.encode(
      jsonEncode({
        'model': tts.model,
        'voice': tts.voice,
        'input': text,
        'response_format': tts.responseFormat,
      }),
    );
    if (body.length > _maxJsonBytes) throw _invalidInput;
    final response = await _send(
      DirectVoiceRequest(
        uri: Uri.parse(tts.endpoint),
        headers: {
          'authorization': 'Bearer ${tts.apiKey}',
          'accept': tts.mime,
          'accept-encoding': 'identity',
          'content-type': 'application/json',
        },
        body: Uint8List.fromList(body),
      ),
    );
    final contentType = response.headers['content-type']
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    if (response.body.isEmpty ||
        response.body.length > maxVoiceUtteranceBytes ||
        contentType != tts.mime.toLowerCase()) {
      throw _invalidResponse;
    }
    return DirectVoiceSpeech(bytes: response.body, mime: tts.mime);
  }

  Future<DirectVoiceResponse> _send(DirectVoiceRequest request) async {
    if (_isClosed) throw _closed;
    try {
      final response = await Future.any<DirectVoiceResponse>([
        _transport.send(request),
        _closeSignal.future.then((_) => throw _closed),
      ]).timeout(timeout, onTimeout: () => throw _timeout);
      if (_isClosed) throw _closed;
      if (response.statusCode != HttpStatus.ok) throw _rejected;
      final encoding = response.headers['content-encoding']?.toLowerCase();
      if (encoding != null && encoding != 'identity') {
        throw _invalidResponse;
      }
      return response;
    } on DirectVoiceException {
      rethrow;
    } on Object {
      if (_isClosed) throw _closed;
      throw _unavailable;
    }
  }

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    if (!_closeSignal.isCompleted) _closeSignal.complete();
    try {
      await _transport.close();
    } on Object {
      // Closing is local and idempotent; provider/native details are not leaked.
    }
  }

  static bool _looksLikeWav(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;

  static String _newBoundary() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return 'jingyu-${bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join()}';
  }
}

void _validateEndpoint(String value) {
  const prefix = 'https://';
  final validShape =
      value.length <= 2048 &&
      value.startsWith(prefix) &&
      !value.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e) &&
      !value.contains(r'\') &&
      !value.contains('%') &&
      !value.contains('?') &&
      !value.contains('#');
  if (!validShape) throw ArgumentError('direct voice endpoint is invalid');
  final slash = value.indexOf('/', prefix.length);
  if (slash <= prefix.length) {
    throw ArgumentError('direct voice endpoint requires a path');
  }
  final authority = value.substring(prefix.length, slash);
  final path = value.substring(slash);
  if (authority.contains('@') ||
      path
          .split('/')
          .skip(1)
          .any(
            (segment) => segment.isEmpty || segment == '.' || segment == '..',
          )) {
    throw ArgumentError('direct voice endpoint is ambiguous');
  }
  try {
    final uri = Uri.parse(value);
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.toString() != value) {
      throw ArgumentError('direct voice endpoint is not canonical HTTPS');
    }
  } on FormatException {
    throw ArgumentError('direct voice endpoint is invalid');
  }
}

void _validateText(String value, String label, {int maxLength = 256}) {
  if (value.trim().isEmpty ||
      value.length > maxLength ||
      value.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
    throw ArgumentError('$label is required and must be plain text');
  }
}

void _validateKey(String value, String endpoint) {
  if (value.isEmpty ||
      value.length > 4096 ||
      value.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e) ||
      endpoint.contains(value)) {
    throw ArgumentError('direct voice API key is invalid');
  }
}

/// Direct-only transport. It deliberately has no base URL or host credential
/// input, disables redirects and compression, and fails closed when HTTP
/// timeline logging could record request headers or bodies.
class _HttpDirectVoiceTransport implements DirectVoiceTransport {
  final _clients = <HttpClient>{};
  bool _closed = false;

  @override
  Future<DirectVoiceResponse> send(DirectVoiceRequest request) async {
    if (_closed) throw const DirectVoiceException(DirectVoiceFailure.closed);
    if (HttpClient.enableTimelineLogging) {
      throw const DirectVoiceException(DirectVoiceFailure.unavailable);
    }
    final client = HttpClient()
      ..findProxy = null
      ..autoUncompress = false;
    _clients.add(client);
    try {
      final outgoing = await client.postUrl(request.uri);
      if (_closed) {
        outgoing.abort();
        throw const DirectVoiceException(DirectVoiceFailure.closed);
      }
      outgoing
        ..followRedirects = false
        ..maxRedirects = 0
        ..persistentConnection = false
        ..contentLength = request.body.length;
      request.headers.forEach(outgoing.headers.set);
      outgoing.add(request.body);
      final incoming = await outgoing.close();
      final length = incoming.contentLength;
      if (length > maxVoiceUtteranceBytes) {
        throw const DirectVoiceException(DirectVoiceFailure.invalidResponse);
      }
      final body = BytesBuilder(copy: false);
      await for (final chunk in incoming) {
        if (body.length + chunk.length > maxVoiceUtteranceBytes) {
          throw const DirectVoiceException(DirectVoiceFailure.invalidResponse);
        }
        body.add(chunk);
      }
      final headers = <String, String>{};
      incoming.headers.forEach((name, values) {
        headers[name.toLowerCase()] = values.join(',');
      });
      return DirectVoiceResponse(
        statusCode: incoming.statusCode,
        headers: headers,
        body: Uint8List.fromList(body.takeBytes()),
      );
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final client in _clients) {
      client.close(force: true);
    }
    _clients.clear();
  }
}
