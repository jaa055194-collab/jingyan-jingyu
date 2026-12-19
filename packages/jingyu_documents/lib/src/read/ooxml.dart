part of '../read.dart';

// ---------------------------------------------------------------------------
// OOXML package layer: safe ZIP opening plus package-wide checks that run
// before any format-specific parsing.
// ---------------------------------------------------------------------------

final class _Relationship {
  const _Relationship({
    required this.id,
    required this.type,
    required this.target,
  });

  final String id;
  final String type;
  final String target;
}

final class _ContentTypes {
  const _ContentTypes(this.defaults, this.overrides);

  /// Lowercase extension → content type.
  final Map<String, String> defaults;

  /// Lowercase part name without a leading slash → content type.
  final Map<String, String> overrides;

  String? typeForPart(String partName) {
    var key = partName;
    if (key.startsWith('/')) key = key.substring(1);
    key = key.toLowerCase();
    final direct = overrides[key];
    if (direct != null) return direct;
    final dot = key.lastIndexOf('.');
    if (dot >= 0) return defaults[key.substring(dot + 1)];
    return null;
  }
}

/// Reads an OOXML package and produces a validated IR of the sniffed (or
/// expected) format.
DocumentIr _readOoxml(
  Uint8List bytes,
  _ReadContext context,
  DocumentReadFormat? expected,
) {
  final zip = _ZipPackage.parse(bytes, context);
  final reader = _OoxmlReader(zip, context);
  reader.scanEntryNames();
  reader.scanAllXmlParts();
  reader.loadContentTypes();
  reader.loadRelationships();
  final mainPart = reader.locateMainPart();
  final kind = reader.detectKind(mainPart);
  if (expected != null && expected != kind) {
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      '包格式与请求的格式不匹配：请求 ${expected.name}，实际 ${kind.name}',
    );
  }
  switch (kind) {
    case DocumentReadFormat.docx:
      return _readDocx(reader, mainPart);
    case DocumentReadFormat.xlsx:
      return _readXlsx(reader, mainPart);
    case DocumentReadFormat.pptx:
      return _readPptx(reader, mainPart);
    case DocumentReadFormat.html:
    case DocumentReadFormat.markdown:
      throw const DocumentReadException(
        DocumentReadCategory.unsupported,
        'OOXML包不能声明为HTML/Markdown',
      );
  }
}

final class _OoxmlReader {
  _OoxmlReader(this.zip, this.context)
      : lowerByName = {
          for (final entry in zip.entries)
            if (!entry.isDirectory) entry.name.toLowerCase(): entry,
        };

  final _ZipPackage zip;
  final _ReadContext context;

  /// Lowercase part name → entry (OPC part names compare case-insensitively).
  final Map<String, _ZipEntry> lowerByName;
  final Map<String, List<_Relationship>> _relsByPart = {};
  _ContentTypes? contentTypes;

  _ReadContext get limits => context;

  _ZipEntry? entry(String name) {
    final exact = zip.byName[name];
    if (exact != null) return exact;
    return lowerByName[name.toLowerCase()];
  }

  bool hasPart(String name) => entry(name) != null;

