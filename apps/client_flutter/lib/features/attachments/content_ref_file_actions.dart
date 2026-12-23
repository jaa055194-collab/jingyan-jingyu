/// R3/A3 普通文件保存/分享动作：保存/分享前复查当前来源权限与版本，
/// 然后只把已校验的私有暂存文件交给平台通道（字节不经过 MethodChannel）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException, PlatformException;

import '../../attachments/content_ref_view.dart';
import '../../net/content_download_api.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';

/// 保存/分享前对暂存文件的再次核验结果。
enum ContentRefFileCheck {
  /// 宿主当前仍返回同一版本/摘要/大小，可以保存或分享。
  ok,

  /// 来源版本或内容已变化：暂存已过期，必须重新下载。
  changed,

  /// 来源已撤销、删除或无权读取：不能保存/分享，应清理暂存。
  revoked,

  /// 当前离线或宿主暂不可用：保留暂存，联网后可再试。
  offline,
}

enum ContentRefFileActionResultKind { saved, shared, cancelled, failed }

/// 一次保存/分享动作的安全结果（只含展示用名称与字节数）。
final class ContentRefFileActionResult {
  const ContentRefFileActionResult._({
    required this.kind,
    required this.message,
    this.name,
    this.bytes,
    this.sourceUnavailable = false,
  });

  factory ContentRefFileActionResult.saved(String name, int bytes) =>
      ContentRefFileActionResult._(
        kind: ContentRefFileActionResultKind.saved,
        message: '已保存：$name（${ContentRefView.formatBytes(bytes)}）',
        name: name,
        bytes: bytes,
      );

  factory ContentRefFileActionResult.shared(String name) =>
      ContentRefFileActionResult._(
        kind: ContentRefFileActionResultKind.shared,
        message: '已打开系统分享面板：$name',
        name: name,
      );

  const ContentRefFileActionResult.cancelled()
    : kind = ContentRefFileActionResultKind.cancelled,
      message = '已取消保存',
      name = null,
      bytes = null,
      sourceUnavailable = false;

  factory ContentRefFileActionResult.failed(
    String message, {
    bool sourceUnavailable = false,
  }) => ContentRefFileActionResult._(
    kind: ContentRefFileActionResultKind.failed,
    message: message,
    sourceUnavailable: sourceUnavailable,
  );

  final ContentRefFileActionResultKind kind;
  final String message;
  final String? name;
  final int? bytes;

  /// 保存/分享因来源已撤销或不可用而失败：调用方应清理对应引用缓存并重新核对。
  final bool sourceUnavailable;

  bool get isSaved => kind == ContentRefFileActionResultKind.saved;
  bool get isShared => kind == ContentRefFileActionResultKind.shared;
  bool get isCancelled => kind == ContentRefFileActionResultKind.cancelled;
  bool get isFailed => kind == ContentRefFileActionResultKind.failed;
}

typedef ContentRefFileVerifier =
    Future<ContentRefFileCheck> Function(ContentRefView view, File staged);
typedef ContentRefFileSaver =
    Future<ContentRefFileActionResult> Function(
      ContentRefView view,
      File staged, {
      Future<ContentRefFileCheck> Function()? verifyAfterPicker,
    });
typedef ContentRefFileSharer =
    Future<ContentRefFileActionResult> Function(ContentRefView view, File staged);

final RegExp _stagedName = RegExp(r'^v([1-9][0-9]*)-([0-9a-f]{64})$');

/// 生产核验：重新读取 `/content-refs/{refId}` 元数据并比对暂存文件名中的
/// 版本/摘要与文件实际长度；不一致或已撤销就不允许保存/分享。
ContentRefFileVerifier contentRefFileVerifier(HostConnection connection) {
  final api = ContentDownloadApi(connection);
  return (ContentRefView view, File staged) async {
    try {
      final name = staged.uri.pathSegments.isEmpty
          ? ''
          : staged.uri.pathSegments.last;
      final match = _stagedName.firstMatch(name);
      if (match == null || !staged.isAbsolute) {
        return ContentRefFileCheck.changed;
      }
      final version = int.tryParse(match.group(1)!);
      if (version == null) return ContentRefFileCheck.changed;
      final length = await staged.length();
      final metadata = await api.readMetadata(view.refId);
      if (metadata.version != version ||
          metadata.sha256 != match.group(2) ||
          metadata.size != length) {
        return ContentRefFileCheck.changed;
      }
      return ContentRefFileCheck.ok;
    } on ContentDownloadException catch (error) {
      return switch (error.failure) {
        ContentDownloadFailure.revoked => ContentRefFileCheck.revoked,
        ContentDownloadFailure.network => ContentRefFileCheck.offline,
        _ => ContentRefFileCheck.changed,
      };
    } on FileSystemException {
      return ContentRefFileCheck.changed;
    } catch (_) {
      return ContentRefFileCheck.offline;
    }
  };
}

