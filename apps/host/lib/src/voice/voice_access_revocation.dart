/// A-03：账号撤权信号的纯委托观察装饰器。
///
/// 默认装配把它包在 `SqlAccountsStore` 外，使账号停用（admin disable）与
/// AI 逻辑移除（removeOwnAi）在**事务提交后**立即撤销语音房连接，而
/// `accounts` 模块实现零改动。
///
/// 委托保证：每个方法原样转发给内层 [AccountsStore]；action/audit 回调
/// 原样执行，不新增写路径、不改提交语义、不吞异常。装饰器只对内存状态做
/// 只读 diff（enabled → disabled/removed/整行删除），且撤权通知只在内层
/// 事务成功返回后触发；内层回滚/抛错时绝不通知。
library;

import 'dart:async';

import '../accounts/accounts_store.dart';

class VoiceAccessRevocationStore implements AccountsStore {
  VoiceAccessRevocationStore(
    this._inner, {
    required Future<void> Function(String accountId) onAccountRevoked,
  }) : _onAccountRevoked = onAccountRevoked;

  final AccountsStore _inner;
  final Future<void> Function(String accountId) _onAccountRevoked;

  @override
  Future<T> transaction<T>(
    FutureOr<T> Function(AccountsState state) action,
  ) async {
    final revoked = <String>[];
    final result = await _inner.transaction((state) async {
      final before = _enabledIds(state);
      final value = await action(state);
      revoked.addAll(_newlyRevoked(before, state));
      return value;
    });
    await _notify(revoked);
    return result;
  }

  @override
  Future<T> transactionWithAudit<T>(
    FutureOr<T> Function(AccountsState state) action, {
    required AccountsStateAudit audit,
  }) async {
    final revoked = <String>[];
    final result = await _inner.transactionWithAudit(
      (state) async {
        final before = _enabledIds(state);
        final value = await action(state);
        revoked.addAll(_newlyRevoked(before, state));
        return value;
      },
      audit: audit,
    );
    await _notify(revoked);
    return result;
  }

  @override
  Future<AccountsState> snapshot() => _inner.snapshot();

  static Set<String> _enabledIds(AccountsState state) => <String>{
    for (final entry in state.accounts.entries)
      if (entry.value['disabled'] != true && entry.value['removed'] != true)
        entry.key,
  };

  static List<String> _newlyRevoked(
    Set<String> before,
    AccountsState after,
  ) => <String>[
    for (final id in before)
      if (after.accounts[id] == null ||
          after.accounts[id]!['disabled'] == true ||
          after.accounts[id]!['removed'] == true)
        id,
  ];

  Future<void> _notify(List<String> revoked) async {
    for (final id in revoked) {
      try {
        await _onAccountRevoked(id);
      } catch (_) {
        // 撤权通知失败不影响已提交的账号事务；语音房帧级复验兜底。
      }
    }
  }
}