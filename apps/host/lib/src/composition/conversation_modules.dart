import 'package:jingyu_core/jingyu_core.dart';

import '../brain/owner_ai_direct_incoming.dart';
import '../messages/attachments.dart';
import '../messages/attachments_module.dart';
import '../messages/blind_index.dart';
import '../messages/favorite_blind_index.dart';
import '../messages/favorites.dart';
import '../messages/flash_photos.dart';
import '../messages/messages_module.dart';
import '../messages/pins.dart';
import '../messages/reactions.dart';
import '../messages/scheduled.dart';
import '../messages/search.dart';
import '../messages/sqlite_message_store.dart';
import '../moments/moments_module.dart';
import '../moments/moments_service.dart';
import '../social/combined_membership.dart';
import '../social/conversation_service.dart';
import '../social/group_tools/group_tools_module.dart';
import '../social/private_conversations.dart';
import '../social/social_module.dart';
import '../storage/sqlite_audit_log.dart';
import '../world/journey.dart';
import '../world/sqlite_avatar_registry.dart';
import '../world/sqlite_presence_service.dart';
import '../world/sqlite_space_layout_store.dart';
import '../world/world_module.dart';
import 'composition_inputs.dart';

typedef ConversationInputs = ({
  StoragePorts storage,
  Clock clock,
  String dataDir,
  AuthPorts auth,
  Future<void> Function(String conversationId, String accountId)
  onMemberRemoved,
});

typedef ConversationComposition = ({
  SqliteMessageStore messages,
  AttachmentService attachments,
  BlindIndexService blindIndex,
  ConversationService conversations,
  PrivateConversations direct,
  CombinedMembership membership,
  SqlitePresenceService presence,
  WorldJourneyService journeys,
  MessagesModule messagesModule,
  AttachmentsModule attachmentsModule,
  SocialModule socialModule,
  GroupToolsModule groupToolsModule,
  MomentsModule momentsModule,
  WorldModule worldModule,
});

/// Messages, social and world share real construction edges: conversations read
/// message history, message modules consume membership, and life consumes the
/// same world presence/journey instances. Keeping them together avoids a second
/// mutable dependency box or an artificial two-phase module lifecycle.
ConversationComposition composeConversation(ConversationInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final messages = SqliteMessageStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final ownerIncoming = OwnerAiDirectIncoming(
    database: storage.database,
    messages: messages,
  );
  final blindIndex = BlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final messageSearch = MessageSearchService(
    database: storage.database,
    store: messages,
    blind: blindIndex,
  );
  final favoriteBlindIndex = FavoriteBlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final favorites = FavoritesService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    blind: favoriteBlindIndex,
  );
  // FR-26/FR-27: encrypted moments feed. Audit rows never carry body text.
  final moments = MomentService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final attachments = AttachmentService(
    database: storage.database,
    cipher: storage.cipher,
    mediaDir: '${inputs.dataDir}/media',
    clock: clock,
  );
  final flashPhotos = FlashPhotoService(
    database: storage.database,
    cipher: storage.cipher,
    attachments: attachments,
    clock: clock,
  );
  final conversations = ConversationService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    headSeq: messages.headSeqInTransaction,
    accountExists: (tx, id) async => (await tx.query(
      'SELECT id FROM account WHERE id = ? AND disabled = 0',
      [id],
    )).isNotEmpty,
    onMemberRemoved: inputs.onMemberRemoved,
  );
  final direct = PrivateConversations(db: storage.database, clock: clock);
  final membership = CombinedMembership(
    db: storage.database,
    group: conversations,
    direct: direct,
    groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
    groupPostingHistoryInTransaction:
        conversations.firstVisibleSeqInTransaction,
  );
  final scheduledMessages = ScheduledMessageService(
    database: storage.database,
    cipher: storage.cipher,
    store: messages,
    historyAccess: membership.firstVisibleSeqInTransaction,
    attachmentCheck:
        (
          tx, {
          required ownerAccountId,
          required attachmentId,
          required conversationId,
        }) => attachments.assertSendableInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          attachmentId: attachmentId,
          conversationId: conversationId,
        ),
    clock: clock,
  );
  final pins = PinsService(
    database: storage.database,
    historyAccess: membership.firstVisibleSeqInTransaction,
    writeAudit: SqliteAuditLog.recordInTransaction,
    clock: clock,
  );
  final reactions = ReactionsService(
    database: storage.database,
    historyAccess: membership.firstVisibleSeqInTransaction,
    writeAudit: SqliteAuditLog.recordInTransaction,
    clock: clock,
  );
  final presence = SqlitePresenceService(
    database: storage.database,
    clock: clock,
  );
  final journeys = WorldJourneyService(presence: presence, clock: clock);
  return (
    messages: messages,
    attachments: attachments,
    blindIndex: blindIndex,
    conversations: conversations,
    direct: direct,
    membership: membership,
    presence: presence,
    journeys: journeys,
    messagesModule: MessagesModule(
      store: messages,
      appendIncoming: ownerIncoming.append,
      authenticate: inputs.auth.authenticate,
      scheduled: scheduledMessages,
      reactions: reactions,
      search: messageSearch,
      pins: pins,
      blind: blindIndex,
      favorites: favorites,
      attachments: attachments,
      flash: flashPhotos,
      clock: clock,
    ),
    attachmentsModule: AttachmentsModule(attachments: attachments),
    socialModule: SocialModule(
      direct: direct,
      conversations: conversations,
      database: storage.database,
      clock: clock,
    ),
    groupToolsModule: GroupToolsModule(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      accounts: inputs.auth.accounts,
      audit: storage.auditLog,
      attachments: attachments,
      mediaDir: '${inputs.dataDir}/media',
    ),
    momentsModule: MomentsModule(
      moments: moments,
      accounts: inputs.auth.accounts,
    ),
    worldModule: WorldModule(
      layouts: SqliteSpaceLayoutStore(database: storage.database, clock: clock),
      presence: presence,
      journeys: journeys,
      avatars: SqliteAvatarRegistry(database: storage.database, clock: clock),
      clock: clock,
    ),
  );
}
