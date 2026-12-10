import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Canonical group metadata returned by the host, not a locally invented group.
class HostGroup {
  const HostGroup({
    required this.id,
    required this.name,
    required this.ownerAccountId,
    required this.historyVisibility,
  });
  final String id;
  final String name;
  final String ownerAccountId;
  final String historyVisibility;

  factory HostGroup.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final name = json['name'];
    final owner = json['ownerAccountId'];
    final visibility = json['historyVisibility'];
    if (id is! String ||
        owner is! String ||
        name is! String ||
        name.trim().isEmpty ||
        name.trim() != name ||
        name.length > 100 ||
        json['kind'] != 'group' ||
        (visibility != 'all' && visibility != 'joined')) {
      throw const FormatException('宿主群会话响应无效');
    }
    return HostGroup(
      id: ConversationId.parse(id).value,
      name: name,
      ownerAccountId: AccountId.parse(owner).value,
      historyVisibility: visibility as String,
    );
  }
}

/// One canonical member returned by GET /conversations/{id}/members.
class GroupMember {
  const GroupMember({
    required this.accountId,
    required this.isOwner,
    required this.joinedAt,
  });

  final String accountId;
  final bool isOwner;
  final int joinedAt;

  factory GroupMember.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('群成员响应无效');
    final accountId = json['accountId'];
    final isOwner = json['isOwner'];
    final joinedAt = json['joinedAt'];
    if (accountId is! String ||
        accountId.isEmpty ||
        isOwner is! bool ||
        joinedAt is! int ||
        joinedAt < 0) {
      throw const FormatException('群成员响应无效');
    }
    return GroupMember(
      accountId: AccountId.parse(accountId).value,
      isOwner: isOwner,
      joinedAt: joinedAt,
    );
  }
}

/// Explicit online group operations; no local queue, retries or enumeration.
/// Existing connection authentication renewal is retained. A failed/uncertain
/// create may already have committed: callers must not silently recreate it.
class GroupApi {
  GroupApi(this._connection);
  final HostConnection _connection;

  String _group(String groupId) => ConversationId.parse(groupId).value;

  Future<void> _emptySuccess(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) => _connection.request(method, path, body: body, allowEmptySuccess: true);

  /// Reads every current member; only the authenticated member's response is
  /// accepted. Owner status comes from the host, never from local guesses.
  Future<List<GroupMember>> listMembers(String groupId) async {
    final group = _group(groupId);
    final response = await _connection.request(
      'GET',
      Routes.conversationMembers.replaceFirst('{conversationId}', group),
    );
    final members = response['members'];
    if (members is! List) throw const FormatException('群成员响应无效');
    return List<GroupMember>.unmodifiable(
      members.map<GroupMember>(GroupMember.fromJson),
    );
  }

  /// Reads the announcement, or null when none has been set. Owner-only edits
  /// are separate; members may read the same host value.
  Future<String?> readAnnouncement(String groupId) async {
    final group = _group(groupId);
    final response = await _connection.request(
      'GET',
      Routes.groupAnnouncement.replaceFirst('{conversationId}', group),
    );
    if (response.length != 1 || !response.containsKey('announcement')) {
      throw const FormatException('群公告响应无效');
    }
    final text = response['announcement'];
    if (text != null && text is! String) {
      throw const FormatException('群公告响应无效');
    }
    return text as String?;
  }

  /// Transfers ownership to an active human already in the group. The host
  /// still rejects non-owners and recipients who are not members.
  Future<void> transferOwner(String groupId, String newOwnerAccountId) async {
    final group = _group(groupId);
    final newOwner = AccountId.parse(newOwnerAccountId).value;
    await _emptySuccess(
      'PUT',
      Routes.groupOwner.replaceFirst('{conversationId}', group),
      body: {'accountId': newOwner},
    );
  }

  /// The current non-owner member leaves explicitly. The host refuses this for
  /// the owner ("Transfer ownership before leaving"); the UI must not hide that.
  Future<void> leaveGroup(String groupId) async {
    final group = _group(groupId);
    await _emptySuccess(
      'POST',
      Routes.groupLeave.replaceFirst('{conversationId}', group),
    );
  }

  /// Owner-only member removal. The host refuses self-removal.
  Future<void> removeMember(String groupId, String accountId) async {
    final group = _group(groupId);
    final target = AccountId.parse(accountId).value;
    await _emptySuccess(
      'DELETE',
      Routes.groupMember
          .replaceFirst('{conversationId}', group)
          .replaceFirst('{accountId}', target),
    );
  }

  /// Owner-only announcement write. Empty/whitespace input clears it; the text
  /// limit matches the host's encrypted-at-rest contract exactly.
  Future<void> setAnnouncement(String groupId, String? text) async {
    final group = _group(groupId);
    final trimmed = text?.trim();
    if (trimmed != null && trimmed.length > 2000) {
      throw const FormatException('群公告不能超过2000个字');
    }
    await _emptySuccess(
      'PUT',
      Routes.groupAnnouncement.replaceFirst('{conversationId}', group),
      body: {'text': trimmed == null || trimmed.isEmpty ? null : trimmed},
    );
  }

  Future<HostGroup> createGroup(String name) async {
    if (name.length > 100 || name.trim().isEmpty) {
      throw const FormatException('群名须为1–100个字符');
    }
    final response = await _connection.request(
      'POST',
      Routes.conversations,
      body: {'name': name.trim(), 'kind': 'group', 'historyVisibility': 'all'},
    );
    return HostGroup.fromJson(response);
  }

  /// Add one explicitly known account. The host enforces group-owner authority;
  /// group creation and member additions are deliberately separate operations.
  Future<void> addMember(String groupId, String accountId) async {
    final group = _group(groupId);
    final member = AccountId.parse(accountId).value;
    await _emptySuccess(
      'POST',
      Routes.conversationMembers.replaceFirst('{conversationId}', group),
      body: {'accountId': member},
    );
  }
}
