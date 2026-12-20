/// 用户可见字段的统一提取（R3/M4 FR-17 搜索复核）。
///
/// 消息正文在库内是加密 JSON；直接对 `jsonEncode(body)` 做包含匹配会让
/// `attachmentId` / `text` / `recalled` 等内部键名误命中（例如搜索 `text`
/// 会命中所有文本消息，搜索 `recalled` 会命中撤回占位）。搜索复核只认客户端
/// 真正展示给用户的字段：
///
/// * 任意非闪照、未撤回消息的 `text`（客户端 `_messageLabel` 优先展示它）；
/// * `image`/`file` 的可见文件名 `name`（客户端 `_attachmentName`）；
/// * `card` 的 `title`（`plugin_message_card` 展示标题与正文）。
///
/// 闪照（C-2）与撤回占位（`recalled == true`）不产生任何可见文本，因此永远
/// 不会出现在搜索结果里。`mentionAccountIds`、`attachmentId`、`generationId`
/// 等内部元数据不参与匹配。
library;

import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 返回一条消息对用户可见、可参与搜索匹配的文本（无可见文本时为空串）。
String searchableMessageText(String kindWire, Map<String, Object?> body) {
  if (kindWire == MessageKind.flash.wire || body['recalled'] == true) {
    return '';
  }
  final parts = <String>[];
  final text = body['text'];
  if (text is String && text.isNotEmpty) parts.add(text);
  if (kindWire == MessageKind.image.wire || kindWire == MessageKind.file.wire) {
    final name = body['name'];
    if (name is String && name.isNotEmpty) parts.add(name);
  }
  if (kindWire == MessageKind.card.wire) {
    final title = body['title'];
    if (title is String && title.isNotEmpty) parts.add(title);
  }
  return parts.join('\n');
}
