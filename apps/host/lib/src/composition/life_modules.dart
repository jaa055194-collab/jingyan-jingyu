import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/request_time_snapshot.dart';
import '../ai/life/life_module.dart';
import '../ai/life/life_persona_sync.dart';
import '../ai/life/life_presence.dart';
import '../ai/life/life_rules.dart';
import '../ai/life/life_scheduler.dart';
import '../ai/life/life_service.dart';
import '../ai/life/owner_model_proactive.dart';
import '../ai/life/owner_model_proactive_module.dart';
import '../ai/life/owner_rule_greeting.dart';
import '../ai/life/owner_rule_greeting_module.dart';
import '../ai/life/proactive_history.dart';
import '../ai/life/proactive_life_context.dart';
import '../messages/sqlite_message_store.dart';
import '../models/model_runtime.dart';
import '../world/journey.dart';
import '../world/presence.dart';
import '../world/sqlite_presence_service.dart';
import 'composition_inputs.dart';

typedef LifeInputs = ({
  StoragePorts storage,
  Clock clock,
  ModelRuntime? runtime,
  SqliteMessageStore messages,
  SqlitePresenceService presence,
  WorldJourneyService journeys,
  AiLifeActionService? actions,
});

typedef LifeComposition = ({
  OwnerRuleGreetingModule ownerRuleGreetingModule,
  OwnerModelProactiveModule ownerModelProactiveModule,
  LifeModule lifeModule,
});

LifeComposition composeLife(LifeInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final runtime = inputs.runtime;
  final lifeScheduler = runtime == null
      ? null
      : LifeScheduler(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: runtime.chat,
        );
  final lifePresence = LifePresenceBridge(
    database: storage.database,
    presence: inputs.presence,
    clock: clock,
    journeys: inputs.journeys,
    actions: inputs.actions,
  );
  final lifeService = LifeService(
    database: storage.database,
    clock: clock,
    ruleSelector: defaultLifeRuleSelector(random: Random.secure()),
    gapThreshold: const Duration(minutes: 5),
    scheduler: lifeScheduler,
    presenceBridge: lifePresence,
  );
  final lifePersonaSync = LifePersonaSync(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final proactiveHistory = ProactiveHistoryStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final proactiveLife = lifeScheduler == null
      ? null
      : LifeProactiveContext(scheduler: lifeScheduler);
  return (
    ownerRuleGreetingModule: OwnerRuleGreetingModule(
      OwnerRuleGreeting(
        database: storage.database,
        messages: inputs.messages,
        clock: clock,
        proactiveHistory: proactiveHistory,
      ),
    ),
    ownerModelProactiveModule: OwnerModelProactiveModule(
      runtime == null
          ? OwnerModelProactive.withoutModel(
              database: storage.database,
              messages: inputs.messages,
              clock: clock,
              lifeContext: proactiveLife,
              history: proactiveHistory,
            )
          : OwnerModelProactive(
              database: storage.database,
              messages: inputs.messages,
              clock: clock,
              chat: runtime.chat,
              lifeContext: proactiveLife,
              history: proactiveHistory,
              requestTimeClock: RequestTimeClock(clock: clock),
              cipher: storage.cipher,
            ),
    ),
    lifeModule: LifeModule(
      database: storage.database,
      clock: clock,
      service: lifeService,
      personaSync: lifePersonaSync,
      scheduler: lifeScheduler,
      presenceBridge: lifePresence,
    ),
  );
}
