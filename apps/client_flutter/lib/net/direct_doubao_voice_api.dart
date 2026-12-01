import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'direct_voice_api.dart';

/// Explicit Doubao credentials and voice settings. No value is inherited from a
/// host, environment variable, provider directory, or another model binding.
class DirectDoubaoVoiceConfig {
  factory DirectDoubaoVoiceConfig({
    required String apiKey,
    required String asrEndpoint,
    required String asrResourceId,
    required String ttsEndpoint,
    required String ttsResourceId,
    required String voice,
    required String model,
    required String format,
    required int sampleRate,
  }) {
    _validateKey(apiKey);
    _validateEndpoint(asrEndpoint);
    _validateEndpoint(ttsEndpoint);
    _validateText(asrResourceId, 'ASR resource id', maxLength: 256);
    _validateText(ttsResourceId, 'TTS resource id', maxLength: 256);
    _validateText(voice, 'voice', maxLength: 128);
    _validateText(model, 'model', maxLength: 256);
    if (!const {'mp3', 'pcm', 'ogg_opus', 'wav'}.contains(format)) {
      throw ArgumentError('unsupported Doubao audio format');
    }
    if (!const {
      8000,
      16000,
      22050,
      24000,
      32000,
      44100,
      48000,
    }.contains(sampleRate)) {
      throw ArgumentError('unsupported Doubao sample rate');
    }
    return DirectDoubaoVoiceConfig._(
      apiKey: apiKey,
      asrEndpoint: asrEndpoint,
      asrResourceId: asrResourceId,
      ttsEndpoint: ttsEndpoint,
      ttsResourceId: ttsResourceId,
      voice: voice,
      model: model,
      format: format,
      sampleRate: sampleRate,
    );
  }

  const DirectDoubaoVoiceConfig._({
    required this.apiKey,
    required this.asrEndpoint,
    required this.asrResourceId,
    required this.ttsEndpoint,
    required this.ttsResourceId,
    required this.voice,
    required this.model,
    required this.format,
    required this.sampleRate,
  });

  final String apiKey;
  final String asrEndpoint;
  final String asrResourceId;
  final String ttsEndpoint;
  final String ttsResourceId;
  final String voice;
  final String model;
  final String format;
  final int sampleRate;

  @override
  String toString() =>
      'DirectDoubaoVoiceConfig(apiKey: <redacted>, '
      'asrResourceId: $asrResourceId, ttsResourceId: $ttsResourceId, '
      'voice: $voice, model: $model, format: $format, sampleRate: $sampleRate)';
}

void _validateKey(String value) {
  if (value.isEmpty ||
      value.length > 4096 ||
      value.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e)) {
    throw ArgumentError('Doubao API key is invalid');
  }
}

void _validateText(String value, String name, {required int maxLength}) {
  if (value.trim().isEmpty || value.length > maxLength) {
    throw ArgumentError('$name is invalid');
  }
}

void _validateEndpoint(String value) {
  if (value.length > 2048) throw ArgumentError('Doubao endpoint is invalid');
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'wss' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.fragment.isNotEmpty) {
    throw ArgumentError('Doubao endpoint must be a canonical WSS URL');
  }
}

/// Injectable socket boundary. Production wraps [WebSocket]; tests can provide a
/// completely in-memory socket without a real server or provider credential.
abstract interface class DirectDoubaoSocket {
  void add(List<int> frame);
  Stream<List<int>> get stream;
  Future<void> close();
}

typedef DirectDoubaoWsConnector = Future<DirectDoubaoSocket> Function(
  Uri uri, {
  Map<String, String> headers,
});

class _IoDirectDoubaoSocket implements DirectDoubaoSocket {
  _IoDirectDoubaoSocket(this.socket);
  final WebSocket socket;

  @override
  void add(List<int> frame) => socket.add(frame);

  @override
  Stream<List<int>> get stream => socket.cast<List<int>>();

  @override
  Future<void> close() => socket.close();
}

Future<DirectDoubaoSocket> _defaultDoubaoConnect(
  Uri uri, {
  Map<String, String> headers = const <String, String>{},
}) async {
  final socket = await WebSocket.connect(uri.toString(), headers: headers);
  return _IoDirectDoubaoSocket(socket);
}

