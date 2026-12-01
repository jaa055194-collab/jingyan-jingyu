/// CR-09 生成式礼物预留迁移（creative 域 8xx，号段 808）。
///
/// `approval_required` 在本片是固定协议常量，不提供开关列或关闭入口；新行
/// 只能是 `pendingApproval`。标题由 `ColumnCipher` 加密，库中不保存明文标题。
library;

import '../../storage/migrations.dart';

/// 生成式礼物及审批、转赠状态；批准不宣称真实投递。
const Migration giftsMigration = Migration(
  808,
  'generated gifts approval and transfer',
  '''
CREATE TABLE gifts (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK(kind IN ('sticker','wallpaper','card','portrait')),
  payload_ref TEXT NOT NULL,
  title TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN
    ('pendingApproval','approved','rejected','transferPending','transferAccepted')),
  created_at TEXT NOT NULL,
  approved_at TEXT,
  rejected_at TEXT,
  transfer_to_account_id TEXT REFERENCES account(id) ON DELETE RESTRICT,
  transfer_requested_at TEXT,
  transfer_accepted_at TEXT,
  CHECK(status <> 'pendingApproval' OR
    (approved_at IS NULL AND rejected_at IS NULL AND
     transfer_to_account_id IS NULL)),
  CHECK(status NOT IN ('approved','transferPending','transferAccepted') OR
    approved_at IS NOT NULL),
  CHECK(status <> 'rejected' OR
    (rejected_at IS NOT NULL AND approved_at IS NULL)),
  CHECK(status NOT IN ('transferPending','transferAccepted') OR
    (transfer_to_account_id IS NOT NULL AND transfer_requested_at IS NOT NULL)),
  CHECK(status <> 'transferAccepted' OR transfer_accepted_at IS NOT NULL)
);
CREATE INDEX gifts_owner ON gifts(owner_account_id, created_at);
CREATE INDEX gifts_ai ON gifts(ai_account_id, created_at);
CREATE INDEX gifts_transfer_recipient
  ON gifts(transfer_to_account_id, status);
''',
);
