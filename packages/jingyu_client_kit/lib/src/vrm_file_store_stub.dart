/// The [VrmFileStore] fallback for platforms without `dart:io`.
library;

import 'vrm_store.dart';

/// Always fails: there is no file system for a [VrmFileStore] here.
Future<VrmFileStore> openVrmFileStore(String root) async =>
    throw UnsupportedError('VrmFileStore needs dart:io');