/// 生产保存：系统文件选择器 → **选择器返回后再次核验当前账号/来源权限/版本**
/// → 原生流式复制；不通过时取消并清理本次创建的目标文档。
ContentRefFileSaver contentRefFileSaver(NativePlatform platform) =>
    (
      ContentRefView view,
      File staged, {
      Future<ContentRefFileCheck> Function()? verifyAfterPicker,
    }) async {
      String? handle;
      try {
        handle = await platform.pickStagedSaveDestination(
          path: staged.path,
          suggestedName: view.suggestedFileName,
          mime: view.mime,
        );
        if (handle == null) return const ContentRefFileActionResult.cancelled();
        final pending = handle;
        if (verifyAfterPicker != null) {
          ContentRefFileCheck check;
          try {
            check = await verifyAfterPicker();
          } catch (_) {
            check = ContentRefFileCheck.offline;
          }
          if (check != ContentRefFileCheck.ok) {
            bool cleaned;
            try {
              cleaned = await platform.cancelStagedSave(pending);
            } catch (_) {
              cleaned = false;
            }
            return ContentRefFileActionResult.failed(
              switch (check) {
                ContentRefFileCheck.revoked =>
                  cleaned
                      ? '来源已撤销或不可用，已取消保存并清理目标文件'
                      : '来源已撤销或不可用，已取消保存；目标位置可能留有空白文件，请手动删除',
                ContentRefFileCheck.offline =>
                  cleaned
                      ? '当前离线或宿主暂不可用，已取消保存并清理目标文件，请稍后重试'
                      : '当前离线或宿主暂不可用，已取消保存；目标位置可能留有空白文件，请重试并手动清理',
                _ =>
                  cleaned
                      ? '来源内容已更新，已取消保存并清理目标文件，请重新下载'
                      : '来源内容已更新，已取消保存；目标位置可能留有空白文件，请重新下载并手动清理',
              },
              sourceUnavailable: check == ContentRefFileCheck.revoked,
            );
          }
        }
        final saved = await platform.completeStagedSave(pending);
        return ContentRefFileActionResult.saved(saved.name, saved.bytes);
      } on PlatformException catch (error) {
        return ContentRefFileActionResult.failed(
          switch (error.code) {
            'busy' => '已有文件对话框打开，请完成或取消后再试',
            'save_unavailable' => '系统文件选择器不可用',
            'invalid_arguments' => '暂存文件不可保存（路径或名称无效）',
            'save_failed' => '保存失败，请重试；本次未完成保存',
            _ => '保存失败，请重试',
          },
        );
      } on MissingPluginException {
        return ContentRefFileActionResult.failed('当前设备不支持保存文件');
      } catch (_) {
        return ContentRefFileActionResult.failed('保存失败，请重试');
      }
    };

/// 生产分享：FileProvider 临时读授权 + 系统分享面板。
ContentRefFileSharer contentRefFileSharer(NativePlatform platform) =>
    (ContentRefView view, File staged) async {
      try {
        final shared = await platform.shareStagedFile(
          path: staged.path,
          suggestedName: view.suggestedFileName,
          mime: view.mime,
        );
        if (!shared) return ContentRefFileActionResult.failed('系统分享面板未打开');
        return ContentRefFileActionResult.shared(view.suggestedFileName);
      } on PlatformException catch (error) {
        return ContentRefFileActionResult.failed(
          switch (error.code) {
            'share_unavailable' => '没有可接收该文件的应用',
            'invalid_arguments' => '暂存文件不可分享（路径或名称无效）',
            _ => '分享失败，请重试',
          },
        );
      } on MissingPluginException {
        return ContentRefFileActionResult.failed('当前设备不支持文件分享');
      } catch (_) {
        return ContentRefFileActionResult.failed('分享失败，请重试');
      }
    };
