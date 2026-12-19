part of '../read.dart';

// ---------------------------------------------------------------------------
// PPTX → PptxIr
//
// Text lives in ordinary shapes' `<p:txBody>`/`<a:p>` paragraphs. The title
// is the first non-empty text of (in priority order) a title/ctrTitle
// placeholder, a shape named "Title 1", or the first shape with any text; all
// remaining paragraph text becomes the flat bullet list (IR has no shape or
// placeholder model). Footer/date/slide-number placeholders, images, note
// pages, masters and themes are ignored; tables/charts/SmartArt and OLE
// objects are rejected.
// ---------------------------------------------------------------------------

PptxIr _readPptx(_OoxmlReader reader, String mainPart) {
  final context = reader.context;
  final presentation = reader.xmlPart(mainPart);
  if (presentation.localName != 'presentation') {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$mainPart的根元素不是p:presentation',
    );
  }
  _rejectDangerousElements(presentation);
  final list = presentation.firstChild('sldIdLst');
  final slideIds = list?.childrenNamed('sldId') ?? const <_XmlElement>[];
  if (slideIds.isEmpty) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'PPTX至少需要一张幻灯片',
    );
  }
  if (slideIds.length > maxPptxSlides) {
    throw DocumentReadException(
      DocumentReadCategory.budget,
      '幻灯片数量 ${slideIds.length} 超出上限 $maxPptxSlides',
    );
  }
  final rawSlides = <Map<String, Object?>>[];
  for (final slideId in slideIds) {
    context.checkTime();
    final relId = _relationshipId(slideId);
    if (relId == null) {
      throw const DocumentReadException(
        DocumentReadCategory.xml,
        'p:sldId缺少r:id属性',
      );
    }
    final slidePart = reader.targetForRel(
      mainPart,
      relId,
      typeSuffix: '/slide',
    );
    final slide = reader.xmlPart(slidePart);
    if (slide.localName != 'sld') {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '$slidePart的根元素不是p:sld',
      );
    }
    _rejectDangerousElements(slide);
    rawSlides.add(_readPptxSlide(slide, slidePart));
  }
  final ir = _validateRead(
    {
      'schemaVersion': 1,
      'kind': 'pptx',
      'slides': rawSlides,
    },
    context,
    'PPTX',
  );
  return ir as PptxIr;
}

final class _PptxShape {
  _PptxShape({
    required this.name,
    required this.placeholderType,
    required this.hasPlaceholder,
    required this.paragraphs,
  });

  final String name;
  final String? placeholderType;
  final bool hasPlaceholder;
  final List<String> paragraphs;

  bool get isTitlePlaceholder =>
      placeholderType == 'title' || placeholderType == 'ctrTitle';

  bool get isFooterPlaceholder => const {
        'sldNum',
        'dt',
        'ftr',
        'hdr',
      }.contains(placeholderType);

  bool get hasText => paragraphs.any((paragraph) => paragraph.isNotEmpty);
}

Map<String, Object?> _readPptxSlide(_XmlElement slide, String slidePart) {
  _XmlElement? shapeTree;
  for (final element in _walkElements(slide)) {
    if (element.localName == 'spTree') {
      shapeTree = element;
      break;
    }
  }
  if (shapeTree == null) {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$slidePart缺少p:spTree',
    );
  }
  final shapes = <_PptxShape>[];

  void collect(_XmlElement container) {
    for (final child in container.children) {
      if (child is! _XmlElement) continue;
      switch (child.localName) {
        case 'sp':
          shapes.add(_readPptxShape(child));
        case 'grpSp':
          collect(child);
        case 'graphicFrame':
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'PPTX表格/图表/SmartArt（p:graphicFrame）不受支持',
          );
        case 'pic':
        case 'cxnSp':
        case 'contentPart':
          // Images/connectors/ink carry no IR text; their OLE/media parts are
          // rejected package-wide by name/relationship checks.
          break;
        default:
          break;
      }
    }
  }

  collect(shapeTree);

  _PptxShape? titleShape;
  for (final shape in shapes) {
    if (shape.isTitlePlaceholder && shape.hasText) {
      titleShape = shape;
      break;
    }
  }
  if (titleShape == null) {
    for (final shape in shapes) {
      if (shape.name == 'Title 1' && shape.hasText) {
        titleShape = shape;
        break;
      }
    }
  }
  if (titleShape == null) {
    for (final shape in shapes) {
      if (shape.hasText) {
        titleShape = shape;
        break;
      }
    }
  }
  if (titleShape == null) {
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      '$slidePart缺少可用的标题文本',
    );
  }

  final title = titleShape.paragraphs.join('\n');
  final bullets = <String>[];
  for (final shape in shapes) {
    if (identical(shape, titleShape)) continue;
    if (shape.isTitlePlaceholder || shape.isFooterPlaceholder) continue;
    // Completely empty placeholders are layout scaffolding, not bullets; an
    // empty paragraph in a real text box is preserved (IR allows "" bullets).
    if (shape.hasPlaceholder &&
        shape.paragraphs.every((paragraph) => paragraph.isEmpty)) {
      continue;
    }
    bullets.addAll(shape.paragraphs);
  }
  return {'title': title, 'bullets': bullets};
}

_PptxShape _readPptxShape(_XmlElement shape) {
  final nonVisual = shape.firstChild('nvSpPr');
  final properties = nonVisual?.firstChild('cNvPr');
  final name = properties?.attribute('name') ?? '';
  final placeholder = nonVisual?.firstChild('nvPr')?.firstChild('ph');
  final body = shape.firstChild('txBody');
  final paragraphs = <String>[];
  if (body != null) {
    for (final paragraph in body.childrenNamed('p')) {
      paragraphs.add(_pptxParagraphText(paragraph));
    }
  }
  return _PptxShape(
    name: name,
    placeholderType: placeholder?.attribute('type'),
    hasPlaceholder: placeholder != null,
    paragraphs: paragraphs,
  );
}

String _pptxParagraphText(_XmlElement paragraph) {
  final out = StringBuffer();

  void walk(_XmlElement element) {
    for (final child in element.children) {
      if (child is! _XmlElement) continue;
      switch (child.localName) {
        case 't':
          out.write(child.text);
        case 'br':
          out.write('\n');
        case 'fld':
          // Slide-number/date fields are generated text, not IR content.
          break;
        case 'pPr':
        case 'rPr':
        case 'endParaRPr':
          break;
        case 'r':
          walk(child);
        default:
          walk(child);
      }
    }
  }

  walk(paragraph);
  return out.toString();
}
