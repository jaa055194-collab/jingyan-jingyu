part of '../read.dart';

// ---------------------------------------------------------------------------
// DOCX → DocxIr
//
// Supported subset: the document body (word/document.xml) with paragraphs in
// the Title / Heading1 / body / bullet (ListParagraph + numPr) styles, run
// text, tabs and line breaks. Headers, footers, footnotes, comments, images
// and text boxes are ignored (they are not part of the IR); tables, heading
// levels 2..9, OLE objects, altChunk/subDoc and external fields are rejected.
// ---------------------------------------------------------------------------

const List<String> _docxBlockedFieldKeywords = [
  'DDE',
  'DDEAUTO',
  'INCLUDETEXT',
  'INCLUDEPICTURE',
  'INCLUDEPDF',
  'INCLUDE',
  'LINK',
  'EMBED',
  'HYPERLINK',
  'DATABASE',
  'IMPORT',
];

DocxIr _readDocx(_OoxmlReader reader, String mainPart) {
  final context = reader.context;
  final document = reader.xmlPart(mainPart);
  if (document.localName != 'document') {
    throw DocumentReadException(
      DocumentReadCategory.xml,
      '$mainPart的根元素不是w:document',
    );
  }
  _rejectDangerousElements(document);
  final body = document.firstChild('body');
  if (body == null) {
    throw const DocumentReadException(
      DocumentReadCategory.xml,
      'DOCX缺少w:body元素',
    );
  }
  final styles = _readDocxStyles(reader, mainPart);
  final coreTitle = _readDocxCoreTitle(reader);

  final paragraphs = <Map<String, Object?>>[];
  String? titleFromParagraph;

  void addParagraph(_XmlElement paragraph) {
    context.checkTime();
    final classification = _classifyDocxParagraph(paragraph, styles);
    final text = _docxParagraphText(paragraph);
    if (classification.isTitle && titleFromParagraph == null) {
      if (!_readJsBlank.hasMatch(text)) titleFromParagraph = text;
      return;
    }
    if (classification.isHeadingOther) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        'DOCX包含不受支持的标题级别（仅支持Title与Heading1）：'
        '样式"${classification.styleId}"',
      );
    }
    final style = classification.isTitle
        ? 'heading1'
        : classification.isHeading1
            ? 'heading1'
            : classification.hasNumbering
                ? 'bullet'
                : 'body';
    paragraphs.add({'text': text, 'style': style});
  }

  void handleBlock(_XmlElement element) {
    switch (element.localName) {
      case 'p':
        addParagraph(element);
      case 'tbl':
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          'DOCX表格不受支持（文档IR不包含表格）',
        );
      case 'sectPr':
        break;
      case 'sdt':
        final content = element.firstChild('sdtContent');
        if (content != null) {
          for (final child in content.children) {
            if (child is _XmlElement) handleBlock(child);
          }
        }
      case 'customXml':
      case 'ins':
      case 'moveTo':
        for (final child in element.children) {
          if (child is _XmlElement) handleBlock(child);
        }
      case 'del':
      case 'moveFrom':
        break;
      case 'altChunk':
      case 'subDoc':
        throw DocumentReadException(
          DocumentReadCategory.external,
          'DOCX包含外部内容引用元素：${element.name}',
        );
      case 'AlternateContent':
        final chosen =
            element.firstChild('Choice') ?? element.firstChild('Fallback');
        if (chosen != null) {
          for (final child in chosen.children) {
            if (child is _XmlElement) handleBlock(child);
          }
        }
      case 'bookmarkStart':
      case 'bookmarkEnd':
      case 'proofErr':
      case 'permStart':
      case 'permEnd':
      case 'commentRangeStart':
      case 'commentRangeEnd':
      case 'moveFromRangeStart':
      case 'moveFromRangeEnd':
      case 'moveToRangeStart':
      case 'moveToRangeEnd':
        break;
      default:
        throw DocumentReadException(
          DocumentReadCategory.unsupported,
          '不支持的DOCX块级元素：${element.name}',
        );
    }
  }

  for (final child in body.children) {
    if (child is _XmlElement) handleBlock(child);
  }

  final title = titleFromParagraph ?? coreTitle;
  final ir = _validateRead(
    {
      'schemaVersion': 1,
      'kind': 'docx',
      'title': title,
      'paragraphs': paragraphs,
    },
    context,
    'DOCX',
  );
  return ir as DocxIr;
}

