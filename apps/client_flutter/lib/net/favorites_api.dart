import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

enum FavoriteKind { text, message, link, file }

/// User-authored favorite kinds. Message favorites stay on [saveMessage],
/// because the host resolves their live source visibility itself.
enum FavoriteCreateKind { text, link, file }

/// Display-only projection. Never retains source JSON, URLs, attachment or
/// conversation references, tags, notes or arbitrary message body fields.
class FavoriteSummary {
  const FavoriteSummary._({
    required this.id,
    required this.kind,
    required this.createdAt,
    required this.title,
    required this.preview,
    required this.tags,
    required this.note,
  });

  final String id;
  final FavoriteKind kind;
  final DateTime createdAt;
  final String? title;
  final String? preview;

  /// Owner-private metadata, kept only to prefill the edit form. The list view
  /// never renders these values.
  final List<String> tags;
  final String? note;

  static const _fields = {
    'id',
    'kind',
    'messageId',
    'conversationId',
    'title',
    'content',
    'tags',
    'note',
    'createdAt',
  };
  static final _utc = RegExp(
    r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d{1,6})?Z$',
  );
  // Plain text only. Withhold previews that resemble structured payloads,
  // paths, URLs or credential assignments. This is not a secret detector.
  static final _opaque = RegExp(
    r'[{}\[\]\\]|/\S|\bwww\.|\b(?:file|https?|ftp|data|mailto):|'
    r'\b(?:api[_ -]?key|password|secret|(?:access[_ -]?|refresh[_ -]?)?token|authorization)\s*[:=]|'
    r'\bBearer\s+|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
    caseSensitive: false,
  );
  static final _spaces = RegExp(r'\s+');

  static String? _displayText(String? value, int maxLength) {
    if (value == null || _opaque.hasMatch(value)) return null;
    final text = value.trim().replaceAll(_spaces, ' ');
    if (text.isEmpty) return null;
    final sample = text.runes.take(maxLength + 1).toList();
    return sample.length <= maxLength
        ? text
        : '${String.fromCharCodes(sample.take(maxLength))}…';
  }

  factory FavoriteSummary._fromJson(Object? value) {
    if (value is! Map<String, Object?> ||
        value.length != _fields.length ||
        !value.keys.every(_fields.contains)) {
      throw const FormatException();
    }
    final id = value['id'];
    final title = value['title'];
    final content = value['content'];
    final note = value['note'];
    final tags = value['tags'];
    final created = value['createdAt'];
    final kind = switch (value['kind']) {
      'text' => FavoriteKind.text,
      'message' => FavoriteKind.message,
      'link' => FavoriteKind.link,
      'file' => FavoriteKind.file,
      _ => throw const FormatException(),
    };
    if (id is! String ||
        (title != null && (title is! String || title.length > 500)) ||
        content is! String ||
        content.trim().isEmpty ||
        (note != null && (note is! String || note.length > 2000)) ||
        (tags != null &&
            (tags is! List ||
                tags.length > 20 ||
                tags.any(
                  (tag) =>
                      tag is! String || tag.trim().isEmpty || tag.length > 50,
                ))) ||
        created is! String) {
      throw const FormatException();
    }
    validateId(id, kind: 'favorite');
    final timestamp = _utc.firstMatch(created);
    final createdAt = timestamp == null ? null : DateTime.tryParse(created);
    // DateTime.parse can normalize invalid calendar/clock components.
    if (createdAt == null ||
        !createdAt.toIso8601String().startsWith('${timestamp![1]}.')) {
      throw const FormatException();
    }

    final message = value['messageId'];
    final conversation = value['conversationId'];
    String? preview;
    if (kind == FavoriteKind.message) {
      if (message is! String || conversation is! String) {
        throw const FormatException();
      }
      validateId(message, kind: 'message');
      validateId(conversation, kind: 'conversation');
      // The host supplies the authorized source body as a *JSON string*.
      final body = jsonDecode(content);
      if (body is! Map<String, Object?>) throw const FormatException();
      final text = body['text'];
      if (text != null && text is! String) throw const FormatException();
      if (body['recalled'] != true) {
        preview = _displayText(text as String?, 160);
      }
    } else {
      if (message != null || conversation != null || content.length > 65536) {
        throw const FormatException();
      }
      if (kind == FavoriteKind.text) preview = _displayText(content, 160);
    }
    return FavoriteSummary._(
      id: id,
      kind: kind,
      createdAt: createdAt,
      title: kind == FavoriteKind.message || kind == FavoriteKind.text
          ? _displayText(title as String?, 100)
          : null,
      preview: preview,
      tags: tags == null
          ? const <String>[]
          : List<String>.unmodifiable((tags as List).cast<String>()),
      note: note as String?,
    );
  }
}

