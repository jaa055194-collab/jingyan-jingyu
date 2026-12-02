import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';

class FakePluginTransport implements PluginHttpTransport {
  FakePluginTransport([Map<String, Uint8List>? responses])
    : responses = responses ?? {};
  final Map<String, Uint8List> responses;
  final requests = <Uri>[];
  Future<PluginHttpResponse> Function(Uri uri)? onGet;

  void addJson(Uri uri, Object? value) {
    responses[uri.toString()] = Uint8List.fromList(
      utf8.encode(jsonEncode(value)),
    );
  }

  @override
  Future<PluginHttpResponse> get(
    Uri uri, {
    required int maxBytes,
    PluginOperationCancellation? cancellation,
  }) async {
    requests.add(uri);
    final handler = onGet;
    if (handler != null) return handler(uri);
    final bytes = responses[uri.toString()];
    if (bytes == null) throw const FileSystemException('offline');
    return PluginHttpResponse(statusCode: 200, bytes: bytes);
  }
}

class PluginSignatureFixture {
  const PluginSignatureFixture(this.key, this.envelope);
  final TrustedPublisherKey key;
  final Map<String, Object?> envelope;
}

Future<PluginSignatureFixture> signTestPackage(
  Uint8List bytes,
  String id,
  String version,
) async {
  final algorithm = Ed25519();
  final pair = await algorithm.newKeyPair();
  final public = await pair.extractPublicKey();
  final message = BytesBuilder(copy: false)
    ..add(utf8.encode('jingyu.plugin.package.signature.v1'))
    ..addByte(0);
  for (final value in [id, version]) {
    final encoded = utf8.encode(value);
    message.add(
      (ByteData(4)..setUint32(0, encoded.length)).buffer.asUint8List(),
    );
    message.add(encoded);
  }
  message.add(crypto.sha256.convert(bytes).bytes);
  final signature = await algorithm.sign(message.toBytes(), keyPair: pair);
  final key = TrustedPublisherKey(publicKeyBytes: public.bytes);
  return PluginSignatureFixture(key, <String, Object?>{
    'schemaVersion': 1,
    'algorithm': 'ed25519',
    'keyId': key.keyId,
    'signature': signature.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join(),
  });
}
