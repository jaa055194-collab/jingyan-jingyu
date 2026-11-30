/// 璺敱甯搁噺銆?///
/// 鎵€鏈?HTTP 璺緞闆嗕腑鍦ㄦ澶勶紝瀹㈡埛绔笌鏈嶅姟绔兘浠庤繖閲屽彇锛岀姝㈠悇鍐欏瓧绗︿覆瀛楅潰閲忋€?/// 鐗堟湰鍓嶇紑 `/api/v1`锛氱牬鍧忔€у彉鏇村繀椤绘姮鐗堟湰锛屼笉鍏佽鍘熷湴鏀硅涔夈€?library;

/// HTTP/WS 璺敱琛ㄣ€?abstract final class Routes {
  /// 鐗堟湰鍓嶇紑銆?  static const String prefix = '/api/v1';

  /// 瀛樻椿鎺㈡祴锛堜笉闇€瑕佽璇侊級銆?  static const String health = '$prefix/health';

  /// 瀹夸富鑳藉姏涓庣増鏈€?  static const String hostInfo = '$prefix/host';

  /// 鐧诲綍锛堟崲鍙栬澶?token锛夈€?  static const String authLogin = '$prefix/auth/login';

  /// 鍒锋柊璁惧 token銆?  static const String authRefresh = '$prefix/auth/refresh';

  /// 褰撳墠璐﹀彿鐨勮澶囧垪琛ㄣ€?  static const String authDevices = '$prefix/auth/devices';

  /// 杩滅▼涓嬬嚎鏌愯澶囷細`/auth/devices/{deviceId}/revoke`銆?  static const String authDeviceRevoke =
      '$prefix/auth/devices/{deviceId}/revoke';

  /// 鍏戞崲閭€璇风爜鍒涘缓璐﹀彿銆?  static const String authInviteRedeem = '$prefix/auth/invites/redeem';

  /// Current human operator's AI accounts; no implicit friendship or profile.
  static const String ownAiAccounts = '$prefix/accounts/me/ai';

  /// A single current human operator's own AI account; logical removal only.
  static const String ownAiAccount = '$prefix/accounts/me/ai/{accountId}';

  /// Account-wide stop for local owner rule greetings, not a dispatch route.
  static const String ownerRuleGreetingStop =
      '$prefix/accounts/me/owner-rule-greetings';

  /// 绠＄悊鍛樿处鍙峰厓鏁版嵁涓庤处鍙峰垱寤恒€?  static const String adminAccounts = '$prefix/admin/accounts';
  static const String adminUsage = '$prefix/admin/usage';

  /// Administrator resets a human account's password; existing sessions are revoked.
  static const String adminAccountPasswordReset =
      '$prefix/admin/accounts/{accountId}/reset-password';

  /// Administrator disables an account; the sole administrator is protected.
  static const String adminAccountDisable =
      '$prefix/admin/accounts/{accountId}/disable';

  /// Bounded administrator audit envelopes; no entry metadata or bodies.
  static const String adminAudit = '$prefix/admin/audit';

  /// 绠＄悊鍛橀個璇风爜绠＄悊銆?  static const String adminInvites = '$prefix/admin/invites';

  /// Revoke an existing invitation by its metadata ID, never its secret code.
  static const String adminInviteRevoke =
      '$prefix/admin/invites/{inviteId}/revoke';

  /// 浼氳瘽鍒楄〃銆?  static const String conversations = '$prefix/conversations';
  static const String conversationPreferences =
      '$prefix/conversations/{conversationId}/preferences';
  static const String directConversations = '$prefix/direct-conversations';

  /// Current human's explicit ownerTextOnly consent (GET/POST/DELETE), no dispatch.
  static const String ownerAiDirectConsent =
      '$prefix/ai-profiles/{aiId}/direct-conversation';

  /// Owner-private Android transcript exchanges for the current human's own AI:
  /// GET a bounded cursor page, POST one already-produced exchange pair. This
  /// is not ordinary chat, consent, model dispatch or any other AI setting.
  static const String androidPrivateChat =
      '$prefix/ai-profiles/{aiId}/android-private-chat';

  /// Separate, default-off settings for a local rule greeting to the owner.
  static const String aiOwnerRuleGreeting =
      '$prefix/ai-profiles/{aiId}/owner-rule-greeting';

  /// Current human's owner-scoped contacts list (friends/pending/blocked).
  /// Read-only; never accepts an owner or actor from the request.
  static const String friends = '$prefix/friends';
  static const String friendState = '$prefix/friends/{accountId}';
  static const String friendRequest = '$prefix/friends/{accountId}/requests';
  static const String friendAccept = '$prefix/friends/{accountId}/accept';
  static const String friendDeny = '$prefix/friends/{accountId}/deny';
  static const String friendBlock = '$prefix/friends/{accountId}/block';

  /// Owner-scoped notifications/inbox (metadata only; currently friend invites).
  static const String notifications = '$prefix/notifications';

  /// Group owner adds an existing account after approving membership.
  static const String conversationMembers =
      '$prefix/conversations/{conversationId}/members';
  static const String groupName = '$prefix/conversations/{conversationId}/name';
  static const String groupOwner =
      '$prefix/conversations/{conversationId}/owner';
  static const String groupLeave =
      '$prefix/conversations/{conversationId}/leave';
  static const String groupMember =
      '$prefix/conversations/{conversationId}/members/{accountId}';
  static const String groupAnnouncement =
      '$prefix/conversations/{conversationId}/announcement';
  static const String groupAiWithdraw =
      '$prefix/conversations/{conversationId}/ai/{accountId}/withdraw';
  static const String groupAiSettings =
      '$prefix/conversations/{conversationId}/ai-settings';
  static const String groupAiInterval =
      '$prefix/conversations/{conversationId}/ai/{accountId}/interval';
  static const String groupAiMute =
      '$prefix/conversations/{conversationId}/ai/{accountId}/mute';

  /// Topic metadata references existing group messages; these are not send routes.
  static const String groupTopics =
      '$prefix/conversations/{conversationId}/topics';
  static const String topic = '$prefix/topics/{topicId}';
  static const String topicReferences = '$prefix/topics/{topicId}/references';

  /// 鍏ㄥ眬娑堟伅鎼滅储锛堟湇鍔＄鎸夊彲瑙佹€ц繃婊わ級銆?  static const String search = '$prefix/search';

  /// 鏀惰棌澶癸紙鏈汉绉佹湁锛夈€?  static const String favorites = '$prefix/favorites';
  static const String favorite = '$prefix/favorites/{favoriteId}';

  /// 浼氳瘽鍐呮秷鎭細`/conversations/{conversationId}/messages`銆?  static const String messages =
      '$prefix/conversations/{conversationId}/messages';

  /// Original human owner's reply-attempt metadata for an exact source message.
  static const String ownerAiReplyStatus =
      '$prefix/conversations/{conversationId}/messages/{messageId}/owner-reply';

  /// Per-device message acknowledgement for one conversation.
  static const String messageAck = '$prefix/conversations/{conversationId}/ack';

  /// Emoji reactions on one message (POST toggles, GET lists).
  static const String messageReactions =
      '$prefix/conversations/{conversationId}/messages/{messageId}/reactions';

  /// Pinned messages in one conversation (POST/DELETE one message, GET list).
  static const String messagePin =
      '$prefix/conversations/{conversationId}/messages/{messageId}/pin';
  static const String conversationPins =
      '$prefix/conversations/{conversationId}/pins';

  /// Scheduled messages for one conversation (schedule/cancel are explicit routes).
  static const String scheduledMessages =
      '$prefix/conversations/{conversationId}/scheduled-messages';
  static const String scheduledMessage =
      '$prefix/conversations/{conversationId}/scheduled-messages/{scheduledId}';

  /// Edit one of the caller's own messages; keeps encrypted prior versions.
  static const String messageEdit =
      '$prefix/conversations/{conversationId}/messages/{messageId}/edit';

  /// Admin-only read of encrypted prior versions.
  static const String messageEdits =
      '$prefix/conversations/{conversationId}/messages/{messageId}/edits';

  /// Recall one of the caller's own recent messages.
  static const String messageRecall =
      '$prefix/conversations/{conversationId}/messages/{messageId}/recall';

  /// Bounded image bytes for one visible message's own attachment (GET).
  static const String messageAttachment =
      '$prefix/conversations/{conversationId}/messages/{messageId}/attachment';

  /// Bounded M4A bytes for one visible audio message's own attachment (GET).
  static const String messageVoiceAttachment =
      '$prefix/conversations/{conversationId}/messages/{messageId}/voice-attachment';

  /// 鍗曚細璇濆樊闆嗗悓姝ワ細`/conversations/{conversationId}/sync`銆?  static const String sync = '$prefix/conversations/{conversationId}/sync';

  /// 闄勪欢涓婁紶銆?  static const String attachments = '$prefix/attachments';

  /// 鍒嗙墖涓婁紶锛氬垵濮嬪寲涓€娆′笂浼犱細璇濄€?  static const String attachmentUploads = '$prefix/attachments/uploads';

  /// Abort one pending upload owned by the caller.
  static const String attachmentUpload =
      '$prefix/attachments/uploads/{uploadId}';

  /// 涓婁紶涓€涓垎鐗囷紱[index] 浠?0 璧锋寜搴忛€掑锛屾敮鎸佹柇鐐圭画浼犮€?  static const String attachmentUploadChunk =
      '$prefix/attachments/uploads/{uploadId}/chunks/{index}';

  /// 瀹屾垚涓婁紶锛氭牎楠屽ぇ灏忎笌 sha256锛岃惤搴撳苟鎶藉彇姝ｆ枃銆?  static const String attachmentUploadComplete =
      '$prefix/attachments/uploads/{uploadId}/complete';

  /// 鍗曚釜闄勪欢鍏冩暟鎹紙鍚彲閫夎В瀵嗘鏂囷級銆?  static const String attachment = '$prefix/attachments/{attachmentId}';

  /// 璁板繂绠＄悊銆?  static const String memories = '$prefix/memories';

  /// Separate, default-off consent to use fixed owner-only reply preferences.
  static const String aiOwnerReplyPreferences =
      '$prefix/ai-profiles/{aiId}/owner-reply-preferences';

  /// Owner's manually confirmed encrypted memory notes and separate use grant.
  static const String aiOwnerMemoryNotes =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes';
  static const String aiOwnerMemoryNote =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes/{noteId}';
  static const String aiOwnerMemoryNoteSettings =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes/settings';

  /// Owner's default-off, per-AI opt-in auto chat-history memory: it captures
  /// only the owner's own authorized private chat and offers a bounded manager
  /// to view, confirm/revoke and clear captured entries. No group or third
  /// party content is ever collected.
  static const String aiOwnerAutoMemory =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory';
  static const String aiOwnerAutoMemorySettings =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/settings';
  static const String aiOwnerAutoMemoryEntry =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/{memoryId}';

  // ---- M06 璁板繂涓庨櫔浼达紙闃舵浜岋級锛氬叧浜庢垜銆佹棩璁般€佺害瀹氥€佹彁璁敹浠剁 ----

  /// FR-51銆屽叧浜庢垜銆嶆。妗堬細owner 璇诲彇/鏁翠綋淇濆瓨锛汚I 鍙兘閫氳繃 proposals 鎻愯銆?  static const String aiAboutMe = '$prefix/ai-profiles/{aiId}/about-me';
  static const String aiAboutMeHistory =
      '$prefix/ai-profiles/{aiId}/about-me/history';
  static const String aiAboutMeRollback =
      '$prefix/ai-profiles/{aiId}/about-me/rollback';
  static const String aiAboutMeProposals =
      '$prefix/ai-profiles/{aiId}/about-me/proposals';

  /// FR-52 AI 鏃ヨ锛氬垪琛ㄣ€佹墜鍔ㄧ敓鎴愬綋澶┿€佸崟鏉¤鍙栵紙owner 鑾峰悓鎰忓悗鎵嶅洖姝ｆ枃锛夈€?  static const String aiDiary = '$prefix/ai-profiles/{aiId}/diary';
  static const String aiDiaryGenerate =
      '$prefix/ai-profiles/{aiId}/diary/generate';
  static const String aiDiaryEntry = '$prefix/ai-profiles/{aiId}/diary/{entryId}';

  /// FR-53 绾﹀畾銆佹棩绋嬩笌鎻愰啋銆?  static const String aiCommitments = '$prefix/ai-profiles/{aiId}/commitments';
  static const String aiCommitmentCandidates =
      '$prefix/ai-profiles/{aiId}/commitments/candidates';
  static const String aiCommitmentReminders =
      '$prefix/ai-profiles/{aiId}/commitments/reminders';
  static const String aiCommitment =
      '$prefix/ai-profiles/{aiId}/commitments/{commitmentId}';
  static const String aiCommitmentReminderAck =
      '$prefix/ai-profiles/{aiId}/commitments/{commitmentId}/reminders/{kind}';

  /// FR-56 缁熶竴鎻愯鏀朵欢绠憋紙寰呭喅浜嬮」鑱氬悎涓庨€愭潯瑁佸喅锛夈€?  static const String aiProposalInbox =
      '$prefix/ai-profiles/{aiId}/proposal-inbox';
  static const String aiProposalInboxItem =
      '$prefix/ai-profiles/{aiId}/proposal-inbox/{itemId}';


  /// Separate, default-off settings for a model-driven proactive message to the
  /// owner's own private chat; unlike the fixed rule greeting this invokes the
  /// model under the B3 budget and sends a generated short message.
  static const String aiOwnerModelProactive =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive';
  static const String ownerModelProactiveStop =
      '$prefix/accounts/me/owner-model-proactive';

  /// 妯″瀷鎺ュ叆閰嶇疆銆?  static const String modelProviders = '$prefix/model-providers';
  static const String modelProvider = '$prefix/model-providers/{providerId}';

  /// Saved provider model catalog discovery; normal body limits, no chat.
  static const String modelProviderModels =
      '$prefix/model-providers/{providerId}/models';
  static const String aiProfileRegister = '$prefix/ai-profiles/register';
  static const String aiProfile = '$prefix/ai-profiles/{aiId}';
  static const String aiBindings = '$prefix/ai-profiles/{aiId}/bindings';
  static const String aiBinding =
      '$prefix/ai-profiles/{aiId}/bindings/{capability}';
  static const String aiBudget = '$prefix/ai-profiles/{aiId}/budget';
  static const String aiUsage = '$prefix/ai-profiles/{aiId}/usage';
  static const String aiUsageTrend = '$prefix/ai-profiles/{aiId}/usage/trend';

  /// Current operator's explicit L0-L4 configuration, not reply authorization.
  static const String aiSocialLevel = '$prefix/ai-profiles/{aiId}/social-level';

  /// Owner-scoped S1 padding and human pacing switches for the owner's own AI
  /// automatic private-chat replies (FR-46). GET reads, PUT compare-and-sets.
  static const String aiBrainLiveness =
      '$prefix/ai-profiles/{aiId}/liveness';

  /// Read-only current life state plus the recent rule heartbeat log (FR-42).
  /// It is an expression surface for clients; it never starts model work and no
  /// client-provided owner/AI value is trusted.
  static const String aiLife = '$prefix/ai-profiles/{aiId}/life';

  /// Explicit owner persona initialization and CAS-based configuration.
  static const String aiPersona = '$prefix/ai-profiles/{aiId}/persona';
  static const String aiPersonaInitialize =
      '$prefix/ai-profiles/{aiId}/persona/initialize';
  static const String aiPersonaLock = '$prefix/ai-profiles/{aiId}/persona/lock';

  /// Current operator's bounded change history and full-snapshot restoration.
  static const String aiPersonaHistory =
      '$prefix/ai-profiles/{aiId}/persona/history';
  static const String aiPersonaRevert =
      '$prefix/ai-profiles/{aiId}/persona/revert';

  // ===== 闃舵浜旓細浜烘牸妗嗘灦 v2.1锛堜粎杩藉姞锛?====
  /// 鍥炰笉鍥炵瓥鐣ワ紙persona card `reply.policy`锛夛細GET 璇诲彇锛孭UT CAS 鍐欏叆銆?  static const String aiReplyPolicy = '$prefix/ai-profiles/{aiId}/reply-policy';

  /// 濂圭暐杩囩殑娑堟伅锛坖udge 妯″紡涓嬬殑鍙璁板綍锛夛細GET 鍒楄〃锛孌ELETE 娓呯┖銆?  static const String aiSkippedMessages =
      '$prefix/ai-profiles/{aiId}/skipped-messages';

  /// 濂逛細鑷繁鏀逛富鍔ㄦ秷鎭缃細鏈€杩戝彉鏇村巻鍙蹭笌涓€閿敼鍥炪€?  static const String aiOwnerModelProactiveHistory =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive/history';
  static const String aiOwnerModelProactiveRevert =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive/revert';

  /// 濂圭殑鏃ュ父锛氫粖鏃ユ棩绋嬨€佹寜闇€琛ョ粏鑺傘€?  static const String aiLifePlan = '$prefix/ai-profiles/{aiId}/life/plan';
  static const String aiLifeDetail = '$prefix/ai-profiles/{aiId}/life/detail';

  /// 鏈満灏忔ā鍨嬶細鐘舵€併€佺櫥璁?鏇存崲銆佸垏鎹㈢粦瀹氥€佸嵏杞藉洖閫€銆?  static const String modelProviderLocal = '$prefix/model-providers/local';
  static const String modelProviderLocalStatus =
      '$prefix/model-providers/local/status';
  static const String modelProviderLocalSetup =
      '$prefix/model-providers/local/setup';
  static const String modelProviderLocalSwitch =
      '$prefix/model-providers/local/switch';

  /// WebSocket 闀胯繛鎺ワ紙閫氱煡涓庡疄鏃朵簨浠讹級銆?  static const String stream = '$prefix/stream';

  // ---- M08 voice锛氶煶鑹叉。妗堛€佺煭鏈熻瘯鍚エ鎹笌 1v1 閫氳瘽 ----

  /// 鏌?AI 鐨勯煶鑹叉。妗堬紙GET 璇诲彇锛夈€?  static const String aiVoiceProfile =
      '$prefix/ai-profiles/{aiId}/voice-profile';

  /// 鏌?AI 鐨勭煭鏈熻瘯鍚?鍚堟垚浼氳瘽绁ㄦ嵁锛圥OST 绛惧彂锛? 鍒嗛挓鏈夋晥锛夈€?  static const String aiVoiceTicket = '$prefix/ai-profiles/{aiId}/voice-ticket';

  /// 鍒涘缓 1v1 閫氳瘽锛圥OST锛夈€?  static const String voiceCalls = '$prefix/voice/calls';

  /// 閫氳瘽鍒楄〃锛圙ET锛夛細褰撳墠璐﹀彿鍙閫氳瘽鍏冩暟鎹€備笌 [voiceCalls] 鍚岃矾寰勶紝鎸夋柟娉曞尯鍒嗐€?  static const String voiceCallList = '$prefix/voice/calls';

  /// 鍗曢€氶€氳瘽鐨勭姸鎬侊紙GET锛夈€?  static const String voiceCall = '$prefix/voice/calls/{callId}';

  /// 搴旂瓟閫氳瘽锛圥OST锛夈€?  static const String voiceCallAnswer = '$prefix/voice/calls/{callId}/answer';

  /// 缁撴潫閫氳瘽锛圥OST锛夈€?  static const String voiceCallEnd = '$prefix/voice/calls/{callId}/end';

  /// 鎵撴柇褰撳墠鍙戣█锛圥OST锛夛細鍙栨秷 LLM銆佹竻 TTS 闃熷垪銆佸仠鎾苟鏍囪鎴柇銆?  static const String voiceCallInterrupt =
      '$prefix/voice/calls/{callId}/interrupt';

  /// 褰撳墠璐﹀彿鐨勬煇娈垫湰浜?AI 绉佽亰锛氱敤璇?AI 鍥哄畾闊宠壊鏈楄涓€娈垫枃鏈紙POST锛夈€?  ///
  /// 瀹夸富鎸?`conversationId` 瑙ｆ瀽鍑哄凡鎺堟潈鐨?AI 妗ｆ涓庢湇鍔＄闊宠壊妗ｆ锛屽鎴风
  /// 鍙嬁鍒版湁鐣岄煶棰戝瓧鑺傦紝姘镐笉鎺ヨЕ鍘傚晢 key锛團R-30/31銆丯FR-06锛夈€?  static const String conversationAiVoice =
      '$prefix/conversations/{conversationId}/ai-voice';

  /// 褰撳墠璐﹀彿鐨勮闊宠浆鍐欙紙POST锛夛細涓婁紶鏈夌晫 WAV/PCM 闊抽锛岃繑鍥炶瘑鍒枃鏈€?  ///
  /// 澶嶇敤鏈満閰嶇疆鐨?ASR 鍘傚晢锛涗笉钀界洏鍘熷闊抽銆佷笉鍥炴樉鍘傚晢鍑嵁锛團R-30锛夈€?  static const String voiceTranscription = '$prefix/voice/transcription';

  /// 鏈満璇煶鍘傚晢閰嶇疆鐘舵€侊紙GET锛夛細鍙繑鍥炴槸鍚﹀彲鐢ㄤ笌鍥哄畾鏍囩锛屼笉鍚瘑閽ャ€?  static const String voiceVendorStatus = '$prefix/voice/vendor-status';

  // ===== M10 world锛氳鍖?鎴块棿/褰㈣薄锛堜粎杩藉姞锛?=====

  /// 鎴块棿甯冨眬锛欸ET 璇诲彇 / PUT 淇濆瓨锛堝甫 expectedVersion 鐨?CAS锛夈€?  static const String worldSpaceLayout =
      '$prefix/world/spaces/{spaceId}/layout';

  /// 鏌愮┖闂村綋鍓?presence 浣嶇疆蹇収锛?鈥?Hz 涓嬪彂鐢卞鎴风杞/鎺ㄩ€侊級銆?  static const String worldSpacePresence =
      '$prefix/world/spaces/{spaceId}/presence';

  /// 鍙戣捣鎷滆锛坴isitorId 鍙栬嚜璁よ瘉涓讳綋锛沚ody 鍚?hostOwnerId/location/閭€璇?token锛夈€?  static const String worldVisits = '$prefix/world/visits';

  /// 缁撴潫鎷滆銆?  static const String worldVisitEnd = '$prefix/world/visits/{visitId}/end';

  /// 瀵昏矾瓒呮椂/鍗′綇鍥炶嚜瀹躲€?  static const String worldVisitTimeout =
      '$prefix/world/visits/{visitId}/timeout';

  /// 涓讳汉缁欒瀹㈠彂瀹ゅ唴閭€璇凤紝杩斿洖涓€娆℃€?token銆?  static const String worldSpaceInvitations =
      '$prefix/world/spaces/{spaceId}/invitations';

  /// 褰㈣薄锛欸ET 鍒楄〃 / POST 鐧昏銆?  static const String worldAvatars = '$prefix/world/avatars';

  /// 鍚敤锛堝垏鎹級鏌愬舰璞°€?  static const String worldAvatarEnable =
      '$prefix/world/avatars/{avatarId}/enable';

  /// 褰撳墠鍚敤褰㈣薄鐨?model_id + profile_rev 骞挎挱銆?  static const String worldAvatarActive = '$prefix/world/avatars/active';

  // ---------------------------------------------------------------------------
  // M12 lifecycle锛堟湰鍒囩墖杩藉姞锛涘彧鏂板甯搁噺锛屼笉鏀规棦鏈夎矾寰勶級
  // ---------------------------------------------------------------------------

  /// 褰撳墠璐﹀彿鐨勯厤棰濈敤閲忎笌纾佺洏鐘舵€併€?  static const String lifecycleQuota = '$prefix/lifecycle/quota';

  /// 涓婁紶棰勬锛氶厤棰?纾佺洏璇勪及骞跺崰鐢ㄤ竴涓苟鍙戜笂浼犲悕棰濓紙杩斿洖 permitId锛夈€?  static const String lifecycleUploadPreview =
      '$prefix/lifecycle/uploads/preview';

  /// 涓婁紶璁扮敤閲忥細閲婃斁棰勬鍗犵敤鐨勫悕棰濆苟绱姞宸茬敤瀛楄妭銆?  static const String lifecycleUploadCommit =
      '$prefix/lifecycle/uploads/commit';

  /// 瀵煎嚭褰撳墠璐﹀彿鏁版嵁锛圝SON 瀵煎嚭鍐呭锛涙枃浠舵祦鎺ュ彛鍙楅檺鏃剁殑鏇夸唬锛夈€?  static const String lifecycleExport = '$prefix/lifecycle/export';

  /// 瀵煎叆鍒板綋鍓嶈处鍙凤紙浠呬汉鏍?/ 浜烘牸 + 鑱婂ぉ璁板綍锛夈€?  static const String lifecycleImport = '$prefix/lifecycle/import';

  /// 绂诲紑鍓嶅璞℃竻鐐癸紙褰撳墠璐﹀彿锛夈€?  static const String lifecycleDepartureSurvey =
      '$prefix/lifecycle/departure/survey';

  /// 绂诲紑骞剁敓鎴愬垹闄ゅ洖鎵э紙褰撳墠璐﹀彿锛夈€?  static const String lifecycleDepartureReceipt = '$prefix/lifecycle/departure';

  /// 娓呯悊绛栫暐鍙棰勮锛堝綋鍓嶈处鍙凤紱灏嗘彁閱?灏嗚繃鏈熷璞¤鏁帮紝涓嶆墽琛屽垹闄わ級銆?  static const String lifecycleCleanupPreview =
      '$prefix/lifecycle/cleanup/preview';

  /// Owner-only consent for report scopes and radio generation.
  static const String creativeOwnerConsent =
      '$prefix/creative/authorizations/{aiId}';

  /// CR-03 鍏崇郴鍛ㄦ姤/骞存姤锛堟湰浜哄彧璇伙紝鎸?owner 杩囨护锛夈€?  static const String creativeReports = '$prefix/creative/reports';
  static const String creativeReport =
      '$prefix/creative/reports/{aiId}/{kind}/{periodKey}';

  /// CR-07 娣卞鐢靛彴锛堟湰浜哄彧璇伙紝鎸?owner 杩囨护锛夈€?  static const String creativeRadio = '$prefix/creative/radio';
  static const String creativeRadioEpisode =
      '$prefix/creative/radio/{aiId}/{dateKey}';

  // ---------------------------------------------------------------------------
  // CR-02 鏃堕棿鑳跺泭锛堟湰浜虹鏈夛紱姝ｆ枃鍔犲瘑锛屽埌鏈熷墠浠讳綍璺緞閮戒笉鍙锛?  // ---------------------------------------------------------------------------

  /// 褰撳墠璐﹀彿鐨勬椂闂磋兌鍥婂垪琛紙GET锛変笌鏂板缓鑳跺泭锛圥OST锛夈€?  /// 鍒楄〃鍙惈 id/鐩爣 AI/寮€鍚椂闂?鐘舵€?鍒涘缓鏃堕棿锛屼笉鍚鏂囥€?  static const String timeCapsules = '$prefix/time-capsules';

  /// 鍙栨秷鏌愪釜鏈埌鏈熴€佹湭鎶曢€掔殑鏈汉鑳跺泭锛圖ELETE锛夈€?  static const String timeCapsule = '$prefix/time-capsules/{capsuleId}';

  /// 浠呭湪鏈嶅姟绔椂閽熷凡鍒板紑鍚椂闂村悗瑙ｅ瘑杩斿洖姝ｆ枃锛圙ET锛屾湰浜猴級銆?  static const String timeCapsuleContent =
      '$prefix/time-capsules/{capsuleId}/content';

  // ---- M路鏈嬪弸鍦堬紙FR-26/FR-27锛夛細鍔ㄦ€佷俊鎭祦涓庝簰鍔?----

  /// 鍔ㄦ€佷俊鎭祦锛欸ET 鎷夊彇锛坅fterSeq/limit/topic 鍙€夛級+ POST 鍙戝竷銆?  static const String moments = '$prefix/moments';

  /// 鍗曟潯鍔ㄦ€侊細DELETE 鍒犻櫎鏈汉鍔ㄦ€併€?  static const String moment = '$prefix/moments/{momentId}';

  /// 鐐硅禐锛歅OST 鐐硅禐 / DELETE 鍙栨秷锛堝潎骞傜瓑锛夈€?  static const String momentLikes = '$prefix/moments/{momentId}/likes';

  /// 璇勮锛欸ET 鍒楀嚭鍙璇勮 / POST 鍙戣〃銆?  static const String momentComments = '$prefix/moments/{momentId}/comments';

  /// 鍗曟潯璇勮锛欴ELETE 浠呰瘎璁烘湰浜哄彲鍒犮€?  static const String momentComment =
      '$prefix/moments/{momentId}/comments/{commentId}';

  // ---- CR-06 鍏卞悓鐩爣锛堟瘡鏃ヤ範鎯墦鍗★紝浠呰拷鍔狅級----

  /// 褰撳墠浜虹被绠＄悊鐨勭洰鏍囧垪琛紙鏈汉 + 鏈汉鍚嶄笅 AI锛涘惈瀛樻。锛夈€?  static const String goals = '$prefix/goals';

  /// 鍗曚釜鐩爣锛歅ATCH 淇敼鏍囬/澶囨敞鎴栧綊妗ｇ姸鎬侊紙涓嶅垹闄ゅ巻鍙诧級銆?  static const String goal = '$prefix/goals/{goalId}';

  /// 鐩爣鐨勫綋鏃ユ墦鍗★細POST 鎵撳崱锛堝悓鏃ュ箓绛夛級/ DELETE 鎾ら攢褰撴棩鎵撳崱銆?  /// 鏃ユ湡鍙敱瀹夸富鐢ㄦ湇鍔＄ clock + 鐩爣鏄惧紡 UTC offset 璁＄畻锛屽鎴风涓嶄紶銆?  static const String goalChecks = '$prefix/goals/{goalId}/checks';

  // ---------------------------------------------------------------------------
  // M08 闃舵涓冿細璇煶涓庨€氳瘽瀹屾暣鍖栵紙浠呰拷鍔狅紱涓嶆敼鏃㈡湁璺緞/璇箟锛?  // ---------------------------------------------------------------------------

  /// 闊宠壊宸ヤ綔鍙板啓鍏ワ細POST 鍒涘缓妗ｆ骞剁珛鍗虫縺娲伙紙涓?GET 妗ｆ鍚岃矾寰勩€佹寜鏂规硶鍖哄垎锛夈€?  static const String aiVoiceProfileHistory =
      '$prefix/ai-profiles/{aiId}/voice-profile/history';

  /// 鐧昏鏂板弬鏁帮紙鍙ヨ竟鐣屽墠涓嶇敓鏁堬級銆?  static const String aiVoiceProfileParams =
      '$prefix/ai-profiles/{aiId}/voice-profile/params';

  /// 鎶婂緟鐢熸晥鍙傛暟鎻愬崌涓哄綋鍓?revision锛堝彞杈圭晫锛夈€?  static const String aiVoiceProfileApply =
      '$prefix/ai-profiles/{aiId}/voice-profile/apply';

  /// 鍥炴粴鍒板巻鍙?revision锛堝悓鏍峰彧鍦ㄥ彞杈圭晫鐢熸晥锛夈€?  static const String aiVoiceProfileRollback =
      '$prefix/ai-profiles/{aiId}/voice-profile/rollback';

  /// 璇?AI 鐨勫悓鎰忓０鏄庤褰曪紙鍒犻櫎妗ｆ鍚庝粛鍙锛夈€?  static const String aiVoiceProfileConsents =
      '$prefix/ai-profiles/{aiId}/voice-profile/consents';

  /// 瀵煎叆鏍锋湰鐨勮川妫€鍏冩暟鎹櫥璁帮紙涓嶄繚瀛橀煶棰戞槑鏂囷級銆?  static const String aiVoiceProfileSamples =
      '$prefix/ai-profiles/{aiId}/voice-profile/samples';

  /// 宸ヤ綔鍙拌瘯鍚?A-B锛氱敤褰撳墠鎴栧緟鐢熸晥 revision 鍚堟垚涓€娈垫枃鏈紝浠呰繑鍥炴湁鐣岄煶棰戝瓧鑺傘€?  static const String aiVoiceProfilePreview =
      '$prefix/ai-profiles/{aiId}/voice-profile/preview';

  /// 褰撳墠璐﹀彿鍙粦瀹氱殑鍘傚晢闊宠壊鐩綍锛涘巶鍟嗕笉鎻愪緵鐩綍鏃惰瘹瀹炶繑鍥?unavailable銆?  static const String voiceAccountVoices = '$prefix/voice/account-voices';

  /// 1v1 閫氳瘽瀹炴椂濯掍綋浼氳瘽锛圵ebSocket upgrade锛汢earer 璁よ瘉 + 閫氳瘽褰掑睘鏍￠獙锛夈€?  static const String voiceCallStream = '$prefix/voice/calls/{callId}/stream';

  /// 鏌愭 1v1 浼氳瘽鑳藉惁鍙戣捣璇煶閫氳瘽锛氳繑鍥炶浼氳瘽瀵瑰簲鐨勬湰浜?AI锛坧rofile id 涓?  /// account id锛夈€備粎 owner鈫旀湰浜?AI 鐨?canonical 绉佽亰鍙В鏋愶紝鍏跺畠 404銆?  static const String voiceCallTarget =
      '$prefix/conversations/{conversationId}/voice-call-target';

  /// 缇よ闊虫埧鐘舵€侊紙GET锛氭槸鍚︽寕璧枫€佸弬涓庤€呫€丄I 鏃佸惉寮€鍏筹級銆?  static const String voiceRoom = '$prefix/conversations/{conversationId}/voice-room';

  /// 缇よ闊虫埧瀹炴椂浼氳瘽锛圵ebSocket upgrade锛涙垚鍛樻牎楠岋級銆?  static const String voiceRoomStream =
      '$prefix/conversations/{conversationId}/voice-room/stream';

  /// 缇よ闊虫埧 AI 鏃佸惉鍊欓€夛紙GET 鍒楄〃锛汸OST 瑁佸喅鍗曟潯锛夈€?  static const String voiceRoomCandidates =
      '$prefix/conversations/{conversationId}/voice-room/candidates';

  /// 鍗曟潯鏃佸惉鍊欓€夛細POST `{action:'confirm'|'discard'}`銆?  static const String voiceRoomCandidate =
      '$prefix/conversations/{conversationId}/voice-room/candidates/{candidateId}';

  /// 缇よ闊虫埧鐐瑰悕 AI 鍙備笌锛圥OST `{text}`锛夈€?  static const String voiceRoomAiPrompt =
      '$prefix/conversations/{conversationId}/voice-room/ai-prompt';
  // 闃舵鍏細缇ゅ崗浣滃伐鍏凤紙FR-24锛涗粎杩藉姞锛屼笉鏀规棦鏈夎矾寰勶級
  // ---------------------------------------------------------------------------

  /// 缇ゆ姇绁細GET 鍒楄〃 / POST 鏂板缓銆?  static const String groupPolls =
      '$prefix/conversations/{conversationId}/polls';

  /// 鍗曚釜鎶曠エ锛欸ET 璇︽儏涓庣粨鏋滐紙鍚湰浜烘姇绁級銆?  static const String groupPoll =
      '$prefix/conversations/{conversationId}/polls/{pollId}';

  /// 鏈汉鎶曠エ锛歅OST 鎶曠エ锛堝凡鎶曞垯鏇挎崲锛? DELETE 鎾ら攢鏈汉鎶曠エ銆?  static const String groupPollVotes =
      '$prefix/conversations/{conversationId}/polls/{pollId}/votes';

  /// 缇ゆ帴榫欙細GET 鍒楄〃 / POST 鏂板缓銆?  static const String groupChains =
      '$prefix/conversations/{conversationId}/chains';

  /// 鍗曚釜鎺ラ緳锛欸ET 璇︽儏锛堝惈鏉＄洰锛? PATCH 鍏抽棴 / DELETE 浠呭垱寤鸿€呮垨缇や富銆?  static const String groupChain =
      '$prefix/conversations/{conversationId}/chains/{chainId}';

  /// 鎺ラ緳鏉＄洰锛歅OST 杩藉姞鎴栨浛鎹㈡湰浜虹殑涓€鏉?/ DELETE 鎾ら攢鏈汉鏉＄洰銆?  static const String groupChainEntries =
      '$prefix/conversations/{conversationId}/chains/{chainId}/entries';

  /// 缇ゅ緟鍔烇細GET 鍒楄〃 / POST 鏂板缓銆?  static const String groupTodos =
      '$prefix/conversations/{conversationId}/todos';

  /// 鍗曚釜寰呭姙锛歅ATCH 鐘舵€侊紙浠讳綍鎴愬憳锛? DELETE 浠呭垱寤鸿€呮垨缇や富銆?  static const String groupTodo =
      '$prefix/conversations/{conversationId}/todos/{todoId}';

  /// 缇ょ浉鍐岋細GET 鍒楄〃 / POST 鐧昏涓€寮犳湰浜哄凡涓婁紶鐨勫浘鐗囬檮浠躲€?  static const String groupAlbum =
      '$prefix/conversations/{conversationId}/album';

  /// 鍗曞紶鐩稿唽鏉＄洰锛欴ELETE 浠呬笂浼犺€呮垨缇や富锛堣繛鍚岄檮浠讹級銆?  static const String groupAlbumItem =
      '$prefix/conversations/{conversationId}/album/{itemId}';

  /// 鐩稿唽鍥剧墖瀛楄妭锛堟湁鐣?base64 JSON锛屼粎褰撳墠鎴愬憳锛夈€?  static const String groupAlbumItemImage =
      '$prefix/conversations/{conversationId}/album/{itemId}/image';

  /// 缇ゆ枃浠讹細GET 鍒楄〃 / POST 鐧昏涓€涓湰浜哄凡涓婁紶鐨勬枃浠堕檮浠躲€?  static const String groupFiles =
      '$prefix/conversations/{conversationId}/files';

  /// 鍗曚釜缇ゆ枃浠讹細DELETE 浠呬笂浼犺€呮垨缇や富锛堣繛鍚岄檮浠讹級銆?  static const String groupFile =
      '$prefix/conversations/{conversationId}/files/{fileId}';

  /// 缇ゆ枃浠跺唴瀹癸紙鏈夌晫 base64 JSON锛屼粎褰撳墠鎴愬憳锛夈€?  static const String groupFileContent =
      '$prefix/conversations/{conversationId}/files/{fileId}/content';

  /// 缇ゆ棩鍘嗭細GET 鍒楄〃锛堝彲閫?from/to锛? POST 鏂板缓銆?  static const String groupCalendar =
      '$prefix/conversations/{conversationId}/calendar';

  /// 鍗曚釜缇ゆ棩鍘嗕簨浠讹細DELETE 浠呭垱寤鸿€呮垨缇や富銆?  static const String groupCalendarEvent =
      '$prefix/conversations/{conversationId}/calendar/{eventId}';

  // ---------------------------------------------------------------------------
  // 闃舵鍏細闂収锛團R-20 / 鍐崇瓥 C-6锛汚ndroid-only锛涗粎杩藉姞锛?  // ---------------------------------------------------------------------------

  /// 鎵撳紑涓€鏉￠棯鐓э細POST锛岃繑鍥?5 绉掑唴鏈夋晥鐨勬湁鐣屽浘鐗囧瓧鑺傦紱姣忎釜鏌ョ湅鑰呬竴娆°€?  static const String messageFlashPhoto =
      '$prefix/conversations/{conversationId}/messages/{messageId}/flash';

  /// 鍦ㄥ綋鍓嶆煡鐪嬭€呭閿€姣佷竴鏉″凡鎵撳紑鐨勯棯鐓э細POST锛堝箓绛夛級銆傛墦寮€ 5 绉掑悗鏈嶅姟绔?  /// 涔熻嚜鍔ㄨ涓哄凡閿€姣侊紱閿€姣佸悗璇ユ煡鐪嬭€呯殑宸泦鍚屾涓嶅啀杩斿洖杩欐潯娑堟伅銆?  static const String messageFlashPhotoConsume =
      '$prefix/conversations/{conversationId}/messages/{messageId}/flash/consume';
}