  _XmlElement xmlPart(String name) {
    final part = entry(name);
    if (part == null) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '缺少必需的包部件：$name',
      );
    }
    context.checkTime();
    final bytes = zip.extract(part, context);
    return _parseXmlPart(bytes, context, part.name);
  }

  _XmlElement? optionalXmlPart(String name) {
    final part = entry(name);
    if (part == null) return null;
    context.checkTime();
    final bytes = zip.extract(part, context);
    return _parseXmlPart(bytes, context, part.name);
  }

  // -- package-wide checks --------------------------------------------------

  /// Rejects macro, OLE/embedding, external-link and external-data parts by
  /// their raw entry names (before any decompression).
  void scanEntryNames() {
    for (final entry in zip.entries) {
      if (entry.isDirectory) continue;
      final lower = entry.name.toLowerCase();
      if (lower.contains('vbaproject') ||
          lower.contains('vbadata') ||
          lower.contains('activex/') ||
          lower.contains('ctrlprops/') ||
          lower.endsWith('.xlsm') ||
          lower.endsWith('.docm') ||
          lower.endsWith('.pptm') ||
          lower.endsWith('.xlsb') ||
          lower.endsWith('.docb')) {
        throw DocumentReadException(
          DocumentReadCategory.macro,
          '包内包含宏/ActiveX相关部件：${entry.name}',
        );
      }
      if (lower.contains('embeddings/') ||
          lower.contains('oleobject') ||
          lower.contains('externallink') ||
          lower.contains('externalbook') ||
          lower.contains('ddelink') ||
          lower.contains('querytables/') ||
          lower.contains('webqueries/') ||
          lower == 'xl/connections.xml' ||
          lower.endsWith('/connections.xml')) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '包内包含OLE/嵌入对象或外部链接部件：${entry.name}',
        );
      }
    }
  }

  /// Every XML/rels part must be valid UTF-8 and must not contain a DTD
  /// marker, even if the reader never parses that part.
  void scanAllXmlParts() {
    for (final entry in zip.entries) {
      if (entry.isDirectory) continue;
      final lower = entry.name.toLowerCase();
      if (!lower.endsWith('.xml') && !lower.endsWith('.rels')) continue;
      context.checkTime();
      final bytes = zip.extract(entry, context);
      final text = _decodeUtf8Strict(bytes, 'XML部件 ${entry.name}');
      _rejectDtd(text, entry.name);
    }
  }

  void loadContentTypes() {
    final part = entry('[Content_Types].xml');
    if (part == null) {
      contentTypes = null;
      return;
    }
    final root = xmlPart(part.name);
    if (root.localName != 'Types') {
      throw const DocumentReadException(
        DocumentReadCategory.xml,
        '[Content_Types].xml的根元素不是Types',
      );
    }
    final defaults = <String, String>{};
    final overrides = <String, String>{};
    for (final child in root.children) {
      if (child is! _XmlElement) continue;
      if (child.localName == 'Default') {
        final extension = child.attribute('Extension');
        final type = child.attribute('ContentType');
        if (extension == null || type == null) {
          throw const DocumentReadException(
            DocumentReadCategory.xml,
            '[Content_Types].xml的Default缺少Extension或ContentType',
          );
        }
        defaults[extension.toLowerCase()] = type;
      } else if (child.localName == 'Override') {
        final partName = child.attribute('PartName');
        final type = child.attribute('ContentType');
        if (partName == null || type == null) {
          throw const DocumentReadException(
            DocumentReadCategory.xml,
            '[Content_Types].xml的Override缺少PartName或ContentType',
          );
        }
        var key = partName;
        if (key.startsWith('/')) key = key.substring(1);
        overrides[key.toLowerCase()] = type;
      }
    }

    void checkContentType(String value, String where) {
      final lower = value.toLowerCase();
      if (lower.contains('macroenabled') ||
          lower.contains('vbaproject') ||
          lower.contains('vba') ||
          lower.contains('activex') ||
          lower.contains('xlsm') ||
          lower.contains('docm') ||
          lower.contains('pptm') ||
          lower.contains('xlsb') ||
          lower.contains('docb')) {
        throw DocumentReadException(
          DocumentReadCategory.macro,
          '内容类型表明包含宏/ActiveX（$where）：$value',
        );
      }
      if (lower.contains('externallink') || lower.contains('oleobject')) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '内容类型表明包含外部链接或OLE对象（$where）：$value',
        );
      }
    }

    const macroExtensions = {'xlsm', 'docm', 'pptm', 'xlsb', 'docb'};
    final entryExtensions = <String>{
      for (final entry in zip.entries)
        if (!entry.isDirectory && entry.name.lastIndexOf('.') >= 0)
          entry.name.substring(entry.name.lastIndexOf('.') + 1).toLowerCase(),
    };
    defaults.forEach((extension, type) {
      final lowerType = type.toLowerCase();
      final macroType = lowerType.contains('macroenabled') ||
          lowerType.contains('vbaproject') ||
          lowerType.contains('vba') ||
          lowerType.contains('activex') ||
          lowerType.contains('xlsm') ||
          lowerType.contains('docm') ||
          lowerType.contains('pptm') ||
          lowerType.contains('xlsb') ||
          lowerType.contains('docb');
      if (macroType) {
        // A macro-enabled default mapping is only a live threat when a part
        // with that extension exists (or the extension itself names a macro
        // format). SheetJS writes Default Extension="bin" with
        // "...binary.macroEnabled.main" into ordinary non-macro workbooks; with
        // no .bin part in the package that mapping is inert.
        if (macroExtensions.contains(extension) ||
            entryExtensions.contains(extension)) {
          throw DocumentReadException(
            DocumentReadCategory.macro,
            '内容类型Default映射表明宏格式：.$extension -> $type',
          );
        }
      }
      if (lowerType.contains('externallink') ||
          lowerType.contains('oleobject')) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '内容类型Default映射表明外部链接或OLE对象：.$extension -> $type',
        );
      }
    });
    overrides.forEach((partName, type) {
      checkContentType(type, 'Override /$partName');
    });
    contentTypes = _ContentTypes(defaults, overrides);
  }

  void loadRelationships() {
    for (final entry in zip.entries) {
      if (entry.isDirectory) continue;
      final lower = entry.name.toLowerCase();
      if (!lower.endsWith('.rels')) continue;
      context.checkTime();
      final base = _relsBasePart(entry.name);
      final list = _parseRelationships(entry.name);
      if (base != null) _relsByPart[base.toLowerCase()] = list;
    }
  }

  List<_Relationship> relsFor(String basePart) =>
      _relsByPart[basePart.toLowerCase()] ?? const [];

  List<_Relationship> _parseRelationships(String entryName) {
    final root = xmlPart(entryName);
    if (root.localName != 'Relationships') {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '$entryName的根元素不是Relationships',
      );
    }
    final relationships = <_Relationship>[];
    final ids = <String>{};
    for (final child in root.children) {
      if (child is! _XmlElement) continue;
      if (child.localName != 'Relationship') {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '$entryName包含未知元素：${child.localName}',
        );
      }
      final id = child.attribute('Id');
      final type = child.attribute('Type');
      final target = child.attribute('Target');
      final mode = child.attribute('TargetMode');
      if (id == null || type == null || target == null) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '$entryName的关系缺少Id/Type/Target',
        );
      }
      if (!ids.add(id)) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '$entryName包含重复的关系ID：$id',
        );
      }
      if (target.isEmpty) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '$entryName的关系 $id 目标为空',
        );
      }
      final typeLower = type.toLowerCase();
      if (typeLower.contains('vbaproject') || typeLower.contains('activex')) {
        throw DocumentReadException(
          DocumentReadCategory.macro,
          '关系 $id 指向宏/ActiveX内容：$type',
        );
      }
      final targetMode = mode?.toLowerCase();
      if (targetMode != null &&
          targetMode != 'external' &&
          targetMode != 'internal') {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '$entryName的关系 $id 使用了未知TargetMode：$mode',
        );
      }
      if (targetMode == 'external') {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '$entryName的关系 $id 声明TargetMode="External"：$target',
        );
      }
      if (typeLower.contains('externallink') ||
          typeLower.contains('oleobject') ||
          typeLower.contains('attachedtemplate') ||
          typeLower.contains('hyperlink') ||
          typeLower.contains('dde')) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '关系 $id 的类型属于外部引用：$type',
        );
      }
      if (target.contains('\\') || _looksLikeExternalTarget(target)) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          '$entryName的关系 $id 目标为外部地址或路径：$target',
        );
      }
      relationships.add(_Relationship(id: id, type: type, target: target));
    }
    return relationships;
  }

  // -- main part / kind -----------------------------------------------------

  String locateMainPart() {
    final rootRels = relsFor('');
    String? target;
    for (final relationship in rootRels) {
      if (relationship.type.toLowerCase().endsWith('officedocument')) {
        target = relationship.target;
        break;
      }
    }
    if (target != null) {
      final resolved = resolveTarget('', target);
      final part = entry(resolved);
      if (part == null) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '根关系指向的主部件不存在：$resolved',
        );
      }
      return part.name;
    }
    final candidates = <String>[];
    for (final name in const [
      'word/document.xml',
      'xl/workbook.xml',
      'ppt/presentation.xml',
    ]) {
      final part = entry(name);
      if (part != null) candidates.add(part.name);
    }
    if (candidates.length == 1) return candidates.first;
    if (candidates.isEmpty) {
      throw const DocumentReadException(
        DocumentReadCategory.unsupported,
        '包内没有可识别的OOXML主部件（不是受支持的DOCX/XLSX/PPTX）',
      );
    }
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      '包内同时包含多个格式的主部件，无法确定文档格式',
    );
  }

  DocumentReadFormat detectKind(String mainPart) {
    final type = contentTypes?.typeForPart(mainPart)?.toLowerCase() ?? '';
    if (type.contains('wordprocessingml.document.main') ||
        type.contains('wordprocessingml.template.main')) {
      return DocumentReadFormat.docx;
    }
    if (type.contains('spreadsheetml.sheet.main') ||
        type.contains('spreadsheetml.template.main')) {
      return DocumentReadFormat.xlsx;
    }
    if (type.contains('presentationml.presentation.main') ||
        type.contains('presentationml.template.main')) {
      return DocumentReadFormat.pptx;
    }
    final lower = mainPart.toLowerCase();
    if (lower.startsWith('word/') && lower.endsWith('document.xml')) {
      return DocumentReadFormat.docx;
    }
    if (lower == 'xl/workbook.xml') return DocumentReadFormat.xlsx;
    if (lower == 'ppt/presentation.xml') return DocumentReadFormat.pptx;
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      '无法识别主部件 $mainPart 的文档类型',
    );
  }

  // -- relationship targets -------------------------------------------------

  String resolveTarget(String basePart, String target) {
    if (target.isEmpty) {
      throw const DocumentReadException(
        DocumentReadCategory.xml,
        '关系目标为空',
      );
    }
    if (target.contains('\\')) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '关系目标包含反斜杠：$target',
      );
    }
    if (target.contains('%') ||
        target.contains('?') ||
        target.contains('#')) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        '关系目标包含百分号转义/查询串/片段标识，不受支持：$target',
      );
    }
    final segments = <String>[];
    if (target.startsWith('/')) {
      _appendTargetSegments(segments, target.substring(1), target);
    } else {
      if (basePart.isNotEmpty) {
        final baseSegments = basePart.split('/');
        baseSegments.removeLast();
        segments.addAll(baseSegments);
      }
      _appendTargetSegments(segments, target, target);
    }
    if (segments.isEmpty) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '关系目标解析为空：$target',
      );
    }
    return segments.join('/');
  }

  void _appendTargetSegments(
    List<String> segments,
    String path,
    String original,
  ) {
    for (final segment in path.split('/')) {
      if (segment.isEmpty) {
        throw DocumentReadException(
          DocumentReadCategory.xml,
          '关系目标包含空路径段：$original',
        );
      }
      if (segment == '.') continue;
      if (segment == '..') {
        if (segments.isEmpty) {
          throw DocumentReadException(
            DocumentReadCategory.xml,
            '关系目标逃逸出包根目录：$original',
          );
        }
        segments.removeLast();
        continue;
      }
      segments.add(segment);
    }
  }

  /// Resolves the target of relationship [relId] declared for [basePart],
  /// requiring a type ending in [typeSuffix] and an existing part.
  String targetForRel(
    String basePart,
    String relId, {
    required String typeSuffix,
  }) {
    _Relationship? found;
    for (final relationship in relsFor(basePart)) {
      if (relationship.id == relId) {
        found = relationship;
        break;
      }
    }
    if (found == null) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '$basePart引用了不存在的关系 $relId',
      );
    }
    if (!found.type.toLowerCase().endsWith(typeSuffix)) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '关系 $relId 的类型不符合预期（需要 *$typeSuffix）：${found.type}',
      );
    }
    final resolved = resolveTarget(basePart, found.target);
    final part = entry(resolved);
    if (part == null) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        '关系 $relId 指向的部件不存在：$resolved',
      );
    }
    return part.name;
  }

  /// Finds the first relationship of [basePart] whose lowercase type ends with
  /// one of [typeSuffixes] and whose target exists; returns the actual part
  /// name, or null when no such relationship exists.
  String? targetForRelType(String basePart, List<String> typeSuffixes) {
    for (final relationship in relsFor(basePart)) {
      final type = relationship.type.toLowerCase();
      if (!typeSuffixes.any(type.endsWith)) continue;
      final resolved = resolveTarget(basePart, relationship.target);
      final part = entry(resolved);
      if (part != null) return part.name;
    }
    return null;
  }
}

bool _looksLikeExternalTarget(String target) {
  if (target.startsWith('//')) return true;
  return RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*:').hasMatch(target);
}

String? _relsBasePart(String relsName) {
  final lower = relsName.toLowerCase();
  if (lower == '_rels/.rels') return '';
  if (!lower.endsWith('.rels')) return null;
  final marker = '/_rels/';
  final index = lower.lastIndexOf(marker);
  if (index < 0) return null;
  final directory = relsName.substring(0, index);
  final file = relsName.substring(
    index + marker.length,
    relsName.length - '.rels'.length,
  );
  if (file.isEmpty) return null;
  return '$directory/$file';
}
