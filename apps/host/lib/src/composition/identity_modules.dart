import 'package:jingyu_core/jingyu_core.dart';

import '../ai/persona/persona_module.dart';
import '../ai/social_level/social_level_module.dart';
import '../ai/social_level/sqlite_social_level_store.dart';
import '../android_private_chat/android_private_chat.dart'
    show CanonicalTextHmacs;
import '../android_private_chat/android_private_chat_module.dart';
import 'composition_inputs.dart';

typedef IdentityInputs = ({
  StoragePorts storage,
  Clock clock,
  AuthPorts auth,
  CanonicalTextHmacs? textHmacs,
});

typedef IdentityComposition = ({
  SqliteSocialLevelStore levels,
  SocialLevelModule socialLevelModule,
  PersonaModule personaModule,
  AndroidPrivateChatModule androidPrivateChatModule,
});

IdentityComposition composeIdentity(IdentityInputs inputs) {
  final levels = SqliteSocialLevelStore(
    database: inputs.storage.database,
    clock: inputs.clock,
  );
  return (
    levels: levels,
    socialLevelModule: SocialLevelModule(
      service: levels,
      authenticate: inputs.auth.authenticate,
      clock: inputs.clock,
    ),
    personaModule: PersonaModule(
      database: inputs.storage.database,
      cipher: inputs.storage.cipher,
      clock: inputs.clock,
      authenticate: inputs.auth.authenticate,
    ),
    androidPrivateChatModule: AndroidPrivateChatModule(
      textHmacs: inputs.textHmacs,
    ),
  );
}
