// Compatibility export: the signed cursor codec lives in the shared security
// path so reference pagination (R3/A3) and search (R3/M4) reuse the same
// tamper-resistant implementation without adding a cross-module edge.
export '../security/search_cursor.dart';
