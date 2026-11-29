/// M07 brain - product-shipped starter content for the three-layer meme
/// library (FR-47 general layer) and the lightweight domain knowledge packs
/// (FR-47 领域知识面).
///
/// This file is data only: no IO, no network, no model calls. Product releases
/// may revise the general layer; user/circle layers and operator-maintained
/// RSS/hotspot sources are separate follow-up slices. Every shipped meme is a
/// short social reaction: no facts, promises, user/world claims or invented
/// life events, so an S1 hit can never become a factual assertion.
library;

import 'meme_library.dart';
import 'domain_packs.dart';

/// General-layer memes shipped with the product (FR-47).
///
/// Each entry is curated slang with a short reply (<= 30 code points) and
/// deterministic triggers. `occasion` stays null so the same reaction works in
/// private and group chats until per-layer curation lands.
List<Meme> builtinGeneralMemes() => <Meme>[
  Meme(
    id: 'general-haha',
    layer: MemeLayer.general,
    reply: '哈哈哈',
    regexTriggers: <String>[r'哈{3,}', r'笑死'],
  ),
  Meme(
    id: 'general-666',
    layer: MemeLayer.general,
    reply: '666',
    keywords: <String>['666', '六六六'],
  ),
  Meme(
    id: 'general-juele',
    layer: MemeLayer.general,
    reply: '绝了',
    keywords: <String>['绝了', '真的绝'],
  ),
  Meme(
    id: 'general-haojiahuo',
    layer: MemeLayer.general,
    reply: '好家伙',
    keywords: <String>['好家伙'],
  ),
  Meme(
    id: 'general-pofang',
    layer: MemeLayer.general,
    reply: '抱抱，别破防',
    keywords: <String>['破防'],
  ),
  Meme(
    id: 'general-yyds',
    layer: MemeLayer.general,
    reply: 'YYDS',
    keywords: <String>['yyds', 'YYDS', '永远的神'],
  ),
  Meme(
    id: 'general-bengbuzhu',
    layer: MemeLayer.general,
    reply: '绷不住了',
    keywords: <String>['绷不住', '绷不住了'],
  ),
  Meme(
    id: 'general-woqu',
    layer: MemeLayer.general,
    reply: '我去',
    keywords: <String>['我去'],
  ),
  Meme(
    id: 'general-emo',
    layer: MemeLayer.general,
    reply: '摸摸头',
    keywords: <String>['emo', 'emo了', 'EMO'],
  ),
  Meme(
    id: 'general-lipu',
    layer: MemeLayer.general,
    reply: '确实离谱',
    keywords: <String>['离谱'],
  ),
  Meme(
    id: 'general-chongya',
    layer: MemeLayer.general,
    reply: '冲呀',
    keywords: <String>['冲鸭', '冲呀'],
  ),
  Meme(
    id: 'general-wuyu',
    layer: MemeLayer.general,
    reply: '无语住了',
    keywords: <String>['无语', '无语了'],
  ),
];

/// Lightweight starter domain cards (FR-47 领域知识面).
///
/// Each pack renders to at most 500 code points. `hotspots` is intentionally
/// empty: operator-side fetching/RSS review is not implemented, so the product
/// must not pretend to know current hot topics. The `stance` part is filled
/// from the persona P1 layer at request time by [DomainRegistryResolver].
List<DomainPack> builtinDomainPacks() => <DomainPack>[
  DomainPack(
    domain: '美食',
    keywords: <String>[
      '吃什么',
      '好吃',
      '美食',
      '火锅',
      '奶茶',
      '做饭',
      '菜谱',
      '外卖',
      '咖啡',
    ],
    glossary: '按菜系、口味和做法聊：川菜偏麻辣，粤菜偏鲜甜；家常菜讲究火候和调味顺序。',
  ),
  DomainPack(
    domain: '游戏',
    keywords: <String>[
      '游戏',
      '抽卡',
      '开黑',
      '上分',
      '单机',
      '电竞',
      '版本更新',
      '手游',
    ],
    glossary: '按玩法、版本和体验聊：单机看剧情与手感，联机看配合与平衡；抽卡类看概率与保底。',
  ),
  DomainPack(
    domain: '影视',
    keywords: <String>[
      '电影',
      '电视剧',
      '追剧',
      '综艺',
      '票房',
      '番剧',
      '动漫',
      '影评',
    ],
    glossary: '按类型、叙事和制作聊：剧情片重人物弧光，喜剧重节奏，动画重作画与演出。',
  ),
  DomainPack(
    domain: '编程',
    keywords: <String>[
      '代码',
      '编程',
      'bug',
      '重构',
      '函数',
      '接口',
      '数据库',
      'dart',
      'flutter',
      'python',
    ],
    glossary: '按语言、工程和调试聊：先复现再定位，接口边界与错误处理比技巧更重要。',
  ),
];

/// Renders the persona P1 layer into a bounded domain stance string.
///
/// The persona card is the source of the AI's preferences; this helper only
/// concatenates already-authorized P1 entries (never P0 boundaries or P2 mood)
/// and truncates the result so a single card can never blow the 500-code-point
/// per-domain injection cap. The text is ephemeral context for one S2 turn.
String renderPersonaStance(Map<String, String> p1, {int maxChars = 180}) {
  if (p1.isEmpty || maxChars <= 0) return '';
  final parts = <String>[
    for (final entry in p1.entries)
      if (entry.value.trim().isNotEmpty) '${entry.key}：${entry.value}',
  ];
  if (parts.isEmpty) return '';
  final joined = parts.join('；');
  final runes = joined.runes.toList(growable: false);
  if (runes.length <= maxChars) return joined;
  return '${String.fromCharCodes(runes.take(maxChars - 1))}…';
}