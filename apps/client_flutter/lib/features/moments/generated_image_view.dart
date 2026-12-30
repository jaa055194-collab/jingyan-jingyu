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
    this.fullBleed = false,
    this.generated = true,
    this.onOpen,
    this.semanticLabel = '宿主生成图片',
  });

  final bool fullBleed;
  final bool generated;
  final ValueChanged<Uint8List>? onOpen;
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

  @override
  void initState() {
    super.initState();
    _startLoad();
  }

  void _startLoad() {
    _future = Future<Uint8List>.sync(widget.load);
  }

  @override
  void didUpdateWidget(Ac12GeneratedImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != widget.identity) {
      _startLoad();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Container(
      key: widget.boxKey,
      height: widget.fullBleed ? 200 : 240,
      width: double.infinity,
      decoration: BoxDecoration(
        color: palette.raised,
        border: widget.fullBleed ? null : Border.all(color: palette.hairline),
        borderRadius: widget.fullBleed
            ? null
            : BorderRadius.circular(JyRadius.md),
      ),
      clipBehavior: Clip.antiAlias,
      child: FutureBuilder<Uint8List>(
        future: _future,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return SizedBox(
              height: 160,
              child: Center(
                child: JyBusyIndicator(
                  key: widget.loadingKey,
                  label: widget.generated ? '正在读取生成图片' : '正在读取配图',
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
                  child: TextButton.icon(
                    onPressed: () => setState(_startLoad),
                    icon: const Icon(Icons.refresh_rounded),
                    label: Text(
                      widget.generated ? '生成图片读取失败，请刷新后重试。' : '配图读取失败，请刷新后重试。',
                      key: widget.errorKey,
                      style: Theme.of(context).textTheme.bodyMedium
                          ?.copyWith(color: palette.text2),
                    ),
                  ),
                ),
              ),
            );
          }
          final bytes = snapshot.data!;
          final image = Image.memory(
            bytes,
            key: widget.imageKey,
            height: widget.fullBleed ? 200 : 240,
            width: double.infinity,
            fit: widget.fullBleed ? BoxFit.cover : BoxFit.contain,
            semanticLabel: widget.semanticLabel,
            errorBuilder: (_, _, _) => SizedBox(
              height: 160,
              child: Center(
                child: Text(
                  widget.generated ? '生成图片格式不可显示。' : '配图格式不可显示。',
                  key: widget.errorKey,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: palette.text2),
                ),
              ),
            ),
          );
          final onOpen = widget.onOpen;
          if (onOpen == null) return image;
          return Semantics(
            button: true,
            hint: '查看大图',
            child: GestureDetector(onTap: () => onOpen(bytes), child: image),
          );
        },
      ),
    );
  }
}
