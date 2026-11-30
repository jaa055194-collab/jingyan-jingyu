import '../storage/migrations.dart';

/// M03 闪照（FR-20 / 决策 C-6）：消息级一次性查看状态。
///
/// 消息本体仍留在 `messages`（发送者「已发送」占位、seq 稳定），这里只存
/// 附件引用与全局过期时刻，以及每个查看者的打开/焚毁时刻。表内只有 id 与
/// UTC 时刻，没有用户撰写正文，因此不需要列加密。
const Migration flashPhotoMigration = Migration(217, 'flash photos', '''
CREATE TABLE flash_photos (
  message_id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  attachment_id TEXT NOT NULL,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL
);
CREATE INDEX flash_photos_conversation ON flash_photos(conversation_id, created_at);
CREATE TABLE flash_photo_views (
  message_id TEXT NOT NULL,
  viewer_id TEXT NOT NULL,
  opened_at TEXT,
  consumed_at TEXT,
  PRIMARY KEY (message_id, viewer_id)
);
''');
