/// 鲸言鲸语领域原语。
///
/// 这一层只放"全系统都必须认同的词汇与不变量"，不放业务编排：
/// 标识、结果类型、时钟、可见性范围、记忆分层、token 预算分层。
/// 需求依据见 `docs/architecture/01-layering.md`。
library;

export 'src/audience.dart';
export 'src/budget.dart';
export 'src/clock.dart';
export 'src/ids.dart';
export 'src/memory.dart';
export 'src/notify/push_contracts.dart';
export 'src/persona_dynamic_p2.dart';
export 'src/persona_prompt_plan.dart';
export 'src/persona_v2.dart';
export 'src/persona_v2_prompt.dart';
export 'src/prompt_budget.dart';
export 'src/result.dart';
export 'src/time/iana_time_zone.dart';
export 'src/time/schedule_time_resolver.dart';
export 'src/r3_agent_tools.dart';
export 'r3_contracts.dart';
