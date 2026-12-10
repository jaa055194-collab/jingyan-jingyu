// Helpers for VRM models kept on this device (Android only): the store root
// comes from vrm_store_directory.dart, the store itself from the kit.
import 'dart:math';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'vrm_store_directory.dart';

Future<VrmFileStore>? _deviceStore;

/// Opens this device's VRM store once per app run, so that its operations stay
/// one at a time; later calls get the same store. A failed open is tried again
/// on the next call.
Future<VrmFileStore> openDeviceVrmStore() {
  return _deviceStore ??= () async {
    try {
      return await VrmFileStore.open(await getVrmStoreDirectory());
    } catch (_) {
      _deviceStore = null;
      rethrow;
    }
  }();
}

final Random _random = Random.secure();

/// The display name of a model kept from the picked file [fileName]: the name
/// without its extension, cut to [VrmStoredModel.maxDisplayNameLength], or
/// 未命名模型 when nothing is left.
String vrmDisplayName(String? fileName) {
  var name = (fileName ?? '').trim();
  final dot = name.lastIndexOf('.');
  if (dot > 0) name = name.substring(0, dot).trimRight();
  const max = VrmStoredModel.maxDisplayNameLength;
  if (name.length > max) {
    var end = max;
    final last = name.codeUnitAt(end - 1);
    if (last >= 0xD800 && last <= 0xDBFF) end--;
    name = name.substring(0, end).trimRight();
  }
  return name.isEmpty ? '未命名模型' : name;
}

/// A VRM model ID that is free in [store].
///
/// The SHA-256 from [validateVrmPackage] is already stable and content-addressed, so the store
/// accepts it directly; this helper only exists for the rare case where another model with the
/// same content already needs a distinct ID.
String newVrmModelId(
  VrmFileStore store,
  String sha256Hex, {
  Random? random,
}) {
  if (!store.models.any((model) => model.id.toLowerCase() == sha256Hex.toLowerCase())) {
    return sha256Hex;
  }
  final source = random ?? _random;
  while (true) {
    final suffix = source.nextInt(0x7fffffff).toRadixString(36);
    final id = '$sha256Hex-$suffix';
    if (isValidVrmModelId(id) &&
        !store.models.any((model) => model.id.toLowerCase() == id.toLowerCase())) {
      return id;
    }
  }
}
