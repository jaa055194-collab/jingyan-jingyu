import 'package:client_flutter/features/ai_config/proactive_plan_status.dart';
import 'package:client_flutter/net/proactive_plan_projection.dart';
import 'package:client_flutter/net/time_zone_fields.dart';
import 'package:flutter_test/flutter_test.dart';

List<String> idsOf(List<ProactivePlanLine> lines) =>
    [for (final line in lines) line.id];

String textOf(List<ProactivePlanLine> lines, String id) =>
    lines.firstWhere((line) => line.id == id).text;

void main() {
  test('旧宿主未提供投影时只显示时区来源与显式降级，不伪造下次计划', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection.empty,
      enabled: true,
      globalBlocked: false,
      legacyOffsetMinutes: 480,
    );
    expect(idsOf(lines), ['zone-effective', 'projection-missing']);
    expect(textOf(lines, 'zone-effective'), contains('仅固定偏移 UTC+08:00'));
    expect(textOf(lines, 'zone-effective'), contains('不会随夏令时变化'));
    expect(textOf(lines, 'projection-missing'), contains('宿主未提供'));
    expect(lines.every((line) => !line.problem), isTrue);
  });

  test('两者皆缺时显示时区未知并标为问题', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection.empty,
      enabled: false,
      globalBlocked: false,
      legacyOffsetMinutes: null,
    );
    expect(textOf(lines, 'zone-effective'), contains('未知'));
    expect(lines.first.problem, isTrue);
  });

  test('IANA 时区、静默顺延、补发截止与待处理状态逐行展示', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'Asia/Shanghai',
        zoneRevision: 2,
        timeZoneSource: TimeZoneSource.iana,
        effectiveOffsetMinutes: 480,
        zoneDataVersion: '2026e',
        catchUpMinutes: 15,
        nextNominalLocal: '2026-12-20 07:30',
        nextNominalAtUtc: DateTime.utc(2026, 12, 19, 23, 30),
        nextDueLocal: '2026-12-20 08:00',
        nextDueUtc: DateTime.utc(2026, 12, 20),
        nextCatchUpUntilUtc: DateTime.utc(2026, 12, 20, 0, 15),
        nextPlanLocalDay: '2026-12-20',
        nextPlanSlot: 450,
        nextDeferredByQuiet: true,
        pendingState: ProactivePendingState.scheduled,
        asOf: DateTime.utc(2026, 12, 19, 13),
      ),
      enabled: true,
      globalBlocked: false,
      legacyOffsetMinutes: 480,
    );
    expect(idsOf(lines), containsAll(<String>[
      'zone-effective',
      'next-nominal',
      'next-nominal-utc',
      'next-due',
      'catch-up',
      'pending',
      'as-of',
    ]));
    expect(textOf(lines, 'zone-effective'), contains('Asia/Shanghai'));
    expect(textOf(lines, 'zone-effective'), contains('tzdb 2026e'));
    expect(textOf(lines, 'zone-effective'), contains('UTC+08:00'));
    expect(textOf(lines, 'next-nominal'), '下次计划（本地名义时刻）：2026-12-20 07:30（Asia/Shanghai）');
    expect(textOf(lines, 'next-nominal-utc'), contains('2026-12-19T23:30:00.000Z'));
    expect(textOf(lines, 'next-due'), contains('静默顺延'));
    expect(textOf(lines, 'next-due'), contains('2026-12-20 08:00'));
    expect(textOf(lines, 'next-due'), contains('2026-12-20T00:00:00.000Z'));
    expect(textOf(lines, 'catch-up'), contains('15 分钟内可补发'));
    expect(textOf(lines, 'catch-up'), contains('2026-12-20T00:15:00.000Z'));
    expect(textOf(lines, 'pending'), '待处理状态：已排程');
    expect(lines.every((line) => !line.problem), isTrue);
  });

  test('未被静默顺延时如实标注', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'America/New_York',
        timeZoneSource: TimeZoneSource.iana,
        nextNominalLocal: '2026-03-08 02:30',
        nextNominalAtUtc: DateTime.utc(2026, 3, 8, 7),
        nextDueLocal: '2026-03-08 03:00',
        nextDueUtc: DateTime.utc(2026, 3, 8, 7),
        nextDeferredByQuiet: false,
        asOf: DateTime.utc(2026, 3, 7, 13),
      ),
      enabled: true,
      globalBlocked: false,
      legacyOffsetMinutes: -300,
    );
    expect(textOf(lines, 'next-due'), contains('未被静默顺延'));
  });

  test('quota_ai_cooldown 解释跨夏令时相邻两日只隔 23 小时', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'America/New_York',
        timeZoneSource: TimeZoneSource.iana,
        pendingState: ProactivePendingState.blocked,
        pendingReason: 'quota_ai_cooldown',
        asOf: DateTime.utc(2026, 3, 8, 12, 5),
      ),
      enabled: true,
      globalBlocked: false,
      legacyOffsetMinutes: -300,
    );
    final pending = textOf(lines, 'pending');
    expect(pending, contains('AI 级 24 小时冷却未到'));
    expect(pending, contains('夏令时切换日只隔 23 小时'));
    expect(pending, contains('属预期行为，不是故障'));
    expect(lines.firstWhere((line) => line.id == 'pending').problem, isTrue);
  });

  test('上次跳过原因与宿主明细原样展示，未知原因码不猜测', () {
    final lines = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'Asia/Shanghai',
        timeZoneSource: TimeZoneSource.iana,
        lastAttemptAt: DateTime.utc(2026, 12, 18, 23, 30),
        lastSkipAt: DateTime.utc(2026, 12, 18, 23, 45),
        lastSkipReason: ProactiveSkipReason.expired,
        lastSkipDetail: 'validity_elapsed',
        pendingState: ProactivePendingState.scheduled,
        pendingReason: 'quiet:beyond_validity',
        asOf: DateTime.utc(2026, 12, 19, 13),
      ),
      enabled: true,
      globalBlocked: false,
      legacyOffsetMinutes: 480,
    );
    expect(textOf(lines, 'last-attempt'), contains('2026-12-18T23:30:00.000Z'));
    expect(textOf(lines, 'last-skip'), contains('15 分钟补发窗已过'));
    expect(textOf(lines, 'last-skip'), contains('validity_elapsed'));
    expect(textOf(lines, 'last-skip'), contains('2026-12-18T23:45:00.000Z'));
    expect(textOf(lines, 'pending'), contains('quiet:beyond_validity'));
  });

  test('人工停止：账户级停止与逐 AI 关闭分别说明', () {
    final global = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'Asia/Shanghai',
        timeZoneSource: TimeZoneSource.iana,
        asOf: DateTime.utc(2026, 12, 19, 13),
      ),
      enabled: false,
      globalBlocked: true,
      legacyOffsetMinutes: 480,
    );
    expect(textOf(global, 'stopped'), contains('账户级停止已开启'));

    final perAi = buildProactivePlanLines(
      plan: ProactivePlanProjection(
        timeZoneId: 'Asia/Shanghai',
        timeZoneSource: TimeZoneSource.iana,
        asOf: DateTime.utc(2026, 12, 19, 13),
      ),
      enabled: false,
      globalBlocked: false,
      legacyOffsetMinutes: 480,
    );
    expect(textOf(perAi, 'stopped'), contains('主动联系授权已关闭'));
  });
}
