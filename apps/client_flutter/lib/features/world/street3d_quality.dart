/// Explicit 3D street quality tiers (R3/W6).
///
/// The host only chooses the tier; the page's `quality.js` table interprets it
/// (`profileVersion` 1): pixel-ratio cap and shadow-map edge per tier, while
/// anti-aliasing, the real interior GLBs, the same residents and the same
/// actions stay identical on every tier (quality first). W6 hosts send
/// `adaptiveResolution: false`, so the page keeps `renderScale = 1`.
enum Street3DQuality {
  low('low', '低耗', '像素比 1× · 阴影贴图 1024²'),
  mid('mid', '均衡', '像素比最高 1.5× · 阴影贴图 2048²'),
  high('high', '高清', '像素比最高 2× · 阴影贴图 2048²');

  const Street3DQuality(this.wire, this.label, this.detail);

  /// Value sent in `hello-ack.config.quality`.
  final String wire;

  /// User-facing tier name shown in Settings.
  final String label;

  /// Short description of what the tier changes.
  final String detail;

  /// Unknown or missing values fall back to [high], like the page does.
  static Street3DQuality fromWire(Object? value) => switch (value) {
    'low' => Street3DQuality.low,
    'mid' => Street3DQuality.mid,
    _ => Street3DQuality.high,
  };
}

/// Default tier for both 3D entries until the user picks another one.
const street3dDefaultQuality = Street3DQuality.high;
