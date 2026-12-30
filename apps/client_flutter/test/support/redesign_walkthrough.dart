// Standalone synthetic walkthrough. Use only with a separate test application
// ID or a widget capture. Nothing in the production entry point imports this.
import 'dart:typed_data';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/peer_identity.dart';
import 'package:client_flutter/features/moments/moments_offline.dart';
import 'package:client_flutter/features/profile/profile_preferences.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

void main() => runApp(WhaleChatApp(model: WalkthroughModel()));

const _me = 'sample-owner';
const _partner = 'sample-partner';
const _thread = 'sample-companion';

class _MemoryStore implements ClientPersistence {
  Map<String, Object?> _data = {};
  @override
  Future<Map<String, Object?>> read() async => Map.of(_data);
  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    _data = Map.of(snapshot);
  }
}

/// The shell requires a ClientRuntime to attach MomentsScreen. This fixture
/// never initializes the platform runtime, signs in, or creates a transport.
class WalkthroughModel extends ClientRuntime {
  WalkthroughModel() {
    storage = _MemoryStore();
    _moments = _WalkthroughMoments(storage);
    preferences.addAll({
      profileDisplayNamePreferenceKey: '小满',
      profileSignaturePreferenceKey: '在散步和日落之间，慢慢收集生活。',
      'theme': 'light',
    });
    final now = DateTime.now();
    void add(
      String id,
      String title,
      List<(String, bool, int)> lines, {
      String? peer,
      int unread = 0,
    }) {
      final rows = [
        for (final (index, line) in lines.indexed)
          ShellMessage(
            id: 'sample-$id-$index',
            text: line.$1,
            copyText: line.$1,
            outgoing: line.$2,
            sentAt: now.subtract(Duration(minutes: line.$3)),
            senderOwnedAi: peer == _partner && !line.$2,
          ),
      ];
      _messages[id] = rows;
      _rows.add(
        ShellConversation(
          id: id,
          title: title,
          kind: peer == null ? 'group' : 'direct',
          ownerAccountId: _me,
          peer: peer == null
              ? null
              : ShellPeer(
                  accountId: peer,
                  defaultName: title,
                  isAi: peer == _partner,
                ),
          preview: rows.last.text,
          lastActivityAt: rows.last.sentAt,
          unread: unread,
        ),
      );
    }

    add(_thread, '米粒', [
      ('昨天说要去河边走走，今天去了吗？', false, 48),
      ('去了！还绕进一条没走过的小路。', true, 46),
      ('路边有一家面包店，刚出炉的桂花卷特别香。', true, 45),
      ('听起来这条小路值得再走一次。', false, 44),
      ('下次想带本书，在河边坐一会儿。', true, 8),
      ('好呀，挑个有树荫的地方。上次那本散文集还剩几篇？', false, 6),
    ], peer: _partner);
    add(
      'sample-friend',
      '知夏',
      [('周末一起逛花市吗？', true, 40), ('好呀，周六十点在南门见。', false, 18)],
      peer: 'sample-xia',
      unread: 1,
    );
    add('sample-walk', '周末散步小队', [
      ('我把沿河的路线画好了。', false, 74),
      ('记得带水，桥边那段没有便利店。', false, 63),
    ], unread: 2);
    add('sample-leaf', '阿青', [
      ('你送的小薄荷长出新叶子了。', false, 166),
      ('有阳光的时候，叶子闻起来更香。', true, 157),
    ], peer: 'sample-qing');
    add('sample-books', '慢读书会', [
      ('下周我们读哪一本？', true, 1600),
      ('这次带一本最喜欢的短篇来交换吧。', false, 1580),
    ]);
    add('sample-photo', '小川', [
      ('照片挑好了，明天拿给你。', false, 2960),
    ], peer: 'sample-chuan');
  }

  late final _WalkthroughMoments _moments;
  final _rows = <ShellConversation>[];
  final _messages = <String, List<ShellMessage>>{};
  final _drafts = <String, String>{
    _thread: '还剩三篇，想留到周末读。',
    'sample-books': '我在书架上找到一本',
  };
  final _epoch = Object();
  String? _currentChat;
  int _sequence = 0;