sealed class FavoritesOutcome {
  const FavoritesOutcome();
}

final class FavoritesLoaded extends FavoritesOutcome {
  const FavoritesLoaded(this.favorites);
  final List<FavoriteSummary> favorites;
}

final class FavoritesDenied extends FavoritesOutcome {
  const FavoritesDenied();
}

final class FavoritesUnavailable extends FavoritesOutcome {
  const FavoritesUnavailable();
}

final class FavoritesMalformed extends FavoritesOutcome {
  const FavoritesMalformed();
}

/// `unknown` means the write may have committed. `cancelled` is produced by
/// the client when an action or its result is no longer current.
enum FavoriteSaveOutcome { saved, rejected, unknown, cancelled }

/// The host owns favorites and applies its live visibility check to both reads
/// and saves. An omitted row is not a client-side tombstone.
class FavoritesApi {
  const FavoritesApi(this.connection);

  final HostConnection connection;
  static const _maxResponseBytes = 2 * 1024 * 1024;

  /// One explicit write. The host allocates a new id for each accepted request,
  /// so an inconclusive result must never be automatically retried.
  Future<FavoriteSaveOutcome> saveMessage({
    required String conversationId,
    required String messageId,
  }) async {
    try {
      ConversationId.parse(conversationId);
      MessageId.parse(messageId);
    } on FormatException {
      return FavoriteSaveOutcome.rejected;
    }
    try {
      final receipt = await connection.request(
        'POST',
        Routes.favorites,
        body: {
          'kind': 'message',
          'conversationId': conversationId,
          'messageId': messageId,
        },
        retryAuthentication: false,
      );
      final id = receipt['id'];
      if (receipt.length != 3 ||
          receipt['kind'] != 'message' ||
          !receipt.containsKey('title') ||
          receipt['title'] != null ||
          id is! String) {
        return FavoriteSaveOutcome.unknown;
      }
      validateId(id, kind: 'favorite');
      return FavoriteSaveOutcome.saved;
    } on HostRequestException catch (error) {
      return switch (error.failure.code) {
        FailureCode.invalidArgument ||
        FailureCode.unauthenticated ||
        FailureCode.forbidden ||
        FailureCode.notFound => FavoriteSaveOutcome.rejected,
        _ => FavoriteSaveOutcome.unknown,
      };
    } on FormatException {
      return FavoriteSaveOutcome.unknown;
    } on IOException {
      return FavoriteSaveOutcome.unknown;
    } on TimeoutException {
      return FavoriteSaveOutcome.unknown;
    } on StateError {
      return FavoriteSaveOutcome.unknown;
    }
  }

  Future<FavoritesOutcome> readFavorites({
    HostReadCancellation? cancellation,
  }) async {
    try {
      // This route has no pagination. Fail closed on the byte limit rather than
      // presenting a truncated response as a complete list.
      final body = await connection.getBoundedJson(
        Routes.favorites,
        maxResponseBytes: _maxResponseBytes,
        cancellation: cancellation,
      );
      final rows = body['favorites'];
      if (body.length != 1 || rows is! List) return const FavoritesMalformed();
      final ids = <String>{};
      final favorites = <FavoriteSummary>[];
      for (final row in rows) {
        final favorite = FavoriteSummary._fromJson(row);
        if (!ids.add(favorite.id)) return const FavoritesMalformed();
        favorites.add(favorite);
      }
      return FavoritesLoaded(List.unmodifiable(favorites));
    } on HostRequestException catch (error) {
      return switch (error.failure.code) {
        FailureCode.unauthenticated ||
        FailureCode.forbidden => const FavoritesDenied(),
        _ => const FavoritesUnavailable(),
      };
    } on FormatException {
      return const FavoritesMalformed();
    } on IOException {
      return const FavoritesUnavailable();
    } on TimeoutException {
      return const FavoritesUnavailable();
    } on StateError {
      // The shared HttpClient can close before opening the request.
      return const FavoritesUnavailable();
    }
  }

  static bool _validTags(List<String>? tags) =>
      tags == null ||
      (tags.length <= 20 &&
          tags.every((tag) => tag.trim().isNotEmpty && tag.length <= 50));

