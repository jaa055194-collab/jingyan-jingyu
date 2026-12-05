import 'package:flutter/foundation.dart';

/// Unsaved API-connection values for one owned AI.
///
/// This draft is intentionally **memory-only**. The API key may be edited here
/// while the user switches screens, but it is never written to disk, logged or
/// sent to the host until the user explicitly saves the provider. The host
/// remains the only place a saved key lives; this client only ever renders the
/// host-masked `key_mask` afterwards.
@immutable
class AiConfigConnectionDraft {
  const AiConfigConnectionDraft({
    this.name = '',
    this.baseUrl = '',
    this.apiKey = '',
    this.capabilities = '',
    this.providerId = '',
  });

  final String name;
  final String baseUrl;
  final String apiKey;
  final String capabilities;
  final String providerId;

  bool get isEmpty =>
      name.isEmpty &&
      baseUrl.isEmpty &&
      apiKey.isEmpty &&
      capabilities.isEmpty &&
      providerId.isEmpty;

  AiConfigConnectionDraft copyWith({
    String? name,
    String? baseUrl,
    String? apiKey,
    String? capabilities,
    String? providerId,
  }) => AiConfigConnectionDraft(
    name: name ?? this.name,
    baseUrl: baseUrl ?? this.baseUrl,
    apiKey: apiKey ?? this.apiKey,
    capabilities: capabilities ?? this.capabilities,
    providerId: providerId ?? this.providerId,
  );
}

/// Process-lifetime draft store keyed by owned-AI account id.
///
/// The editor route is popped when the user leaves it, so controller state
/// alone cannot keep unsaved API-form values. This bounded store survives those
/// route changes while the app process stays alive, and is cleared whenever the
/// session is invalidated (lock, logout or account change) so drafts cannot
/// cross account boundaries.
class AiConfigDraftStore {
  AiConfigDraftStore();

  static final AiConfigDraftStore instance = AiConfigDraftStore();

  static const int maxEntries = 32;

  final Map<String, AiConfigConnectionDraft> _drafts =
      <String, AiConfigConnectionDraft>{};

  AiConfigConnectionDraft? read(String accountId) => _drafts[accountId];

  void save(String accountId, AiConfigConnectionDraft draft) {
    if (draft.isEmpty) {
      _drafts.remove(accountId);
      return;
    }
    // Re-insert so the oldest untouched account is evicted first.
    _drafts.remove(accountId);
    _drafts[accountId] = draft;
    while (_drafts.length > maxEntries) {
      _drafts.remove(_drafts.keys.first);
    }
  }

  void clear(String accountId) => _drafts.remove(accountId);

  void clearAll() => _drafts.clear();

  @visibleForTesting
  int get length => _drafts.length;
}