  @override
  Future<void> initialize() async {}
  @override
  bool get ready => true;
  @override
  bool get online => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get splashVideoSeen => true;
  @override
  String get connectedAccountId => _me;
  @override
  bool get pluginControllerReady => false;
  @override
  OfflineMomentsRepository get offlineMoments => _moments;
  @override
  Object get ownAiSessionContext => _epoch;
  @override
  Object get ownAiDirectContext => _epoch;
  @override
  bool get ownAiLoaded => true;
  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: _partner, displayName: '米粒', disabled: false),
  ];
  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      aiAccountId == _partner
      ? const ShellOwnAiDirectState(
          phase: ShellOwnAiDirectPhase.ready,
          profileId: 'sample-profile',
          revision: 1,
          enabled: true,
          conversationId: _thread,
        )
      : const ShellOwnAiDirectState();
  @override
  Future<OwnAiChatEntry> checkOwnAiChatEntry(String aiAccountId) async =>
      aiAccountId == _partner
      ? OwnAiChatEntry.ready
      : OwnAiChatEntry.unavailable;
  @override
  Future<void> loadOwnAi() async {}
  @override
  Future<void> loadOwnAiDirectConsent(String aiAccountId) async {}
  @override
  bool get conversationsLoaded => true;
  @override
  List<ShellConversation> get conversations => List.unmodifiable(_rows);
  @override
  String? get selectedConversationId => _currentChat;
  @override
  List<ShellMessage> get messages => _messages[_currentChat] ?? const [];
  @override
  String get draft => _drafts[_currentChat] ?? '';
  @override
  String draftFor(String conversationId) => _drafts[conversationId] ?? '';
  @override
  void setChatVisible(bool visible) {}
  @override
  bool get supportsChatPins => false;
  @override
  bool get supportsMessageReactions => false;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
  @override
  bool get aiConsentGranted => false;
  @override
  Object? get messageFavoriteContext => null;
  @override
  Future<void> refreshConversations() async => notifyListeners();
  @override
  Future<void> selectConversation(String id) async {
    if (!_messages.containsKey(id)) return;
    _currentChat = id;
    _refreshPreview(id);
    notifyListeners();
  }

  void _refreshPreview(String id) {
    final index = _rows.indexWhere((row) => row.id == id);
    final before = _rows[index];
    final last = _messages[id]!.last;
    _rows[index] = ShellConversation(
      id: id,
      title: before.title,
      kind: before.kind,
      ownerAccountId: _me,
      peer: before.peer,
      lastActivityAt: last.sentAt,
      preview: last.text,
    );
  }

  @override
  void updateDraft(String value) {
    final id = _currentChat;
    if (id == null) return;
    _drafts[id] = value;
    notifyListeners();
  }

  @override
  Future<void> sendMessage() async {
    final id = _currentChat;
    if (id == null || draft.trim().isEmpty) return;
    _messages[id] = [
      ...messages,
      ShellMessage(
        id: 'sample-sent-${++_sequence}',
        text: draft,
        outgoing: true,
        sentAt: DateTime.now(),
      ),
    ];
    _drafts.remove(id);
    _refreshPreview(id);
    notifyListeners();
  }

  Future<void> _set(String key, Object value) async {
    preferences[key] = value;
    notifyListeners();
  }

  @override
  Future<void> setThemeMode(ThemeMode value) => _set('theme', value.name);
  @override
  Future<void> setPalettePreset(JyPalettePreset value) =>
      _set('appearancePalette', value.wire);
  @override
  Future<void> setCustomAccent(Color value) =>
      _set('appearanceAccent', value.toARGB32());
  @override
  Future<void> setReduceMotion(bool value) => _set('reduceMotion', value);
  @override
  Future<void> setFontScale(double value) => _set('fontScale', value);
  @override
  Future<void> setProfileDisplayName(String value) =>
      _set(profileDisplayNamePreferenceKey, value);
  @override
  Future<void> setProfileSignature(String value) =>
      _set(profileSignaturePreferenceKey, value);
  @override
  Future<void> setProfileAvatarStyle(String value) =>
      _set(profileAvatarStylePreferenceKey, value);
  @override
  bool get hideNotificationBody => preferences['hideNotificationBody'] != false;
  @override
  Future<void> setHideNotificationBody(bool value) =>
      _set('hideNotificationBody', value);
  @override
  Future<void> setAgentNotificationsEnabled(bool value) =>
      _set('agentNotificationsEnabled', value);
  @override
  Future<void> setAutoStart(bool value) => _set('autoStart', value);
}