abstract final class DirectDoubaoMessageType {
  static const int fullClientRequest = 0x1;
  static const int audioOnlyRequest = 0x2;
  static const int fullServerResponse = 0x9;
  static const int audioOnlyServer = 0xB;
  static const int error = 0xF;
}

abstract final class DirectDoubaoMessageFlags {
  static const int noSequence = 0;
  static const int positiveSequence = 1;
  static const int lastNoSequence = 2;
  static const int negativeSequence = 3;
  static const int withEvent = 4;
}

abstract final class DirectDoubaoEventType {
  static const int startConnection = 1;
  static const int finishConnection = 2;
  static const int connectionStarted = 50;
  static const int connectionFailed = 51;
  static const int connectionFinished = 52;
  static const int startSession = 100;
  static const int cancelSession = 101;
  static const int finishSession = 102;
  static const int sessionStarted = 150;
  static const int sessionCanceled = 151;
  static const int sessionFinished = 152;
  static const int sessionFailed = 153;
  static const int usageResponse = 154;
  static const int taskRequest = 200;
  static const int ttsSentenceStart = 350;
  static const int ttsSentenceEnd = 351;
  static const int ttsResponse = 352;
  static const int ttsSubtitle = 364;

  static const Set<int> connectionEvents = {
    startConnection,
    finishConnection,
    connectionStarted,
    connectionFailed,
    connectionFinished,
  };
}

class DirectDoubaoFrame {
  const DirectDoubaoFrame({
    required this.messageType,
    required this.flags,
    this.event,
    this.sessionId,
    this.connectId,
    this.sequence,
    this.errorCode,
    required this.payload,
  });

  final int messageType;
  final int flags;
  final int? event;
  final String? sessionId;
  final String? connectId;
  final int? sequence;
  final int? errorCode;
  final Uint8List payload;

  bool get isError => messageType == DirectDoubaoMessageType.error;
  bool get isAudio => messageType == DirectDoubaoMessageType.audioOnlyServer;
  bool get isFullResponse =>
      messageType == DirectDoubaoMessageType.fullServerResponse;
  bool get isLast => (flags & DirectDoubaoMessageFlags.lastNoSequence) != 0;
  bool get hasEvent => (flags & DirectDoubaoMessageFlags.withEvent) != 0;

  Map<String, Object?> payloadJson() {
    if (payload.isEmpty) return const <String, Object?>{};
    final decoded = jsonDecode(utf8.decode(payload));
    if (decoded is! Map) {
      throw const FormatException('payload is not an object');
    }
    return decoded.cast<String, Object?>();
  }
}

/// Doubao v3 binary framing, implemented locally for the Android client.
abstract final class DirectDoubaoBinaryProtocol {
  static const int _headerBytes = 4;

