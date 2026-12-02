/// Plugin installation sources, explicit-approval installation and optional
/// remote market indexes.
///
/// This entry point stays platform-IO free. Import `plugin_ecosystem_io.dart`
/// separately for the `dart:io` source reader and HTTP transport.
library;

export 'src/plugin_ecosystem_common.dart';
export 'src/plugin_installation.dart';
export 'src/plugin_market_index.dart';
