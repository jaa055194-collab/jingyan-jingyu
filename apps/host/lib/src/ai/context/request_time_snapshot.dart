/// R3/T1 request-level immutable time and authorization evidence.
///
/// The implementation moved to `package:jingyu_core/request_time.dart` so the
/// client (R3/G3a local material provider and final DSH request projection) can
/// reuse the exact same snapshot semantics and digest. This file stays as the
/// host import path; every existing host import keeps working unchanged.
library;

export 'package:jingyu_core/request_time.dart';
