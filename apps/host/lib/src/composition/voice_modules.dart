import 'package:jingyu_core/jingyu_core.dart';

import '../messages/sqlite_message_store.dart';
import '../models/model_runtime.dart';
import '../models/stateless_owner_chat.dart';
import '../voice/call_media.dart';
import '../voice/doubao_asr_adapter.dart';
import '../voice/doubao_tts_adapter.dart';
import '../voice/doubao_voice_config.dart';
import '../voice/sqlite_calls.dart';
import '../voice/sqlite_voice_profiles.dart';
import '../voice/vision_understanding.dart';
import '../voice/voice_gateway.dart';
import '../voice/voice_module.dart';
import '../voice/voice_ownership.dart';
import '../voice/voice_rooms.dart';
import '../voice/voice_sessions_module.dart';
import 'composition_inputs.dart';

typedef VoiceVendorComposition = ({
  TtsAdapter? tts,
  AsrAdapter? asr,
  VoiceProfileDefaults? defaultVoice,
  VoiceVendorStatus status,
});

VoiceVendorComposition prepareVoice(DoubaoVoiceVendorConfig? vendor) {
  if (vendor == null) {
    return (
      tts: null,
      asr: null,
      defaultVoice: null,
      status: VoiceVendorStatus.unconfigured,
    );
  }
  return (
    tts: DoubaoWebSocketTtsAdapter(config: vendor),
    asr: DoubaoWebSocketAsrAdapter(config: vendor),
    defaultVoice: vendor.ttsConfigured
        ? VoiceProfileDefaults(
            provider: 'doubao',
            model: vendor.voiceModel,
            voiceId: vendor.defaultSpeaker,
            consentRef: vendor.consentRef,
            params: vendor.params,
          )
        : null,
    status: VoiceVendorStatus(
      provider: 'doubao',
      ttsConfigured: vendor.ttsConfigured,
      asrConfigured: vendor.asrConfigured,
      defaultSpeakerConfigured: vendor.defaultSpeaker.isNotEmpty,
    ),
  );
}

typedef VoiceInputs = ({
  StoragePorts storage,
  Clock clock,
  ModelRuntime? runtime,
  StatelessOwnerChat? statelessChat,
  SqliteMessageStore messages,
  AuthPorts auth,
  VoiceVendorComposition vendor,
});

typedef VoiceComposition = ({
  VoiceRoomService voiceRooms,
  VoiceModule voiceModule,
  VoiceSessionsModule voiceSessionsModule,
});

VoiceComposition composeVoice(VoiceInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final voiceProfiles = SqliteVoiceProfiles(
    database: storage.database,
    clock: clock,
  );
  final voiceGateway = VoiceGateway(
    profiles: voiceProfiles,
    tts: inputs.vendor.tts ?? const UnavailableTtsAdapter(),
    asr: inputs.vendor.asr ?? const UnavailableAsrAdapter(),
    clock: clock,
    defaultBinding: inputs.vendor.defaultVoice,
  );
  final voiceCalls = SqliteCallService(
    database: storage.database,
    clock: clock,
  );
  final callBrain = inputs.runtime == null
      ? null
      : buildCallBrain(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: inputs.statelessChat,
        );
  final callMedia = CallMediaService(
    database: storage.database,
    clock: clock,
    voice: voiceGateway,
    profiles: voiceProfiles,
    calls: voiceCalls,
    messages: inputs.messages,
    cipher: storage.cipher,
    brain: callBrain,
    vision: buildVisionUnderstanding(),
  );
  Future<String?> voiceRoomDisplayName(String accountId) async {
    final rows = await storage.database.query(
      'SELECT display_name FROM account WHERE id = ? AND disabled = 0',
      [accountId],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['display_name'];
    return value is String ? value : null;
  }

  final voiceRooms = VoiceRoomService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    voice: voiceGateway,
    messages: inputs.messages,
    displayName: voiceRoomDisplayName,
    brain: callBrain,
  );
  return (
    voiceRooms: voiceRooms,
    voiceModule: VoiceModule.explicit(
      profiles: voiceProfiles,
      gateway: voiceGateway,
      calls: voiceCalls,
      ownership: DatabaseVoiceOwnership(storage.database),
      vendorStatus: inputs.vendor.status,
    ),
    voiceSessionsModule: VoiceSessionsModule(
      callMedia: callMedia,
      rooms: voiceRooms,
      database: storage.database,
      authenticate: inputs.auth.authenticate,
      gateway: voiceGateway,
    ),
  );
}
