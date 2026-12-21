import '../storage/migrations.dart';

/// R3/N2 push device bindings (迁移 1323).
///
/// One row per `(account_id, device_id)`: the current vendor binding for that
/// device. [generation] increments on token rotation or provider change, so an
/// old token's invalidation callback or an old-generation delivery can never
/// touch the new binding. The vendor token is sealed with the host column
/// cipher; only its SHA-256 digest is stored in clear for invalidation lookup
/// and neither is ever returned by an API or written to audit.
const pushDeviceBindingsMigration = Migration(
  1323,
  'push device bindings',
  '''
CREATE TABLE push_device_bindings (
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL REFERENCES device(id) ON DELETE CASCADE,
  provider TEXT NOT NULL CHECK(provider IN ('fcm','huawei','xiaomi','oppo','vivo','honor')),
  token_sealed TEXT NOT NULL,
  token_digest TEXT NOT NULL,
  platform TEXT NOT NULL DEFAULT 'android',
  app_version TEXT NOT NULL DEFAULT '',
  generation INTEGER NOT NULL CHECK(generation>=1),
  state TEXT NOT NULL CHECK(state IN ('active','invalidated','unregistered')),
  invalid_reason TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  invalidated_at INTEGER,
  PRIMARY KEY(account_id,device_id)
);
CREATE INDEX push_device_bindings_token
  ON push_device_bindings(provider,token_digest);
''',
);

/// R3/N2 notification deliveries (迁移 1324).
///
/// One row per `(account, device, binding_generation, intent_key, revision)`:
/// the durable timeline for one business object sent to one device binding.
/// `delivery_id` is the opaque reference carried by the neutral vendor payload.
/// Facts (`accepted_at`, `hint_received_at`, `received_at`, `displayed_at`,
/// `read_at`) are independent; the four business timepoints are accepted /
/// received / displayed / read and `hint_received_at` only means "the phone
/// received a neutral wake hint". Gateway attempts, leases and backoff live on
/// the same row. `binding_generation = 0` marks a delivery observed purely
/// through sync receipts while the device has no push binding.
const notificationDeliveriesMigration = Migration(
  1324,
  'notification deliveries',
  '''
CREATE TABLE notification_deliveries (
  delivery_id TEXT PRIMARY KEY NOT NULL,
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL REFERENCES device(id) ON DELETE CASCADE,
  binding_generation INTEGER NOT NULL CHECK(binding_generation>=0),
  intent_key TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK(revision>=0),
  operation TEXT NOT NULL CHECK(operation IN ('append','edit','recall','delete')),
  provider TEXT NOT NULL,
  channel TEXT NOT NULL CHECK(channel IN ('normal','proactive','task')),
  conversation_id TEXT NOT NULL,
  message_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq>=0),
  source TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL CHECK(state IN
    ('pending','retry','unknown','unavailable','failed','accepted','received',
     'displayed','read','cancelled','superseded')),
  accepted_at INTEGER,
  hint_received_at INTEGER,
  received_at INTEGER,
  displayed_at INTEGER,
  read_at INTEGER,
  cancelled_at INTEGER,
  attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts>=0),
  next_attempt_at INTEGER,
  lease_until INTEGER,
  last_error TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  UNIQUE(account_id,device_id,binding_generation,intent_key,revision)
);
CREATE INDEX notification_deliveries_due
  ON notification_deliveries(state,next_attempt_at);
CREATE INDEX notification_deliveries_message
  ON notification_deliveries(account_id,conversation_id,message_id,seq);
CREATE INDEX notification_deliveries_binding
  ON notification_deliveries(account_id,device_id,binding_generation,state);
''',
);

/// R3/N2 notification receipts (迁移 1325).
///
/// First fact wins per `(delivery_id, kind)`: duplicates and reordered uploads
/// are idempotent and never overwrite the first recorded fact. `occurred_at`
/// is the device-reported time (sanitised for clock skew) and `received_at` is
/// the host clock when the receipt was stored, so an offline upload never
/// distorts the timeline.
const notificationReceiptsMigration = Migration(
  1325,
  'notification receipts',
  '''
CREATE TABLE notification_receipts (
  delivery_id TEXT NOT NULL REFERENCES notification_deliveries(delivery_id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK(kind IN ('hint','received','displayed','read')),
  occurred_at INTEGER NOT NULL,
  received_at INTEGER NOT NULL,
  PRIMARY KEY(delivery_id,kind)
);
CREATE INDEX notification_receipts_received
  ON notification_receipts(received_at);
''',
);

/// Ordered push migrations appended to the default plan.
const pushMigrations = <Migration>[
  pushDeviceBindingsMigration,
  notificationDeliveriesMigration,
  notificationReceiptsMigration,
];
