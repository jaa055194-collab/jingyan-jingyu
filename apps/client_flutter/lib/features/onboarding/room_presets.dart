/// 初次设置 ·「创建你的房间」的一个预设：用户点选的标签，以及它对应的宿主别墅风格。
///
/// 预设只是本机确定性 brief 的入口：真正的布局由
/// `features/world/own_villa_layout.dart` 的 `buildOwnVillaRooms` 生成，
/// 预览与最终保存走同一条生成与保存链。
class OnboardingRoomPreset {
  const OnboardingRoomPreset({
    required this.id,
    required this.label,
    required this.style,
  });

  /// 引导第 2 步传入 `generateRoom` 的稳定 id。
  final String id;

  /// 界面上展示给用户的名字。
  final String label;

  /// 宿主 `RoomStyle` 线值（`seaside`、`forest`、`modern`、`cyber`、
  /// `chinese_courtyard`），确认后按它保存。
  final String style;
}

/// 引导第 2 步的三个预设（顺序即界面展示顺序）。
const Map<String, OnboardingRoomPreset> onboardingRoomPresets =
    <String, OnboardingRoomPreset>{
      'quiet': OnboardingRoomPreset(
        id: 'quiet',
        label: '安静书房',
        style: 'modern',
      ),
      'creative': OnboardingRoomPreset(
        id: 'creative',
        label: '创作空间',
        style: 'cyber',
      ),
      'garden': OnboardingRoomPreset(
        id: 'garden',
        label: '花园小屋',
        style: 'chinese_courtyard',
      ),
    };
