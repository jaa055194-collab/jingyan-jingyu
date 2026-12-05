// Privacy regression gate (W-5).
//
// Fails if any real-device acceptance identifier reappears in tracked text
// files. The denylist stores SHA-256 hashes of the original high-entropy
// identifiers (account / device / conversation / message / request IDs and the
// device serial) so no sensitive plaintext is committed. Evidence is scrubbed to
// `<test-*>` / `<redacted-*>` placeholders; this guard keeps it that way.
//
// History, screenshots and external GitHub surfaces remain owner-gated (see
// docs/publication-privacy.md) and are NOT covered by this current-tree scan.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

const Set<String> _denyHashes = {
  '07c11ba9ef0f8b8297060ad86181269f0450e1955d148d826192a3bb3d035941',
  '0de06b9a589a5764c93c9314dc35be25746d3fb6d13066cf489af41b78827f7e',
  '0e4b25753cc1235d67280673b50629b3bbf5f2479e0d4b64b6420723bb8e9065',
  '10cd95ceac4b9a0f4ae2aed2e72c70674a99c22e072f7dc959eb8f1e27d95712',
  '1717bb64a6350426d9192ce78e7178e884b8ea1d80b4330545e77e282dec1de4',
  '300329936b999d9c974bdeb921f848a8151a3c11570a669b3aa6e7afc28c8fca',
  '3b8e1154e96d53490483287cda10dcf0c80e7889dbc06b5c447883720539c824',
  '3bd52cb743aa9a22068a3c5706d1aadc6961319d9d012a1ed04ea421e23e8f4d',
  '4db0c7ba34169104c4e7df446d446938e24e7059315a740a64bb2ecef1d1fe0a',
  '4e0a37f648876f974972ff7b5137cc5963d7928353b8c9db73f6471c7f7dbaa2',
  '4ed286c0b90eca53b7381cdf7796592cab66072580c197cba76b717e8e53194c',
  '4fbad41d2fb860b1b67d28f09297cce76eea9585f6528ba41588fe68a91276c9',
  '5a2c7db4979feebd9bfb601d19ffb4128646ac0ddfd3943e48006f1c02786817',
  '60ccab62b24b4366594ecbb4578add83a9a094716295207334c7aada75129074',
  '67e181535a2aa643c182e2bcf930b90a8dd90c9cd90be6b0cf11a7fadfb76df6',
  '6bfd0aa6a9c9fcdec5a0aa047450830cbba579ac11b712b50b59f7d1d724594b',
  '8667347eded75bcf1b2cf0d16183b2e57ce5f7eac9d5ea7c90aedb1b89281eca',
  '871b21ba0d704ca45ad6992db268b809897c4a2c22e07cb45fbda399ab45badc',
  '966685f11fe218bcbdd17c68f60f48bd99ff815f6c09650f9c5405a81db9593b',
  '9fb22bb78e3725380a7bab9fa7ef60625cf52a023f9a52617f53cac0f3ab5d95',
  'a0079b8d58788e3a70bfde2ae7441cd7447b42f86d882b856fb014728837013b',
  'a2c0e4ac43c1321b2afe472e83d04833232d57759f5f27be12654e5b731c57c9',
  'b0eff1ac739b953f3c49a052d2ff51faabe502aad2557bb6bd601333fb709475',
  'b1da1326a37b0d1bcb3e5e1ad3109f73ea8a8cc6dcc71b2390b6b83a93527837',
  'b9acf7a8abe602b9ad825fd3f1b4e786dac135f4218eeabe5396fbed0e18f2fe',
  'c3d9ba4b9200106586ab42d1fb601cf90dac8e4f12259cc258d1cda2a116fb7e',
  'cc149515c21cfe95033e3bda333f96046d2fdff975ca00c42c47fa8c1f08c2b0',
  'd4d9f72c0845c31ffeccdc712268fdbb1e231711351fc42a53f7a93b1e55e034',
  'e761526b7af79ab8355df6c9e833c514303de63e9dd09fdb9a71e8fc8134c978',
  'ebe9470fcbbe5561cf0b31c58bb7177d8a1f2788e3e31217f7ee33f34ff44972',
  'ed1c7a2cdc2ad8610fddd5a709f98b5e3f718652c654d31a92e0b5338f7fa0ea',
  'ed3e7d2ed2f8e64aada65b1d4085d8250405acc9daa2a8ec2f722d9bca007697',
  'f7377e22b894d0b62951baa24bdfc35ce0327e01bfb1342261ddcfa2c461e61c',
  'fad16129ff5dc5cfa95de05cea3c90436d386c0c3bb620f5280601aefc9a9428',
};

const Set<String> _skipDirs = {
  '.git',
  '.dart_tool',
  'build',
  '.pub-cache',
  'node_modules',
  '.idea',
};
const Set<String> _textExt = {
  '.dart',
  '.yaml',
  '.yml',
  '.md',
  '.sh',
  '.ps1',
  '.kts',
  '.gradle',
  '.xml',
  '.json',
  '.txt',
  '.log',
  '.properties',
  '.cmake',
  '.cpp',
  '.h',
  '.cc',
  '.kt',
  '.java',
  '.js',
  '.mjs',
  '.cjs',
  '.html',
  '.css',
  '.lock',
  '.toml',
  '.cfg',
  '.conf',
  '.env',
  '.py',
  '.ts',
  '.svg',
  '.plist',
  '.rc',
  '.manifest',
  '.gitignore',
  '.metadata',
  '.arb',
};

final RegExp _token = RegExp(r'[A-Za-z0-9_-]{20,}');
final RegExp _prefixed = RegExp(r'(?:ai_|od_|activity_|gap_)[0-9a-f]{32,}');

Directory _repoRoot() {
  var dir = Directory.current;
  for (var i = 0; i < 6; i++) {
    if (Directory('${dir.path}/apps').existsSync() &&
        Directory('${dir.path}/packages').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError('repo root not found from ${Directory.current.path}');
}

String _extOf(String path) {
  final base = path.split('/').last;
  final i = base.lastIndexOf('.');
  if (i <= 0) return base.startsWith('.') ? base.toLowerCase() : '';
  return base.substring(i).toLowerCase();
}

void main() {
  test('no real-device acceptance identifier remains in tracked text', () {
    final root = _repoRoot();
    final leaks = <String>[];
    var files = 0;
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path
          .substring(root.path.length + 1)
          .replaceAll('\\', '/');
      if (_skipDirs.any((d) => rel.contains('/$d/') || rel.startsWith('$d/'))) {
        continue;
      }
      if (!_textExt.contains(_extOf(rel))) continue;
      String text;
      try {
        text = entity.readAsStringSync();
      } catch (_) {
        continue; // binary / non-UTF8
      }
      files++;
      final seen = <String>{};
      for (final m in _token.allMatches(text)) {
        seen.add(m.group(0)!);
      }
      for (final m in _prefixed.allMatches(text)) {
        seen.add(m.group(0)!);
      }
      for (final tok in seen) {
        if (_denyHashes.contains(sha256.convert(utf8.encode(tok)).toString())) {
          leaks.add(rel);
          break;
        }
      }
    }
    expect(files, greaterThan(100), reason: 'scanner should cover the tree');
    expect(
      leaks,
      isEmpty,
      reason: 'real identifiers reappeared in: ${leaks.join(', ')}',
    );
  });
}
