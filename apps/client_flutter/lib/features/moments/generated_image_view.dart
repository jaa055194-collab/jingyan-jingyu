import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// 宿主生成图片的有界展示：固定容器、圆角、诚实的加载/失败状态。
///
/// 图片不是本地 mock；只渲染宿主附件路由校验后的 PNG/JPEG/GIF/WebP/BMP 字节。
/// 图片读取不会改变容器尺寸，避免正文、点赞和审批按钮因回执发生跳动。
class Ac12GeneratedImage extends StatefulWidget {
  const Ac12GeneratedImage({
    super.key,
    required this.boxKey,
    required this.loadingKey,
    required this.imageKey,
    required this.errorKey,
    required this.load,
    this.identity,
    this.semanticLabel = '宿主生成图片',
  });

  final Key boxKey;
  final Key loadingKey;
  final Key imageKey;
  final Key errorKey;
  final Future<Uint8List> Function() load;

  /// 稳定的资源身份（动态/日记 id）；未提供时不因父级重建重新下载。
  final String? identity;
  final String semanticLabel;

  @override
  State<Ac12GeneratedImage> createState() => _Ac12GeneratedImageState();
}

class _Ac12GeneratedImageState extends State<Ac12GeneratedImage> {
  late Future<Uint8List> _future;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _startLoad();
  }

  void _startLoad() {
    final future = widget.load();
    _future = future;
    future.then<void>(
      (_) {
        if (mounted) setState(() => _loading = false);
      },
      onError: (Object _, StackTrace _) {
        if (mounted) setState(() => _loading = false);
      },
    );
  }

  @override
  void didUpdateWidget(Ac12GeneratedImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != null && oldWidget.identity != widget.identity) {
      _loading = true;
      _startLoad();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Container(
      key: widget.boxKey,
      height: 240,
      width: double.infinity,
      decoration: BoxDecoration(
        color: palette.raised,
        border: Border.all(color: palette.hairline),
        borderRadius: BorderRadius.circular(JyRadius.md),
      ),
      clipBehavior: Clip.antiAlias,
      child: FutureBuilder<Uint8List>(
        future: _future,
        builder: (context, snapshot) {
          if (_loading) {
            return SizedBox(
              height: 160,
              child: Center(
                child: JyBusyIndicator(
                  key: widget.loadingKey,
                  label: '正在读取生成图片',
                ),
              ),
            );
          }
          if (snapshot.hasError || !snapshot.hasData) {
            return SizedBox(
              height: 160,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(JySpace.md),
                  child: Text(
                    '生成图片读取失败，请刷新后重试。',
                    key: widget.errorKey,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: palette.text2),
                  ),
                ),
              ),
            );
          }
          return Image.memory(
            snapshot.data!,
            key: widget.imageKey,
            height: 240,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            semanticLabel: widget.semanticLabel,
            errorBuilder: (_, _, _) => SizedBox(
              height: 160,
              child: Center(
                child: Text(
                  '生成图片格式不可显示。',
                  key: widget.errorKey,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: palette.text2),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
