import 'package:flutter/services.dart';

/// Method channel owned by VrmViewPlugin.kt (VRM-owned, not `jingyu/platform`).
/// Only Android registers it, so a call anywhere else fails with
/// [MissingPluginException].
const String vrmStoreChannelName = 'jingyu/vrm_store';

/// The method on [vrmStoreChannelName] that returns the store root.
const String vrmStoreDirectoryMethod = 'getVrmStoreDirectory';

const MethodChannel _channel = MethodChannel(vrmStoreChannelName);

/// The absolute path of the on-device VRM store root, Android
/// `noBackupFilesDir/vrm` (`models/`, `models.json` and `avatar_mode.json` live
/// below it). The platform side creates the directory when it is missing.
///
/// Throws [PlatformException] when the platform cannot resolve or create the
/// directory, and [MissingPluginException] off Android.
Future<String> getVrmStoreDirectory() async {
  final Object? path = await _channel.invokeMethod<Object?>(
    vrmStoreDirectoryMethod,
  );
  if (path is String && path.startsWith('/') && !path.contains('\u0000')) {
    return path;
  }
  throw PlatformException(
    code: 'bad_directory',
    message: 'getVrmStoreDirectory did not return an absolute path',
  );
}
