import 'package:jingyu_core/jingyu_core.dart';

import '../creative/canvas/canvas_module.dart';
import '../creative/canvas/canvas_service.dart';
import '../creative/capsules/time_capsule_service.dart';
import '../creative/capsules/time_capsules_module.dart';
import '../creative/creative_activity_writer.dart';
import '../creative/creative_adapters.dart';
import '../creative/creative_authorization_module.dart';
import '../creative/creative_time.dart';
import '../creative/gifts/gifts_module.dart';
import '../creative/gifts/gifts_service.dart';
import '../creative/goals/goal_service.dart';
import '../creative/goals/goals_module.dart';
import '../creative/hosting/hosting_module.dart';
import '../creative/hosting/hosting_service.dart';
import '../creative/mood/mood_module.dart';
import '../creative/mood/mood_service.dart';
import '../creative/museum/museum_module.dart';
import '../creative/museum/museum_service.dart';
import '../creative/radio/radio_models.dart';
import '../creative/radio/radio_module.dart';
import '../creative/radio/radio_service.dart';
import '../creative/radio/sqlite_radio_store.dart';
import '../creative/reports/reports_module.dart';
import '../creative/reports/reports_service.dart';
import '../creative/reports/sqlite_reports_store.dart';
import '../creative/sqlite_creative_authorization_store.dart';
import '../creative/theater/theater_module.dart';
import '../creative/theater/theater_service.dart';
import '../creative/voicemail/voicemail_module.dart';
import '../creative/voicemail/voicemail_service.dart';
import '../messages/sqlite_message_store.dart';
import '../storage/sqlite_audit_log.dart';
import 'composition_inputs.dart';

typedef CreativeInputs = ({
  StoragePorts storage,
  Clock clock,
  AuthPorts auth,
  SqliteMessageStore messages,
});

typedef CreativeComposition = ({
  CreativeAuthorizationModule creativeAuthorizationModule,
  GoalsModule goalsModule,
  ReportsModule reportsModule,
  RadioModule radioModule,
  TimeCapsulesModule timeCapsulesModule,
  CanvasModule canvasModule,
  VoicemailModule voicemailModule,
  MoodModule moodModule,
  HostingModule hostingModule,
  GiftsModule giftsModule,
  MuseumModule museumModule,
  TheaterModule theaterModule,
});

CreativeComposition composeCreative(CreativeInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final creativeAuthorization = SqliteCreativeAuthorizationStore(
    database: storage.database,
    clock: clock,
  );
  final creativeActivityWriter = SqliteCreativeActivityWriter(
    database: storage.database,
  );
  final creativeDirectory = CreativeTargetDirectory(
    database: storage.database,
    authorization: creativeAuthorization,
  );
  final creativeActivity = SqliteCreativeActivitySource(
    database: storage.database,
  );
  final goalsService = GoalService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  const creativeTimeZone = UserTimeZone(Duration.zero);
  final reportsService = ReportsService(
    store: SqliteReportsStore(database: storage.database),
    activitySource: creativeActivity,
    clock: clock,
    timeZone: creativeTimeZone,
    targetProvider: SqliteReportTargetProvider(creativeDirectory),
    letterWriter: const TemplateReportLetterWriter(),
    generationEnabled: false,
  );
  final radioService = RadioService(
    store: SqliteRadioStore(database: storage.database),
    scriptSource: const TemplateRadioScriptSource(),
    voice: const UnavailableCreativeVoiceSynthesizer(),
    generationEnabled: false,
    clock: clock,
    timeZone: creativeTimeZone,
    targetProvider: SqliteRadioTargetProvider(
      directory: creativeDirectory,
      voices: SqliteCreativeVoiceDirectory(database: storage.database),
    ),
  );
  final timeCapsuleService = TimeCapsuleService(
    database: storage.database,
    cipher: storage.cipher,
    store: inputs.messages,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final canvasService = CanvasService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final voicemailService = VoicemailService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    attachmentExists:
        (
          tx, {
          required String ownerAccountId,
          required String attachmentId,
        }) async {
          final rows = await tx.query(
            'SELECT owner_account_id, kind, mime FROM attachments WHERE id=?',
            [attachmentId],
          );
          if (rows.isEmpty) return false;
          final row = rows.single;
          return row['owner_account_id'] == ownerAccountId &&
              row['kind'] == 'voice' &&
              (row['mime']! as String).startsWith('audio/');
        },
  );
  final moodService = MoodService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final hostingService = HostingService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final giftsService = GiftsService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final museumService = MuseumService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final theaterService = TheaterService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  return (
    creativeAuthorizationModule: CreativeAuthorizationModule(
      store: creativeAuthorization,
      activityWriter: creativeActivityWriter,
    ),
    goalsModule: GoalsModule(
      service: goalsService,
      authenticate: inputs.auth.authenticate,
    ),
    reportsModule: ReportsModule(service: reportsService, enableTimer: false),
    radioModule: RadioModule(service: radioService, enableTimer: false),
    timeCapsulesModule: TimeCapsulesModule(
      service: timeCapsuleService,
      authenticate: inputs.auth.authenticate,
    ),
    canvasModule: CanvasModule(
      service: canvasService,
      authenticate: inputs.auth.authenticate,
    ),
    voicemailModule: VoicemailModule(
      service: voicemailService,
      authenticate: inputs.auth.authenticate,
    ),
    moodModule: MoodModule(
      service: moodService,
      authenticate: inputs.auth.authenticate,
    ),
    hostingModule: HostingModule(
      service: hostingService,
      authenticate: inputs.auth.authenticate,
    ),
    giftsModule: GiftsModule(
      service: giftsService,
      authenticate: inputs.auth.authenticate,
    ),
    museumModule: MuseumModule(
      service: museumService,
      authenticate: inputs.auth.authenticate,
    ),
    theaterModule: TheaterModule(
      service: theaterService,
      authenticate: inputs.auth.authenticate,
    ),
  );
}
