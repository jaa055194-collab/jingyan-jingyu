/// R3/T1 unified request context assembler.
///
/// The implementation moved to `package:jingyu_core/request_time.dart` so the
/// client (R3/G3a final DSH request projection) reuses the same stable-prefix,
/// compact-time history and dynamic tail rendering. This file stays as the host
/// import path; every existing host import keeps working unchanged.
library;

export 'package:jingyu_core/request_time.dart';