  static Uint8List _u32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  static Uint8List _i32(int value) {
    final data = ByteData(4)..setInt32(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  static Uint8List _header({
    required int messageType,
    required int flags,
    required bool jsonPayload,
    required bool compressed,
  }) => Uint8List.fromList([
    (1 << 4) | 1,
    (messageType << 4) | (flags & 0x0F),
    ((jsonPayload ? 1 : 0) << 4) | (compressed ? 1 : 0),
    0,
  ]);

  static Uint8List encodeEvent({
    required int event,
    String sessionId = '',
    Map<String, Object?> payload = const <String, Object?>{},
    int messageType = DirectDoubaoMessageType.fullClientRequest,
  }) {
    final body = utf8.encode(jsonEncode(payload));
    final sid = utf8.encode(sessionId);
    final builder = BytesBuilder(copy: false)
      ..add(
        _header(
          messageType: messageType,
          flags: DirectDoubaoMessageFlags.withEvent,
          jsonPayload: true,
          compressed: false,
        ),
      )
      ..add(_i32(event));
    if (!DirectDoubaoEventType.connectionEvents.contains(event)) {
      builder
        ..add(_u32(sid.length))
        ..add(sid);
    }
    builder
      ..add(_u32(body.length))
      ..add(body);
    return builder.takeBytes();
  }

  static Uint8List encodeJsonRequest({
    required Uint8List payload,
    required int sequence,
    bool compressed = false,
  }) {
    final bytes = compressed ? gzip.encode(payload) : payload;
    return (BytesBuilder(copy: false)
          ..add(
            _header(
              messageType: DirectDoubaoMessageType.fullClientRequest,
              flags: DirectDoubaoMessageFlags.positiveSequence,
              jsonPayload: true,
              compressed: compressed,
            ),
          )
          ..add(_i32(sequence))
          ..add(_u32(bytes.length))
          ..add(bytes))
        .takeBytes();
  }

  static Uint8List encodeAudio({
    required Uint8List payload,
    required int sequence,
    bool last = false,
    bool compressed = false,
  }) {
    final flags = last
        ? DirectDoubaoMessageFlags.negativeSequence
        : DirectDoubaoMessageFlags.positiveSequence;
    final bytes = compressed ? gzip.encode(payload) : payload;
    return (BytesBuilder(copy: false)
          ..add(
            _header(
              messageType: DirectDoubaoMessageType.audioOnlyRequest,
              flags: flags,
              jsonPayload: false,
              compressed: compressed,
            ),
          )
          ..add(_i32(last ? -sequence : sequence))
          ..add(_u32(bytes.length))
          ..add(bytes))
        .takeBytes();
  }

  static DirectDoubaoFrame decodeFrame(Uint8List bytes) {
    if (bytes.length < _headerBytes) throw const FormatException('short frame');
    final version = bytes[0] >> 4;
    final headerSize = (bytes[0] & 0x0F) * 4;
    final messageType = bytes[1] >> 4;
    final flags = bytes[1] & 0x0F;
    final compression = bytes[2] & 0x0F;
    if (version != 1 ||
        headerSize < _headerBytes ||
        headerSize > bytes.length) {
      throw const FormatException('invalid frame header');
    }
    if (compression != 0 && compression != 1) {
      throw const FormatException('unsupported compressed frame');
    }
    final view = ByteData.sublistView(bytes);
    var offset = headerSize;

    int readU32() {
      if (offset + 4 > bytes.length) {
        throw const FormatException('frame length out of bounds');
      }
      final value = view.getUint32(offset, Endian.big);
      offset += 4;
      return value;
    }

    int readI32() {
      if (offset + 4 > bytes.length) {
        throw const FormatException('frame length out of bounds');
      }
      final value = view.getInt32(offset, Endian.big);
      offset += 4;
      return value;
    }

    Uint8List slice(int length) {
      if (length < 0 || offset + length > bytes.length) {
        throw const FormatException('payload length out of bounds');
      }
      final value = Uint8List.sublistView(bytes, offset, offset + length);
      offset += length;
      return value;
    }

    String readString() {
      final length = readU32();
      if (length > bytes.length - offset) {
        throw const FormatException('string length out of bounds');
      }
      return utf8.decode(slice(length), allowMalformed: true);
    }

    int? sequence;
    final lowFlags = flags & 0x03;
    if (lowFlags == DirectDoubaoMessageFlags.positiveSequence ||
        lowFlags == DirectDoubaoMessageFlags.negativeSequence) {
      sequence = readI32();
    }
    int? event;
    String? sessionId;
    String? connectId;
    if (flags & DirectDoubaoMessageFlags.withEvent != 0) {
      event = readI32();
      if (event >= DirectDoubaoEventType.connectionStarted &&
          event <= DirectDoubaoEventType.connectionFinished) {
        connectId = readString();
      } else if (event == DirectDoubaoEventType.startConnection ||
          event == DirectDoubaoEventType.finishConnection) {
        // Start/finish connection carries no session id.
      } else {
        sessionId = readString();
      }
    }
    int? errorCode;
    if (messageType == DirectDoubaoMessageType.error) {
      errorCode = readU32();
    }
    final payloadLength = readU32();
    if (payloadLength > bytes.length - offset) {
      throw const FormatException('payload length out of bounds');
    }
    var payload = slice(payloadLength);
    if (compression == 1 && payload.isNotEmpty) {
      try {
        payload = Uint8List.fromList(gzip.decode(payload));
      } on FormatException {
        throw const FormatException('invalid gzip payload');
      }
    }
    return DirectDoubaoFrame(
      messageType: messageType,
      flags: flags,
      event: event,
      sessionId: sessionId,
      connectId: connectId,
      sequence: sequence,
      errorCode: errorCode,
      payload: payload,
    );
  }
}

class DirectDoubaoVoiceApi implements DirectSpeechToText, DirectTextToSpeech {
  DirectDoubaoVoiceApi({
    required this.config,
    DirectDoubaoWsConnector? connect,
    this.timeout = const Duration(seconds: 30),
  }) : _connect = connect ?? _defaultDoubaoConnect {
    if (timeout <= Duration.zero) {
      throw ArgumentError('timeout must be positive');
    }
  }

  final DirectDoubaoVoiceConfig config;
  final DirectDoubaoWsConnector _connect;
  final Duration timeout;
  final _active = <DirectDoubaoSocket>{};
  final _closeSignal = Completer<void>();
  bool _closed = false;

  static const _closedError = DirectVoiceException(DirectVoiceFailure.closed);
  static const _invalidInput = DirectVoiceException(
    DirectVoiceFailure.invalidInput,
  );
  static const _invalidResponse = DirectVoiceException(
    DirectVoiceFailure.invalidResponse,
  );
  static const _unavailable = DirectVoiceException(
    DirectVoiceFailure.unavailable,
  );
  static const _timeout = DirectVoiceException(DirectVoiceFailure.timeout);

  void _requireOpen() {
    if (_closed) throw _closedError;
  }

  @override
  Future<String> transcribe(Uint8List bytes, {required String mime}) async {
    _requireOpen();
    if (bytes.isEmpty || bytes.length > maxVoiceUtteranceBytes) {
      throw _invalidInput;
    }
    if (!voiceUtteranceMimeTypes.contains(mime)) throw _invalidInput;
    final isWav = const {
      'audio/wav',
      'audio/x-wav',
      'audio/wave',
    }.contains(mime);
    final pcm = isWav ? _PcmAudio.fromWav(bytes) : _PcmAudio.fromPcm(bytes);
    if (pcm == null) throw _invalidInput;
    final headers = <String, String>{
      'X-Api-Key': config.apiKey,
      'X-Api-Resource-Id': config.asrResourceId,
      'X-Api-Request-Id': _doubaoRandomUuid(),
      'X-Api-Connect-Id': _doubaoRandomUuid(),
    };
    return _withSocket(
      Uri.parse(config.asrEndpoint),
      headers,
      (socket) => _transcribeSocket(socket, pcm),
    );
  }

  Future<String> _transcribeSocket(
    DirectDoubaoSocket socket,
    _PcmAudio pcm,
  ) async {
    final iterator = StreamIterator<dynamic>(socket.stream);
    try {
      final metadata = jsonEncode({
        'user': {'uid': 'jingyu-android'},
        'audio': {
          'format': 'pcm',
          'codec': 'raw',
          'rate': 16000,
          'bits': 16,
          'channel': 1,
        },
        'request': {'model_name': config.model},
      });
      socket.add(
        DirectDoubaoBinaryProtocol.encodeJsonRequest(
          payload: Uint8List.fromList(utf8.encode(metadata)),
          sequence: 1,
          compressed: true,
        ),
      );
      for (var offset = 0; offset < pcm.bytes.length; offset += 3200) {
        final end = offset + 3200 > pcm.bytes.length
            ? pcm.bytes.length
            : offset + 3200;
        socket.add(
          DirectDoubaoBinaryProtocol.encodeAudio(
            payload: Uint8List.sublistView(pcm.bytes, offset, end),
            sequence: 2 + offset ~/ 3200,
            last: end == pcm.bytes.length,
            compressed: true,
          ),
        );
        await Future<void>.delayed(Duration.zero);
      }
      while (await iterator.moveNext()) {
        final frame = _frame(iterator.current);
        if (frame.isError) throw _unavailable;
        if (!frame.isFullResponse) continue;
        final result = frame.payloadJson()['result'];
        if (result is Map) {
          final text = result['text'];
          if (text is String && text.trim().isNotEmpty) {
            if (text.trim().length > maxVoiceTranscriptChars ||
                text.contains(config.apiKey)) {
              throw _invalidResponse;
            }
            return text.trim();
          }
        }
        if (frame.isLast) break;
      }
      throw _invalidResponse;
    } finally {
      await iterator.cancel();
    }
  }

  @override
  Future<DirectVoiceSpeech> synthesize(String text) async {
    _requireOpen();
    if (text.trim().isEmpty ||
        text.length > maxVoiceTranscriptChars ||
        text.contains(config.apiKey)) {
      throw _invalidInput;
    }
    final headers = <String, String>{
      'X-Api-Key': config.apiKey,
      'X-Api-Resource-Id': config.ttsResourceId,
      'X-Api-Connect-Id': _doubaoRandomUuid(),
      'X-Control-Require-Usage-Tokens-Return': '*',
    };
    return _withSocket(
      Uri.parse(config.ttsEndpoint),
      headers,
      (socket) => _synthesizeSocket(socket, text),
    );
  }

  Future<DirectVoiceSpeech> _synthesizeSocket(
    DirectDoubaoSocket socket,
    String text,
  ) async {
    final iterator = StreamIterator<dynamic>(socket.stream);
    final audio = BytesBuilder(copy: false);
    final sessionId = _doubaoRandomUuid();
    try {
      socket.add(
        DirectDoubaoBinaryProtocol.encodeEvent(
          event: DirectDoubaoEventType.startConnection,
        ),
      );
      await _awaitEvent(
        iterator,
        expected: DirectDoubaoEventType.connectionStarted,
        failed: const {DirectDoubaoEventType.connectionFailed},
      );
      socket.add(
        DirectDoubaoBinaryProtocol.encodeEvent(
          event: DirectDoubaoEventType.startSession,
          sessionId: sessionId,
          payload: {
            'event': DirectDoubaoEventType.startSession,
            'req_params': {
              'speaker': config.voice,
              'model': config.model,
              'audio_params': {
                'format': config.format,
                'sample_rate': config.sampleRate,
              },
            },
          },
        ),
      );
      await _awaitEvent(
        iterator,
        expected: DirectDoubaoEventType.sessionStarted,
        failed: const {
          DirectDoubaoEventType.sessionFailed,
          DirectDoubaoEventType.sessionCanceled,
          DirectDoubaoEventType.connectionFailed,
        },
      );
      socket.add(
        DirectDoubaoBinaryProtocol.encodeEvent(
          event: DirectDoubaoEventType.taskRequest,
          sessionId: sessionId,
          payload: {
            'event': DirectDoubaoEventType.taskRequest,
            'req_params': {'text': text},
          },
        ),
      );
      socket.add(
        DirectDoubaoBinaryProtocol.encodeEvent(
          event: DirectDoubaoEventType.finishSession,
          sessionId: sessionId,
        ),
      );
      var finished = false;
      while (await iterator.moveNext()) {
        final frame = _frame(iterator.current);
        if (frame.isError) throw _unavailable;
        if (frame.isAudio) {
          if (frame.payload.isEmpty) continue;
          if (audio.length + frame.payload.length > maxVoiceUtteranceBytes) {
            throw _invalidResponse;
          }
          audio.add(frame.payload);
          continue;
        }
        if (!frame.isFullResponse) continue;
        final event = frame.event;
        if (event == DirectDoubaoEventType.sessionFinished) {
          finished = true;
          break;
        }
        if (event == DirectDoubaoEventType.sessionFailed ||
            event == DirectDoubaoEventType.sessionCanceled ||
            event == DirectDoubaoEventType.connectionFailed) {
          throw _unavailable;
        }
      }
      if (!finished) throw _invalidResponse;
      try {
        socket.add(
          DirectDoubaoBinaryProtocol.encodeEvent(
            event: DirectDoubaoEventType.finishConnection,
          ),
        );
      } on Object {
        // Best-effort connection finish; the audio result is already complete.
      }
      final bytes = audio.takeBytes();
      if (bytes.isEmpty) throw _invalidResponse;
      return DirectVoiceSpeech(bytes: bytes, mime: _mime(config.format));
    } finally {
      await iterator.cancel();
    }
  }

  Future<void> _awaitEvent(
    StreamIterator<dynamic> iterator, {
    required int expected,
    required Set<int> failed,
  }) async {
    while (await iterator.moveNext()) {
      final frame = _frame(iterator.current);
      if (frame.isError) throw _unavailable;
      if (frame.isAudio || !frame.isFullResponse) continue;
      final event = frame.event;
      if (event == expected) return;
      if (event != null && failed.contains(event)) throw _unavailable;
    }
    throw _unavailable;
  }

  DirectDoubaoFrame _frame(dynamic raw) {
    if (raw is! List<int>) throw _invalidResponse;
    try {
      return DirectDoubaoBinaryProtocol.decodeFrame(Uint8List.fromList(raw));
    } on FormatException {
      throw _invalidResponse;
    }
  }

  Future<DirectDoubaoSocket> _connectSocket(
    Uri endpoint,
    Map<String, String> headers,
  ) async {
    final socket = await _connect(
      endpoint,
      headers: headers,
    ).timeout(timeout, onTimeout: () => throw _timeout);
    if (_closed) {
      await socket.close();
      throw _closedError;
    }
    _active.add(socket);
    return socket;
  }

  Future<T> _withSocket<T>(
    Uri endpoint,
    Map<String, String> headers,
    Future<T> Function(DirectDoubaoSocket socket) work,
  ) async {
    _requireOpen();
    DirectDoubaoSocket? socket;
    try {
      // Race the close signal against the handshake as well as the exchange.
      // _connectSocket still owns a late successful socket and closes it.
      socket = await Future.any<DirectDoubaoSocket>([
        _connectSocket(endpoint, headers),
        _closeSignal.future.then((_) => throw _closedError),
      ]).timeout(timeout, onTimeout: () => throw _timeout);
      return await Future.any<T>([
        work(socket),
        _closeSignal.future.then((_) => throw _closedError),
      ]).timeout(timeout, onTimeout: () => throw _timeout);
    } on DirectVoiceException {
      rethrow;
    } on Object {
      if (_closed) throw _closedError;
      throw _unavailable;
    } finally {
      if (socket != null) {
        _active.remove(socket);
        if (!_closed) {
          try {
            await socket.close();
          } on Object {
            // A provider may already have closed the socket; close is idempotent.
          }
        }
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_closeSignal.isCompleted) _closeSignal.complete();
    for (final socket in _active.toList()) {
      try {
        await socket.close();
      } on Object {
        // Do not leak provider/native details through cancellation errors.
      }
    }
    _active.clear();
  }
}

String _mime(String format) => switch (format) {
  'wav' => 'audio/wav',
  'mp3' => 'audio/mpeg',
  'pcm' => 'audio/L16',
  'ogg_opus' => 'audio/ogg',
  _ => 'application/octet-stream',
};

class _PcmAudio {
  const _PcmAudio(this.bytes);
  final Uint8List bytes;

  static _PcmAudio? fromPcm(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length.isOdd) return null;
    return _PcmAudio(bytes);
  }

  static _PcmAudio? fromWav(Uint8List bytes) {
    if (bytes.length < 44) return null;
    if (bytes[0] != 0x52 ||
        bytes[1] != 0x49 ||
        bytes[2] != 0x46 ||
        bytes[3] != 0x46 ||
        bytes[8] != 0x57 ||
        bytes[9] != 0x41 ||
        bytes[10] != 0x56 ||
        bytes[11] != 0x45) {
      return null;
    }
    final view = ByteData.sublistView(bytes);
    int? channels;
    int? sampleRate;
    int? bits;
    var audioFormat = 1;
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final size = view.getUint32(offset + 4, Endian.little);
      final body = offset + 8;
      if (id == 'fmt ') {
        if (body + 16 > bytes.length) return null;
        audioFormat = view.getUint16(body, Endian.little);
        channels = view.getUint16(body + 2, Endian.little);
        sampleRate = view.getUint32(body + 4, Endian.little);
        bits = view.getUint16(body + 14, Endian.little);
      } else if (id == 'data') {
        if (channels == null || sampleRate == null || bits == null) return null;
        final end = size == 0xFFFFFFFF || body + size > bytes.length
            ? bytes.length
            : body + size;
        if (audioFormat != 1 ||
            bits != 16 ||
            channels != 1 ||
            sampleRate != 16000) {
          return null;
        }
        final pcm = Uint8List.sublistView(bytes, body, end);
        if (pcm.isEmpty) return null;
        return _PcmAudio(pcm);
      }
      final next = body + size + (size & 1);
      if (next <= offset) return null;
      offset = next;
    }
    return null;
  }
}

String _doubaoRandomUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0F) | 0x40;
  bytes[8] = (bytes[8] & 0x3F) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
