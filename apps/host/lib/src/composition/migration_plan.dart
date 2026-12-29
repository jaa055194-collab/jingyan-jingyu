import '../accounts/accounts_migrations.dart';
import '../agent_history/agent_history_migrations.dart';
import '../agent_execution/agent_execution_migrations.dart';
import '../ai/companion/companion_commitment_reschedule_migration.dart';
import '../ai/companion/companion_migrations.dart';
import '../ai/companion/owner_about_me_context_migration.dart';
import '../ai/companion/owner_diary_material_migration.dart';
import '../ai/history/owner_history_backfill_migration.dart';
import '../ai/image/image_vision_migrations.dart';
import '../ai/noreply/owner_noreply_migration.dart';
import '../ai/meme/owner_meme_library_migration.dart';
import '../ai/organism/organism_memory_migration.dart';
import '../ai/organism/organism_preference_migrations.dart';
import '../ai/organism/organism_proactive_migrations.dart';
import '../ai/organism/organism_migrations.dart';
import '../ai/organism/organism_state_migrations.dart';
import '../ai/life/life_migrations.dart';
import '../ai/life/life_persona_sync_migration.dart';
import '../ai/life/life_scheduler_migration.dart';
import '../ai/life/life_small_things_migration.dart';
import '../ai/life/owner_model_proactive_history_migration.dart';
import '../ai/life/owner_model_proactive_migration.dart';
import '../ai/life/owner_rule_greeting_migration.dart';
import '../ai/life/proactive_slot_migrations.dart';
import '../ai/life/proactive_timezone_migrations.dart';
import '../ai/life/proactive_unblock_migration.dart';
import '../ai/memory/memory_migrations.dart';
import '../ai/memory/memory_recall_migrations.dart';
import '../ai/memory/owner_auto_memory_migration.dart';
import '../ai/memory/owner_history_context_migration.dart';
import '../ai/memory/owner_memory_notes_migration.dart';
import '../ai/memory/owner_recall_authorization_migration.dart';
import '../ai/memory/owner_recall_preset_migration.dart';
import '../ai/memory/owner_reply_preferences_migration.dart';
import '../ai/memory/semantic_memory_migration.dart';
import '../ai/summary/conversation_summary_migration.dart';
import '../ai/persona/persona_migrations.dart';
import '../ai/social_level/social_level_migrations.dart';
import '../android_private_chat/android_private_chat_links_migration.dart';
import '../android_private_chat/android_private_chat_migration.dart';
import '../brain/brain_migrations.dart';
import '../brain/owner_ai_direct_source_migration.dart';
import '../brain/owner_reply_attempts_migration.dart';
import '../creative/canvas/canvas_migrations.dart';
import '../creative/capsules/time_capsules_migration.dart';
import '../creative/creative_migrations.dart';
import '../creative/gifts/gifts_migrations.dart';
import '../creative/goals/goal_migrations.dart';
import '../creative/hosting/hosting_migrations.dart';
import '../creative/mood/mood_migrations.dart';
import '../creative/museum/museum_migrations.dart';
import '../creative/sticky/sticky_migrations.dart';
import '../creative/theater/theater_migrations.dart';
import '../creative/voicemail/voicemail_migrations.dart';
import '../documents/document_migrations.dart';
import '../documents/document_delivery_migrations.dart';
import '../lifecycle/lifecycle_migrations.dart';
import '../lifecycle/backup_migrations.dart';
import '../lifecycle/import_package_migrations.dart';
import '../lifecycle/quota_migrations.dart';
import '../lifecycle/reclaim_migrations.dart';
import '../messages/flash_migrations.dart';
import '../messages/message_seq_gap_migrations.dart';
import '../messages/messages_migrations.dart';
import '../models/ai_identity.dart';
import '../models/binding_migrations.dart';
import '../models/budget_timezone_migration.dart';
import '../models/models_migrations.dart';
import '../models/usage_accounting_migrations.dart';
import '../models/usage_migrations.dart';
import '../moments/moments_migration.dart';
import '../push/push_migrations.dart';
import '../references/my_attachments_migrations.dart';
import '../references/reference_migrations.dart';
import '../social/conversation_preferences_migration.dart';
import '../social/friendship_migrations.dart';
import '../social/group_ai_migrations.dart';
import '../social/group_tools/group_calendar_migrations.dart';
import '../social/group_tools/group_collab_migrations.dart';
import '../social/group_tools/group_media_migrations.dart';
import '../social/owner_ai_direct_migration.dart';
import '../social/private_conversation_migration.dart';
import '../social/social_migrations.dart';
import '../social/topic_migrations.dart';
import '../storage/delete_watermark_migration.dart';
import '../storage/durable_task_migrations.dart';
import '../storage/migrations.dart';
import '../storage/upgrade_migrations.dart';
import '../voice/voice_migrations.dart';
import '../world/world_migrations.dart';