/// Resolves style ids to style names so Word's localized style ids (for
/// example `1` → `heading 1`) are understood as well as direct ids.
Map<String, String> _readDocxStyles(_OoxmlReader reader, String mainPart) {
  final part = reader.targetForRelType(mainPart, const ['/styles']) ??
      (reader.hasPart('word/styles.xml')
          ? reader.entry('word/styles.xml')?.name
          : null);
  if (part == null) return const {};
  final root = reader.xmlPart(part);
  if (root.localName != 'styles') return const {};
  final styles = <String, String>{};
  for (final style in root.childrenNamed('style')) {
    final id = style.attribute('styleId');
    if (id == null) continue;
    styles[id] = style.firstChild('name')?.attribute('val') ?? '';
  }
  return styles;
}

String _readDocxCoreTitle(_OoxmlReader reader) {
  final root = reader.optionalXmlPart('docProps/core.xml');
  if (root == null) return '';
  for (final child in root.children) {
    if (child is _XmlElement && child.localName == 'title') {
      return child.text;
    }
  }
  return '';
}

final class _DocxParagraphClassification {
  const _DocxParagraphClassification({
    required this.styleId,
    required this.isTitle,
    required this.isHeading1,
    required this.isHeadingOther,
    required this.hasNumbering,
  });

  final String styleId;
  final bool isTitle;
  final bool isHeading1;
  final bool isHeadingOther;
  final bool hasNumbering;
}

_DocxParagraphClassification _classifyDocxParagraph(
  _XmlElement paragraph,
  Map<String, String> styles,
) {
  final properties = paragraph.firstChild('pPr');
  final styleId = properties?.firstChild('pStyle')?.attribute('val') ?? '';
  final idLower = styleId.toLowerCase();
  String? styleName;
  final direct = styles[styleId];
  if (direct != null) {
    styleName = direct.toLowerCase();
  } else if (styleId.isNotEmpty) {
    for (final entry in styles.entries) {
      if (entry.key.toLowerCase() == idLower) {
        styleName = entry.value.toLowerCase();
        break;
      }
    }
  }
  final isTitle = idLower == 'title' || styleName == 'title';
  final isHeading1 = idLower == 'heading1' ||
      idLower == 'heading 1' ||
      styleName == 'heading 1' ||
      styleName == 'heading1';
  final isHeadingOther =
      RegExp(r'^heading\s*[2-9]$').hasMatch(styleName ?? '') ||
          RegExp(r'^heading[2-9]$').hasMatch(idLower);
  var hasNumbering = false;
  final numbering = properties?.firstChild('numPr');
  if (numbering != null) {
    final numId = numbering.firstChild('numId')?.attribute('val');
    // numId 0 explicitly removes numbering in WordprocessingML.
    if (numId != '0') hasNumbering = true;
  }
  return _DocxParagraphClassification(
    styleId: styleId,
    isTitle: isTitle,
    isHeading1: isHeading1,
    isHeadingOther: isHeadingOther,
    hasNumbering: hasNumbering,
  );
}

