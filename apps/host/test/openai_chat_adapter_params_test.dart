import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/binding_params.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:test/test.dart';

const _secret = 'sk-local-placeholder-test';
const _turns = [ChatTurn(role: 'user', content: '你好')];

GuardedResponse _response() => GuardedResponse(
  statusCode: 200,
  headers: {},
  body: utf8.encode(
    jsonEncode({
      'choices': [
        {
          'message': {'role': 'assistant', 'content': 'ok'},
        },
      ],
      'usage': {'prompt_tokens': 1, 'completion_tokens': 1, 'total_tokens': 2},
    }),
  ),
);

void main() {
  late Map<String, dynamic> payload;
  late Uri uri;
  late OpenAiCompatibleChatAdapter adapter;

  setUp(() {
    adapter = OpenAiCompatibleChatAdapter.withRequest((
      method,
      target, {
      headers = const {},
      body,
    }) async {
      uri = target;
      payload = jsonDecode(utf8.decode(body!)) as Map<String, dynamic>;
      return Ok(_response());
    });
  });

  test('sends temperature, top_p, max_tokens, stream:false and JSON mode', () async {
    final result = await adapter.chat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: _secret,
      model: 'deepseek-chat',
      messages: _turns,
      params: const BindingParams(
        temperature: 0.7,
        topP: 0.9,
        thinking: false,
        jsonMode: true,
        maxTokens: 321,
      ),
    );
    expect(result.isOk, true);
    expect(payload['temperature'], 0.7);
    expect(payload['top_p'], 0.9);
    expect(payload['max_tokens'], 321);
    expect(payload['stream'], false);
    expect(payload['response_format'], {'type': 'json_object'});
    expect(payload['thinking'], {'type': 'disabled'});
    expect(payload.containsKey('enable_thinking'), isFalse);
    expect(uri.toString(), 'https://api.example/v1/chat/completions');
  });

  test('explicit maxTokens wins over binding params', () async {
    await adapter.chat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: _secret,
      model: 'deepseek-chat',
      messages: _turns,
      maxTokens: 17,
      params: const BindingParams(maxTokens: 321),
    );
    expect(payload['max_tokens'], 17);
  });

  test('Qwen compatible thinking off uses enable_thinking and /no_think', () async {
    await adapter.chat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: _secret,
      model: 'qwen3:0.6b',
      messages: const [
        ChatTurn(role: 'system', content: 'json only'),
        ChatTurn(role: 'user', content: '你好'),
      ],
      params: const BindingParams(thinking: false, jsonMode: true),
    );
    expect(payload['enable_thinking'], false);
    expect(payload.containsKey('thinking'), isFalse);
    final messages = payload['messages'] as List;
    expect(messages.last['content'], '你好 /no_think');
  });

  test('binding params unchanged when omitted', () async {
    await adapter.chat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: _secret,
      model: 'deepseek-chat',
      messages: _turns,
    );
    expect(payload.containsKey('temperature'), isFalse);
    expect(payload.containsKey('top_p'), isFalse);
    expect(payload.containsKey('response_format'), isFalse);
    expect(payload.containsKey('thinking'), isFalse);
    expect(payload.containsKey('max_tokens'), isFalse);
  });

  test('timeout from binding turns a slow request into safe modelUnavailable',
      () async {
    final never = Completer<Result<GuardedResponse>>();
    adapter = OpenAiCompatibleChatAdapter.withRequest((
      method,
      target, {
      headers = const {},
      body,
    }) => never.future);
    final result = await adapter.chat(
      baseUrl: Uri.parse('https://api.example/v1'),
      apiKey: _secret,
      model: 'deepseek-chat',
      messages: _turns,
      timeout: const Duration(milliseconds: 20),
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect('$result', isNot(contains(_secret)));
  });

  test('invalid parameter bounds are rejected before any request', () async {
    var requests = 0;
    adapter = OpenAiCompatibleChatAdapter.withRequest((
      method,
      target, {
      headers = const {},
      body,
    }) async {
      requests++;
      return Ok(_response());
    });
    for (final params in [
      const BindingParams(temperature: -0.1),
      const BindingParams(temperature: 2.1),
      const BindingParams(topP: 0),
      const BindingParams(topP: 1.1),
      const BindingParams(maxTokens: 0),
      const BindingParams(timeoutMs: 0),
    ]) {
      final result = await adapter.chat(
        baseUrl: Uri.parse('https://api.example/v1'),
        apiKey: _secret,
        model: 'deepseek-chat',
        messages: _turns,
        params: params,
      );
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    }
    expect(requests, 0);
  });
}
