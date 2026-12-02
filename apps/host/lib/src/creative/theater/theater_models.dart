/// CR-05 双人小剧场端口与值对象。
///
/// 真实模型由宿主后续显式接入；默认 [UnavailableTheaterNarrator] 只返回
/// configurationRequired，不生成占位叙述。风格规则只能进入展示文本副本，
/// 本文件的模型输入结构刻意不包含 preset、model 或 systemPrompt。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 已落库的一个原始剧场回合，供叙述者读取；不是展示格式化后的文本。
final class TheaterNarrationTurn {
  const TheaterNarrationTurn({
    required this.sequence,
    required this.userInput,
    required this.narration,
  });

  final int sequence;
  final String userInput;
  final String narration;
}

/// 一次叙述调用的完整有界输入。
final class TheaterNarrationRequest {
  TheaterNarrationRequest({
    required this.worldBook,
    required this.background,
    required List<TheaterNarrationTurn> history,
    required this.input,
  }) : history = List<TheaterNarrationTurn>.unmodifiable(history);

  final String worldBook;
  final String background;
  final List<TheaterNarrationTurn> history;
  final String input;
}

/// AI 叙述者与 NPC 的可注入端口。
abstract class TheaterNarrator {
  Future<Result<String>> narrate(TheaterNarrationRequest request);
}

/// 默认无模型能力：错误显式要求配置，绝不伪造叙述。
final class UnavailableTheaterNarrator implements TheaterNarrator {
  const UnavailableTheaterNarrator();

  @override
  Future<Result<String>> narrate(TheaterNarrationRequest request) async => err(
    FailureCode.modelUnavailable,
    'Theater narrator is not configured',
    const <String, Object?>{'configurationRequired': true},
  );
}

/// 社区正则/宏包中唯一允许的呈现层规则。
final class TheaterStyleRule {
  const TheaterStyleRule({required this.pattern, required this.replacement});

  final String pattern;
  final String replacement;

  Map<String, Object?> toJson() => <String, Object?>{
    'pattern': pattern,
    'replacement': replacement,
  };
}
