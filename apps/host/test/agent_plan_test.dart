import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_host/src/agent/agent_plan.dart';
import 'package:test/test.dart';

void main() {
  group('agentPlanSteps', () {
    test('numbered and bulleted lines become marker-free steps', () {
      final steps = agentPlanSteps(
        '1. Read the failing test\r\n'
        '2) Patch the parser\n'
        '- Run the suite\n'
        '* Report the result\n',
      );
      expect(steps, [
        'Read the failing test',
        'Patch the parser',
        'Run the suite',
        'Report the result',
      ]);
    });

    test('a prose answer with no step markers produces no steps', () {
      expect(
        agentPlanSteps('I will look into the report and reply shortly.'),
        isEmpty,
      );
      expect(agentPlanSteps(''), isEmpty);
      expect(agentPlanSteps('\n\n  \n'), isEmpty);
    });

    test('at most six steps survive, in order', () {
      final text = [
        for (var index = 1; index <= 10; index++) '$index. step $index',
      ].join('\n');
      expect(agentPlanSteps(text), [
        'step 1',
        'step 2',
        'step 3',
        'step 4',
        'step 5',
        'step 6',
      ]);
    });

    test('a long step is truncated to the rune budget', () {
      final steps = agentPlanSteps('1. ${'a' * 500}');
      expect(steps, hasLength(1));
      expect(steps.single.length, agentPlanMaxStepRunes);
      expect(steps.single, 'a' * agentPlanMaxStepRunes);
    });

    test('multi-line whitespace never survives inside one step', () {
      final steps = agentPlanSteps('1. first\t\tpart\n   still first');
      expect(steps, ['first part']);
    });

    test('secret-shaped assignments and bearer tokens are redacted', () {
      final steps = agentPlanSteps(
        '1. set token={{SECRET_2r2ssgrj}} then reload\n'
        '2. send Authorization: Bearer {{SECRET_5l1w0zfr}} upstream\n',
      );
      expect(steps, [
        'set token=[REDACTED] then reload',
        'send Authorization: Bearer [REDACTED] upstream',
      ]);
    });

    test('redaction keeps ordinary words that merely contain a key name', () {
      expect(agentPlanSteps('1. rotate the tokenizer cache'), [
        'rotate the tokenizer cache',
      ]);
    });
  });

  group('agentPlanRequest', () {
    test('an empty plan leaves the owner request untouched', () {
      expect(agentPlanRequest('do the work', const []), 'do the work');
    });

    test('the plan is numbered ahead of the owner request', () {
      expect(
        agentPlanRequest('do the work', const ['read', 'patch']),
        'Plan (internal, bounded):\n'
        '1. read\n'
        '2. patch\n'
        '\n'
        'Request:\n'
        'do the work',
      );
    });
  });

  group('AgentPlanner', () {
    test('the planning turn offers the harness plan prompt and no tools', () async {
      Context? seen;
      final planner = AgentPlanner(
        model: _model,
        stream: (model, context, {cancelToken}) {
          seen = context;
          return _reply('1. look at the code');
        },
      );
      expect(await planner.plan('fix the bug'), ['look at the code']);
      expect(seen!.systemPrompt, builtinPlanAgent.systemPrompt);
      expect(seen!.tools, isEmpty);
      expect((seen!.messages.single as UserMessage).content, 'fix the bug');
    });

    test('a hung planning turn is abandoned instead of held', () async {
      final planner = AgentPlanner(
        model: _model,
        // A provider that never pushes a terminal event must not hold the run.
        stream: (model, context, {cancelToken}) => AssistantMessageEventStream(),
        timeout: const Duration(milliseconds: 20),
      );
      final stopwatch = Stopwatch()..start();
      expect(await planner.plan('fix the bug'), isEmpty);
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('a provider failure degrades to no plan', () async {
      final planner = AgentPlanner(
        model: _model,
        stream: (model, context, {cancelToken}) {
          throw StateError('provider exploded');
        },
      );
      expect(await planner.plan('fix the bug'), isEmpty);
    });
  });
}

const _model = Model(
  id: 'fake-model',
  api: 'openai-completions',
  provider: 'fake',
  baseUrl: 'https://models.example/v1',
  contextWindow: 32768,
  maxTokens: 1024,
);

AssistantMessageEventStream _reply(String text) {
  final stream = AssistantMessageEventStream();
  const usage = Usage(
    input: 2,
    output: 1,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: 3,
    cost: UsageCost(),
  );
  final message = AssistantMessage(
    content: [TextContent(text: text)],
    api: _model.api,
    provider: _model.provider,
    model: _model.id,
    usage: usage,
    stopReason: StopReason.stop,
    timestamp: DateTime.utc(2026, 12, 11),
  );
  stream.push(StartEvent(partial: message));
  stream.push(TextDeltaEvent(contentIndex: 0, delta: text, partial: message));
  stream.push(DoneEvent(reason: StopReason.stop, message: message));
  stream.end();
  return stream;
}
