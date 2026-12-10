import 'dart:convert';

import 'package:client_flutter/features/chat/peer_identity.dart';
import 'package:flutter_test/flutter_test.dart';
// Brings the `characters` extension used by the remark bounds into scope.
import 'package:material_ui/material_ui.dart';

void main() {
  group('remark bounds', () {
    test('a stored remark is trimmed, single-line and bounded', () {
      expect(normalizePeerRemark('  老林  '), '老林');
      expect(normalizePeerRemark('第一行\n第二行'), '第一行 第二行');
      expect(normalizePeerRemark('备\u0000注'), '备 注');
      expect(normalizePeerRemark('x' * 40).length, peerRemarkMaxCharacters);
      expect(normalizePeerRemark('😀' * 40).characters.length, peerRemarkMaxCharacters);
      expect(normalizePeerRemark(42), '');
      expect(normalizePeerRemark(null), '');
    });

    test('an empty remark is a valid clear, anything else must fit', () {
      expect(peerRemarkError(''), isNull);
      expect(peerRemarkError('   '), isNull);
      expect(peerRemarkError('老林'), isNull);
      expect(peerRemarkError('😀' * peerRemarkMaxCharacters), isNull);
      expect(peerRemarkError('x' * (peerRemarkMaxCharacters + 1)), isNotNull);
      expect(peerRemarkError('😀' * (peerRemarkMaxCharacters + 1)), isNotNull);
      expect(peerRemarkError('换\n行'), isNotNull);
    });

    test('a default name is bounded the same way', () {
      expect(normalizePeerName(' 林雾 '), '林雾');
      expect(normalizePeerName('a\nb'), 'a b');
      expect(normalizePeerName('n' * 150).length, peerNameMaxCharacters);
      expect(normalizePeerName(7), '');
    });
  });

  group('persona card name', () {
    test('p0.name wins, then p0.称呼', () {
      expect(
        personaCardNameFromLayers({
          'p0': {'name': '米粒', '称呼': '小粒'},
        }),
        '米粒',
      );
      expect(
        personaCardNameFromLayers({
          'p0': {'称呼': '小粒'},
        }),
        '小粒',
      );
    });

    test('a card without a usable name yields an empty name', () {
      expect(personaCardNameFromLayers({'p0': {'role': '朋友'}}), '');
      expect(personaCardNameFromLayers({'p0': {'name': '   '}}), '');
      expect(personaCardNameFromLayers({'p0': {'name': 7}}), '');
      expect(personaCardNameFromLayers({'p0': '米粒'}), '');
      expect(personaCardNameFromLayers({'p1': {'name': '米粒'}}), '');
      expect(personaCardNameFromLayers(null), '');
      expect(personaCardNameFromLayers('米粒'), '');
    });

    test('the host card JSON is read, malformed text never throws', () {
      expect(
        personaCardNameFromCardJson(
          jsonEncode({
            'p0': {'name': '米粒', 'role': '朋友'},
            'p1': {'style': '温和'},
            'p2': {'mood': '平静'},
          }),
        ),
        '米粒',
      );
      expect(personaCardNameFromCardJson('not json'), '');
      expect(personaCardNameFromCardJson('[]'), '');
    });
  });

  group('peer identity', () {
    test('the remark replaces the default name, an empty remark restores it', () {
      const plain = ShellPeer(accountId: 'bob', defaultName: '林雾');
      expect(plain.hasRemark, isFalse);
      expect(plain.displayName, '林雾');
      const noted = ShellPeer(
        accountId: 'bob',
        defaultName: '林雾',
        remark: '老林',
      );
      expect(noted.hasRemark, isTrue);
      expect(noted.displayName, '老林');
      const unknown = ShellPeer(accountId: 'bob');
      expect(unknown.displayName, '');
    });

    test('two peers are equal when every shown field matches', () {
      expect(
        const ShellPeer(accountId: 'bob', defaultName: '林雾'),
        const ShellPeer(accountId: 'bob', defaultName: '林雾'),
      );
      expect(
        const ShellPeer(accountId: 'bob', defaultName: '林雾'),
        isNot(const ShellPeer(accountId: 'bob', defaultName: '林雾', remark: '老林')),
      );
      expect(
        const ShellPeer(accountId: 'bob', isAi: true).hashCode,
        isNot(const ShellPeer(accountId: 'bob').hashCode),
      );
    });
  });
}