/// The single ordered migration manifest used by the default host. Domain
/// composers must not reorder or append to this published plan independently.
List<Migration> defaultMigrationPlan() => <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  flashPhotoMigration,
  ownerReplyAttemptsMigration,
  ownerAiDirectSourceMigration,
  ...socialMigrations,
  ...groupCollabMigrations,
  ...groupCalendarMigrations,
  ...groupMediaMigrations,
  friendshipMigration,
  privateConversationMigration,
  groupAiMigration,
  topicMigration,
  conversationPreferencesMigration,
  ownerAiDirectMigration,
  momentsMigration,
  momentsIdempotencyMigration,
  ...modelsMigrations,
  aiIdentityMigration,
  ownerAiProfileInvalidationMigration,
  bindingMigration,
  ...usageMigrations,
  budgetTimezoneMigration,
  ...personaMigrations,
  ...lifeMigrations,
  lifeSchedulerMigration,
  lifeSmallThingsMigration,
  ownerModelProactiveHistoryMigration,
  socialLevelMigration,
  ownerReplyPreferencesMigration,
  ownerRuleGreetingMigration,
  ownerMemoryNotesMigration,
  ...memoryMigrations,
  ...memoryRecallMigrations,
  ownerAutoMemoryMigration,
  ownerModelProactiveMigration,
  companionMigration,
  companionDiaryIllustrationMigration,
  companionImageApprovalsMigration,
  ownerAboutMeContextMigration,
  ...ownerHistoryContextMigrations,
  momentsImageMigration,
  momentsSeqRepairMigration,
  semanticMemoryMigration,
  ownerHistoryBackfillMigration,
  ...imageVisionMigrations,
  ownerRecallAuthorizationMigration,
  ownerRecallPresetMigration,
  ownerDiaryMaterialMigration,
  conversationSummaryMigration,
  ownerNoReplyMigration,
  ownerMemeLibraryMigration,
  androidPrivateChatMigration,
  androidPrivateChatLinksMigration,
  deleteWatermarkMigration,
  ...brainMigrations,
  lifePersonaSyncMigration,
  ...creativeMigrations,
  timeCapsulesMigration,
  goalMigration,
  stickyNoteMigration,
  canvasMigration,
  voicemailMigration,
  moodMigration,
  hostingMigration,
  giftsMigration,
  museumMigration,
  theaterMigration,
  ...voiceMigrations,
  ...worldMigrations,
  ...lifecycleMigrations,
  ...agentMigrations,
  ...upgradeMigrations,
  ...durableTaskMigrations,
  ...referenceMigrations,
  ...messageSeqGapMigrations,
  agentWritebackMigration,
  proactiveSlotMigration,
  proactiveUnblockMigration,
  ownerAiTimeZoneMigration,
  proactiveOccurrenceMigration,
  agentScheduleGenerationMigration,
  usageAccountingMigration,
  documentLibraryMigration,
  documentDeliveryMigration,
  ...pushMigrations,
  ...quotaMigrations,
  ...reclaimMigrations,
  ...myAttachmentsMigrations,
  companionCommitmentRescheduleMigration,
  organismMigration,
  importPackageMigrations,
  ...backupMigrations,
  agentExecutionMigration,
  organismMemoryMigration,
  organismProactiveReasonMigration,
  organismPreferenceIncrementMigration,
  // 有机体 O6（集成·装配、存储、撤权与迁移）：1338，仅追加。
  organismStateMigration,
];
