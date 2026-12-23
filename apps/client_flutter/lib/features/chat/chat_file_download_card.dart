/// R3/A3 聊天 `file` 气泡下载卡。
///
/// canonical `file` 消息的消息 ID 确定性推导 `refId`（与宿主
/// `ContentReferenceService.refIdFor('message', messageId, 'attachment')` 一致），
/// 复用共享下载卡：A2 `ContentDownloader` 进度/取消/重试、保存/分享前复查来源
/// 版本、系统保存/分享通道。图片气泡保持原样。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../attachments/content_ref_view.dart';
import '../attachments/content_ref_download_card.dart';
import '../attachments/content_ref_file_actions.dart';

/// 聊天文件气泡内的下载卡。测试 key：`chat-file-<messageId>-*`。
class ChatFileDownloadCard extends StatelessWidget {
  const ChatFileDownloadCard({
    super.key,
    required this.model,
    required this.messageId,
    required this.conversationId,
    this.name,
  });

  final ShellViewModel model;
  final String messageId;
  final String conversationId;

  /// 现有安全文件名（`ShellMessage.attachmentName`，已按安全 basename 处理）。
  final String? name;

  @override
  Widget build(BuildContext context) {
    final ContentRefView view;
    try {
      view = ContentRefView.chatFile(
        messageId: messageId,
        conversationId: conversationId,
        name: name,
      );
    } on ArgumentError {
      // Canonical rows carry host ids; an id that cannot address a reference is
      // shown honestly instead of guessing another refId.
      return Text(
        '文件暂不可用（消息标识无效）',
        key: Key('chat-file-$messageId-invalid'),
        style: Theme.of(context).textTheme.bodySmall,
      );
    }
    final runtime = model is ClientRuntime ? model as ClientRuntime : null;
    final connected =
        runtime != null &&
        runtime.authenticated &&
        runtime.connectedAccountId != null &&
        runtime.connection != null;
    final accountId = runtime?.connectedAccountId;
    return ContentRefDownloadCard(
      key: Key('chat-file-$messageId'),
      view: view,
      keyPrefix: 'chat-file-$messageId',
      downloader: connected ? runtime.contentDownloader : null,
      verify: connected
          ? (ContentRefView target, File staged) async {
              final current = runtime.connection;
              if (current == null ||
                  runtime.locked ||
                  !runtime.authenticated ||
                  runtime.connectedAccountId != accountId) {
                return ContentRefFileCheck.revoked;
              }
              if (!runtime.online) return ContentRefFileCheck.offline;
              return contentRefFileVerifier(current)(target, staged);
            }
          : null,
      save: connected ? contentRefFileSaver(runtime.native) : null,
      share: connected ? contentRefFileSharer(runtime.native) : null,
    );
  }
}