class _WalkthroughMoments extends OfflineMomentsRepository {
  _WalkthroughMoments(ClientPersistence store)
    : super(storage: store, ownerId: _me, isOnline: () => false) {
    final now = DateTime.now();
    _feed.addAll([
      Moment(
        id: 'sample-home',
        authorId: _me,
        authorName: '小满',
        visibility: MomentVisibility.friends,
        text: '给窗边留了一个读书角。傍晚把灯打开，这里就是一天里最喜欢的地方。',
        topics: const ['我的小屋'],
        seq: 3,
        createdAt: now.subtract(const Duration(minutes: 24)),
        likeCount: 3,
        commentCount: 1,
        likedByMe: false,
        attachmentId: 'sample-home-image',
      ),
      Moment(
        id: 'sample-tea',
        authorId: 'sample-xia',
        authorName: '知夏',
        visibility: MomentVisibility.friends,
        text: '试着把桂花放进热牛奶里，整个厨房都是秋天的味道。',
        topics: const ['日常'],
        seq: 2,
        createdAt: now.subtract(const Duration(hours: 2)),
        likeCount: 6,
        commentCount: 0,
        likedByMe: true,
      ),
      Moment(
        id: 'sample-list',
        authorId: _me,
        authorName: '小满',
        visibility: MomentVisibility.self,
        text: '周末的小计划，去花市，买薄荷，读完最后三篇散文。',
        topics: const [],
        seq: 1,
        createdAt: now.subtract(const Duration(days: 1)),
        likeCount: 0,
        commentCount: 0,
        likedByMe: false,
      ),
    ]);
    _comments['sample-home'] = [
      MomentComment(
        id: 'sample-note',
        momentId: 'sample-home',
        authorId: 'sample-xia',
        authorName: '知夏',
        text: '下次来做客，我带桂花卷。',
        createdAt: now.subtract(const Duration(minutes: 14)),
      ),
    ];
  }

  final _feed = <Moment>[];
  final _comments = <String, List<MomentComment>>{};
  int _seq = 3;

  @override
  Future<MomentFeed> loadFeed({
    int? afterSeq,
    int limit = 20,
    String? topic,
  }) async {
    final results = _feed
        .where(
          (item) =>
              (afterSeq == null || item.seq < afterSeq) &&
              (topic == null || topic.isEmpty || item.topics.contains(topic)),
        )
        .toList();
    final visible = results.take(limit).toList();
    return MomentFeed(
      moments: visible,
      hasMore: visible.length < results.length,
      nextAfterSeq: visible.lastOrNull?.seq,
    );
  }

  @override
  Future<Uint8List> readAttachmentBytes(String momentId) async {
    if (momentId != 'sample-home') throw StateError('没有配图');
    final data = await rootBundle.load('assets/redesign/home-night.jpg');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  @override
  Future<Moment> create({
    required String text,
    required MomentVisibility visibility,
    List<String> topics = const [],
  }) async {
    final row = Moment(
      id: 'sample-post-${++_seq}',
      authorId: _me,
      authorName: '小满',
      visibility: visibility,
      text: text,
      topics: topics,
      seq: _seq,
      createdAt: DateTime.now(),
      likeCount: 0,
      commentCount: 0,
      likedByMe: false,
    );
    _feed.insert(0, row);
    return row;
  }

  @override
  Future<void> deleteMoment(String momentId) async {
    _feed.removeWhere((row) => row.id == momentId && row.authorId == _me);
  }

  Future<MomentLikeState> _like(String id, bool value) async {
    final index = _feed.indexWhere((row) => row.id == id);
    final before = _feed[index];
    final count =
        before.likeCount +
        (before.likedByMe == value
            ? 0
            : value
            ? 1
            : -1);
    _feed[index] = before.copyWith(likeCount: count, likedByMe: value);
    return MomentLikeState(liked: value, likeCount: count);
  }

  @override
  Future<MomentLikeState> like(String momentId) => _like(momentId, true);
  @override
  Future<MomentLikeState> unlike(String momentId) => _like(momentId, false);

  @override
  Future<List<MomentComment>> listComments(String momentId) async =>
      List.of(_comments[momentId] ?? const <MomentComment>[]);

  void _count(String id) {
    final index = _feed.indexWhere((row) => row.id == id);
    if (index < 0) return;
    _feed[index] = _feed[index].copyWith(
      commentCount: _comments[id]?.length ?? 0,
    );
  }

  @override
  Future<MomentComment> addComment(String momentId, String text) async {
    final comment = MomentComment(
      id: 'sample-note-${++_seq}',
      momentId: momentId,
      authorId: _me,
      authorName: '小满',
      text: text,
      createdAt: DateTime.now(),
    );
    (_comments[momentId] ??= []).add(comment);
    _count(momentId);
    return comment;
  }

  @override
  Future<void> deleteComment(String momentId, String commentId) async {
    _comments[momentId]?.removeWhere(
      (row) => row.id == commentId && row.authorId == _me,
    );
    _count(momentId);
  }
}