  static FavoriteSaveOutcome _writeFailure(Object error) => switch (error) {
    HostRequestException(:final failure) => switch (failure.code) {
      FailureCode.invalidArgument ||
      FailureCode.unauthenticated ||
      FailureCode.forbidden ||
      FailureCode.notFound => FavoriteSaveOutcome.rejected,
      _ => FavoriteSaveOutcome.unknown,
    },
    _ => FavoriteSaveOutcome.unknown,
  };

  /// One explicit create for user-authored text/link/file favorites. The host
  /// allocates a new id per accepted request, so an inconclusive result must
  /// never be retried automatically.
  Future<FavoriteSaveOutcome> create({
    required FavoriteCreateKind kind,
    String? title,
    required String content,
    List<String>? tags,
    String? note,
  }) async {
    if (content.trim().isEmpty ||
        (title != null && title.length > 500) ||
        (note != null && note.length > 2000) ||
        !_validTags(tags)) {
      return FavoriteSaveOutcome.rejected;
    }
    try {
      final receipt = await connection.request(
        'POST',
        Routes.favorites,
        body: {
          'kind': kind.name,
          'title': ?title,
          'content': content,
          'tags': ?tags,
          'note': ?note,
        },
        retryAuthentication: false,
      );
      final id = receipt['id'];
      if (receipt.length != 3 ||
          receipt['kind'] != kind.name ||
          !receipt.containsKey('title') ||
          receipt['title'] != title ||
          id is! String) {
        return FavoriteSaveOutcome.unknown;
      }
      validateId(id, kind: 'favorite');
      return FavoriteSaveOutcome.saved;
    } on HostRequestException catch (error) {
      return _writeFailure(error);
    } on FormatException {
      return FavoriteSaveOutcome.unknown;
    } on IOException {
      return FavoriteSaveOutcome.unknown;
    } on TimeoutException {
      return FavoriteSaveOutcome.unknown;
    } on StateError {
      return FavoriteSaveOutcome.unknown;
    }
  }

  /// One explicit delete. Only the canonical `removed` receipt confirms it.
  Future<FavoriteSaveOutcome> remove({required String favoriteId}) async {
    try {
      validateId(favoriteId, kind: 'favorite');
    } on FormatException {
      return FavoriteSaveOutcome.rejected;
    }
    try {
      final receipt = await connection.request(
        'DELETE',
        Routes.favorite.replaceFirst('{favoriteId}', favoriteId),
        retryAuthentication: false,
      );
      return receipt.length == 1 && receipt['removed'] == true
          ? FavoriteSaveOutcome.saved
          : FavoriteSaveOutcome.unknown;
    } on HostRequestException catch (error) {
      return _writeFailure(error);
    } on FormatException {
      return FavoriteSaveOutcome.unknown;
    } on IOException {
      return FavoriteSaveOutcome.unknown;
    } on TimeoutException {
      return FavoriteSaveOutcome.unknown;
    } on StateError {
      return FavoriteSaveOutcome.unknown;
    }
  }

  /// Whole-value replacement of tags and note. Null clears the field.
  Future<FavoriteSaveOutcome> updateMeta({
    required String favoriteId,
    List<String>? tags,
    String? note,
  }) async {
    try {
      validateId(favoriteId, kind: 'favorite');
    } on FormatException {
      return FavoriteSaveOutcome.rejected;
    }
    if ((note != null && note.length > 2000) || !_validTags(tags)) {
      return FavoriteSaveOutcome.rejected;
    }
    try {
      final receipt = await connection.request(
        'PATCH',
        Routes.favorite.replaceFirst('{favoriteId}', favoriteId),
        body: {'tags': tags, 'note': note},
        retryAuthentication: false,
      );
      final receiptTags = receipt['tags'];
      final tagsMatch = tags == null
          ? receiptTags == null
          : receiptTags is List &&
                receiptTags.length == tags.length &&
                List.generate(
                  tags.length,
                  (index) => receiptTags[index] == tags[index].trim(),
                ).every((equal) => equal);
      if (receipt.length != 3 ||
          receipt['id'] != favoriteId ||
          !tagsMatch ||
          receipt['note'] != note) {
        return FavoriteSaveOutcome.unknown;
      }
      return FavoriteSaveOutcome.saved;
    } on HostRequestException catch (error) {
      return _writeFailure(error);
    } on FormatException {
      return FavoriteSaveOutcome.unknown;
    } on IOException {
      return FavoriteSaveOutcome.unknown;
    } on TimeoutException {
      return FavoriteSaveOutcome.unknown;
    } on StateError {
      return FavoriteSaveOutcome.unknown;
    }
  }
}