String _docxParagraphText(_XmlElement paragraph) {
  final out = StringBuffer();

  void walk(_XmlElement element) {
    for (final child in element.children) {
      if (child is! _XmlElement) continue;
      switch (child.localName) {
        case 'pPr':
        case 'rPr':
        case 'sdtPr':
          break;
        case 't':
          out.write(child.text);
        case 'tab':
          out.write('\t');
        case 'br':
        case 'cr':
          out.write('\n');
        case 'noBreakHyphen':
          out.write('\u2011');
        case 'softHyphen':
          out.write('\u00AD');
        case 'instrText':
        case 'delInstrText':
          _checkDocxFieldInstruction(child.text);
        case 'fldChar':
          break;
        case 'del':
        case 'moveFrom':
        case 'delText':
          break;
        case 'object':
        case 'altChunk':
        case 'subDoc':
          throw DocumentReadException(
            DocumentReadCategory.external,
            'DOCX包含OLE/外部内容元素：${child.name}',
          );
        case 'control':
          throw const DocumentReadException(
            DocumentReadCategory.macro,
            'DOCX包含ActiveX控件元素w:control',
          );
        case 'drawing':
        case 'pict':
        case 'p':
        case 'txbxContent':
        case 'tbl':
          // Images and text boxes are not part of the IR; nested paragraphs and
          // tables are handled (or rejected) at block level.
          break;
        case 'fldSimple':
          final instruction = child.attribute('instr');
          if (instruction != null) _checkDocxFieldInstruction(instruction);
          walk(child);
        case 'hyperlink':
        case 'ins':
        case 'moveTo':
        case 'smartTag':
        case 'sdt':
        case 'sdtContent':
        case 'customXml':
        case 'dir':
        case 'bdo':
          walk(child);
        case 'AlternateContent':
          final chosen = child.firstChild('Choice') ??
              child.firstChild('Fallback');
          if (chosen != null) walk(chosen);
        case 'footnoteReference':
        case 'endnoteReference':
        case 'commentReference':
        case 'annotationRef':
        case 'separator':
        case 'continuationSeparator':
        case 'pgNum':
        case 'sym':
        case 'bookmarkStart':
        case 'bookmarkEnd':
        case 'proofErr':
        case 'commentRangeStart':
        case 'commentRangeEnd':
        case 'permStart':
        case 'permEnd':
        case 'moveFromRangeStart':
        case 'moveFromRangeEnd':
        case 'moveToRangeStart':
        case 'moveToRangeEnd':
        case 'lastRenderedPageBreak':
          break;
        default:
          // Unknown inline containers (for example w:r, w:rPr wrappers) are
          // walked so their w:t children are still collected; unknown leaf
          // elements contribute no text.
          walk(child);
      }
    }
  }

  walk(paragraph);
  return out.toString();
}

/// Rejects DOCX field instructions that pull in external content: DDE,
/// INCLUDETEXT/INCLUDEPICTURE, LINK/EMBED, HYPERLINK, DATABASE, ... as well
/// as literal URLs/UNC paths. Plain text containing "http://" is untouched.
void _checkDocxFieldInstruction(String instruction) {
  final upper = instruction.toUpperCase();
  for (final keyword in _docxBlockedFieldKeywords) {
    final pattern = RegExp(
      '(^|[^A-Z0-9_])${RegExp.escape(keyword)}([^A-Z0-9_]|\$)',
    );
    if (pattern.hasMatch(upper)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        'DOCX域代码包含外部引用关键字 $keyword',
      );
    }
  }
  if (instruction.contains('://') || instruction.contains('\\\\')) {
    throw const DocumentReadException(
      DocumentReadCategory.external,
      'DOCX域代码包含外部URL或UNC路径',
    );
  }
}

// ---------------------------------------------------------------------------
// Shared dangerous-element scan used by every parsed format part.
// ---------------------------------------------------------------------------

const Set<String> _externalElementNames = {
  'object',
  'oleobject',
  'oleobjects',
  'oleobj',
  'externallink',
  'externallinks',
  'externalreference',
  'externalreferences',
  'externalbook',
  'ddelink',
  'ddeservice',
  'altchunk',
  'subdoc',
  'attachedtemplate',
};

void _rejectDangerousElements(_XmlElement root) {
  for (final element in _walkElements(root)) {
    final lower = element.localName.toLowerCase();
    if (_externalElementNames.contains(lower)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        '部件包含外部引用/OLE元素：${element.name}',
      );
    }
    if (lower == 'control') {
      throw const DocumentReadException(
        DocumentReadCategory.macro,
        '部件包含ActiveX/表单控件元素（control）',
      );
    }
  }
}
