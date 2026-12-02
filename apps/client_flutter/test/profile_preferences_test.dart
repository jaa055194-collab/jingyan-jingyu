import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/profile/profile_avatar.dart';
import 'package:client_flutter/features/profile/profile_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

import 'runtime_auth_test.dart' show Fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('local profile values', () {
    test('names and signatures are trimmed, bounded and repaired', () {
      expect(normalizeProfileDisplayName(null), '');
      expect(normalizeProfileDisplayName(42), '');
      expect(normalizeProfileDisplayName('  小鲸  '), '小鲸');
      expect(normalizeProfileDisplayName('x' * 40), 'x' * 24);
      expect(normalizeProfileDisplayName('a\nb'), 'a b');
      expect(normalizeProfileSignature(null), '');
      expect(normalizeProfileSignature('  海边的风 '), '海边的风');
      expect(normalizeProfileSignature('x' * 70), 'x' * 60);
    });

    test('validation reports the reason next to each field', () {
      expect(profileDisplayNameError(''), isNotNull);
      expect(profileDisplayNameError('   '), isNotNull);
      expect(profileDisplayNameError('x' * 25), contains('24'));
      expect(profileDisplayNameError('小鲸'), isNull);
      expect(profileDisplayNameError('a\tb'), contains('换行'));

      expect(profileSignatureError(''), isNull);
      expect(profileSignatureError('x' * 61), contains('60'));
      expect(profileSignatureError('海边的风'), isNull);
      expect(profileSignatureError('a\nb'), contains('换行'));
    });

    test('unknown avatar ids fall back to the default style', () {
      expect(normalizeProfileAvatarStyleId(null), 'letter');
      expect(normalizeProfileAvatarStyleId(7), 'letter');
      expect(normalizeProfileAvatarStyleId('not-a-style'), 'letter');
      expect(
        normalizeProfileAvatarStyleId(ProfileAvatarStyleIds.spark),
        ProfileAvatarStyleIds.spark,
      );
    });

    test('the picker catalog and the persisted ids stay aligned', () {
      expect(
        profileAvatarStyles.map((style) => style.id).toList(),
        ProfileAvatarStyleIds.all,
      );
      expect(
        ProfileAvatarStyleIds.all.first,
        ProfileAvatarStyleIds.defaultStyle,
      );
      expect(profileAvatarStyles.length, greaterThanOrEqualTo(8));
      expect(profileAvatarStyles.length, lessThanOrEqualTo(12));
    });
  });

  test('local profile values survive a relaunch and bad stored values repair', () async {
    final Fixture fixture = await Fixture.create();
    addTearDown(fixture.cleanup);

    final ClientRuntime first = ClientRuntime();
    try {
      await first.initialize();
      expect(first.profileDisplayName, isEmpty);
      expect(first.profileSignature, isEmpty);
      expect(first.profileAvatarStyle, ProfileAvatarStyleIds.defaultStyle);

      await first.setProfileDisplayName('  小鲸  ');
      await first.setProfileSignature('海边的风');
      await first.setProfileAvatarStyle(ProfileAvatarStyleIds.spark);
      expect(first.error, isNull);
      expect(first.profileDisplayName, '小鲸');
      expect(first.profileSignature, '海边的风');
      expect(first.profileAvatarStyle, ProfileAvatarStyleIds.spark);
    } finally {
      first.dispose();
    }

    // Corrupt the stored copy the way a hand-edited or older build could:
    // a too-long name, the wrong type for the signature, an unknown avatar id.
    final File settingsFile = File('${fixture.root.path}/settings.json');
    final Map<String, dynamic> stored =
        jsonDecode(await settingsFile.readAsString()) as Map<String, dynamic>;
    final Map<String, dynamic> preferences = Map<String, dynamic>.from(
      stored['preferences'] as Map,
    );
    preferences[profileDisplayNamePreferenceKey] = 'x' * 40;
    preferences[profileSignaturePreferenceKey] = 42;
    preferences[profileAvatarStylePreferenceKey] = 'not-a-style';
    stored['preferences'] = preferences;
    await settingsFile.writeAsString(jsonEncode(stored));

    final ClientRuntime second = ClientRuntime();
    addTearDown(second.dispose);
    await second.initialize();
    expect(second.profileDisplayName, 'x' * 24);
    expect(second.profileSignature, isEmpty);
    expect(second.profileAvatarStyle, ProfileAvatarStyleIds.defaultStyle);

    // A rejected save keeps the last valid value instead of persisting it.
    await second.setProfileDisplayName('y' * 40);
    expect(second.profileDisplayName, 'x' * 24);
    expect(second.error, isNotNull);
    second.clearError();

    await second.setProfileDisplayName('');
    await second.setProfileSignature('');
    await second.setProfileAvatarStyle('');
    expect(second.error, isNull);
    expect(second.profileDisplayName, isEmpty);
    expect(second.profileSignature, isEmpty);
    expect(second.profileAvatarStyle, ProfileAvatarStyleIds.defaultStyle);
  });
}
