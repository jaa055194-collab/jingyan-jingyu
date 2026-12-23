import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:client_flutter/attachments/content_ref_media.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = const ui.Color(0xff00aa55),
  );
  final image = await recorder.endRecording().toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('decodeContentRefThumbnail decodes inside the 480 logical-pixel box', () async {
    // A 1600x800 input must not be decoded at full size: the agreed budget is
    // 480px on the longest edge, not just a smaller widget box.
    final dims = await decodeContentRefThumbnail(await _png(1600, 800));
    expect(dims.width, 480);
    expect(dims.height, 240);
    expect(dims.pixels, 480 * 240);
  });

  test('portrait images keep their aspect ratio inside the same 480 box', () async {
    final dims = await decodeContentRefThumbnail(await _png(600, 1600));
    expect(dims.width, 180);
    expect(dims.height, 480);
  });

  test('small images are never upscaled', () async {
    final dims = await decodeContentRefThumbnail(await _png(120, 60));
    expect(dims.width, 120);
    expect(dims.height, 60);
  });
}
