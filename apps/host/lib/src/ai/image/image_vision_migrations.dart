import '../../storage/migrations.dart';

/// P5 图片视觉记忆（宿主侧首片）。
///
/// 633 建立两张独立表：每会话的“允许把本会话图片交给指定视觉接收方处理”
/// 许可，以及与文本来源戳完全分离的图片接受戳。触发器在任何接收方/身份变化
/// 时**先推进失效代际**（revision+1、关闭、epoch 清零）**再清派生**（删除图片
/// 戳），因此撤回、编辑、撤权、换绑、离场都不会留下可用的图片理解资格。
const imageVisionMigrations = [
  Migration(633, 'owner image vision grants and independent image stamps', '''
CREATE TABLE owner_ai_image_grants (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 0
    CHECK(typeof(revision)='integer' AND revision>=0),
  enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
  allow_remote INTEGER NOT NULL DEFAULT 0 CHECK(allow_remote IN (0,1)),
  remote_recipient TEXT,
  vision_epoch INTEGER NOT NULL DEFAULT 0,
  chat_epoch INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id,conversation_id)
);
CREATE INDEX owner_ai_image_grants_profile
  ON owner_ai_image_grants(ai_profile_id);
CREATE TABLE owner_ai_image_sources (
  source_message_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  grant_revision INTEGER NOT NULL
    CHECK(typeof(grant_revision)='integer' AND grant_revision>=0),
  attachment_id TEXT NOT NULL,
  attachment_sha256 TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL CHECK(typeof(size)='integer' AND size>0),
  vision_epoch INTEGER NOT NULL,
  chat_epoch INTEGER NOT NULL,
  accepted_at INTEGER NOT NULL
);
CREATE INDEX owner_ai_image_sources_grant
  ON owner_ai_image_sources(owner_id,ai_profile_id,conversation_id);

-- 换绑 / 撤权 / 停用 / 离场：先推进代际再清派生。
CREATE TRIGGER owner_ai_image_grants_operator_update
AFTER UPDATE OF operator_id,ai_id ON ai_operator
WHEN OLD.operator_id <> NEW.operator_id OR OLD.ai_id <> NEW.ai_id
BEGIN
  UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1,
    vision_epoch=0, chat_epoch=0
   WHERE ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.ai_id);
  DELETE FROM owner_ai_image_sources
   WHERE ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.ai_id);
END;

CREATE TRIGGER owner_ai_image_grants_operator_delete
AFTER DELETE ON ai_operator
BEGIN
  UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1,
    vision_epoch=0, chat_epoch=0
   WHERE ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.ai_id);
  DELETE FROM owner_ai_image_sources
   WHERE ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.ai_id);
END;

CREATE TRIGGER owner_ai_image_grants_account_update
AFTER UPDATE OF disabled,kind ON account
WHEN OLD.disabled <> NEW.disabled OR OLD.kind <> NEW.kind
BEGIN
  UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1,
    vision_epoch=0, chat_epoch=0
   WHERE owner_id=OLD.id
      OR ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.id);
  DELETE FROM owner_ai_image_sources WHERE owner_id=OLD.id
      OR ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.id);
END;

CREATE TRIGGER owner_ai_image_grants_account_delete
AFTER DELETE ON account
BEGIN
  DELETE FROM owner_ai_image_grants WHERE owner_id=OLD.id
      OR ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.id);
  DELETE FROM owner_ai_image_sources WHERE owner_id=OLD.id
      OR ai_profile_id IN (SELECT id FROM ai_profile WHERE account_id=OLD.id);
END;

CREATE TRIGGER owner_ai_image_grants_profile_update
AFTER UPDATE OF id,account_id ON ai_profile
WHEN OLD.id <> NEW.id OR OLD.account_id <> NEW.account_id
BEGIN
  UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1,
    vision_epoch=0, chat_epoch=0 WHERE ai_profile_id=OLD.id;
  DELETE FROM owner_ai_image_sources WHERE ai_profile_id=OLD.id;
END;

CREATE TRIGGER owner_ai_image_grants_profile_delete
AFTER DELETE ON ai_profile
BEGIN
  DELETE FROM owner_ai_image_grants WHERE ai_profile_id=OLD.id;
  DELETE FROM owner_ai_image_sources WHERE ai_profile_id=OLD.id;
END;

CREATE TRIGGER owner_ai_image_grants_conversation_delete
AFTER DELETE ON direct_conversations
BEGIN
  DELETE FROM owner_ai_image_grants WHERE conversation_id=OLD.id;
  DELETE FROM owner_ai_image_sources WHERE conversation_id=OLD.id;
END;
'''),
];
