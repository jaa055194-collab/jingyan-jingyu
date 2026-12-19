part of '../read.dart';

// ---------------------------------------------------------------------------
// Minimal, non-validating but strict XML parser with a small DOM.
//
// Accepted: UTF-8 (optional BOM), XML declaration, comments, CDATA, elements,
// attributes, the five predefined entities and numeric character references.
// Rejected: any DTD marker (DOCTYPE/ENTITY/ELEMENT/ATTLIST/NOTATION) anywhere
// in the text, undeclared entity references, processing instructions other
// than the XML declaration, non-UTF-8 encodings, malformed markup, excessive
// depth or node counts.
// ---------------------------------------------------------------------------

const String _xmlNamespace = 'http://www.w3.org/XML/1998/namespace';

/// Relationship namespaces (transitional and strict OOXML).
const Set<String> _relationshipNamespaces = {
  'http://schemas.openxmlformats.org/officeDocument/2006/relationships',
  'http://purl.oclc.org/ooxml/officeDocument/relationships',
};

const List<String> _dtdMarkers = [
  '<!DOCTYPE',
  '<!ENTITY',
  '<!ELEMENT',
  '<!ATTLIST',
  '<!NOTATION',
];

/// Rejects any DTD marker in raw XML text (also catches markers in comments,
/// which is deliberately stricter than XML).
void _rejectDtd(String text, String partName) {
  for (final marker in _dtdMarkers) {
    if (text.contains(marker)) {
      throw DocumentReadException(
        DocumentReadCategory.xxe,
        '$partName包含DTD声明（$marker），一律拒绝',
      );
    }
  }
}

final class _XmlAttribute {
  const _XmlAttribute(this.name, this.localName, this.namespaceUri, this.value);

  final String name;
  final String localName;
  final String? namespaceUri;
  final String value;
}

final class _XmlElement {
  _XmlElement(
    this.name,
    this.localName,
    this.namespaceUri,
    this.attributes,
    this.children,
  );

  final String name;
  final String localName;
  final String? namespaceUri;
  final List<_XmlAttribute> attributes;
  final List<Object> children;

  /// Attribute value by local name.
  ///
  /// OOXML writes most attributes prefixed with the part's own namespace
  /// (`w:val`, `w:styleId`, `w:name`, `w:instr`), so an unprefixed attribute
  /// is preferred and otherwise the first attribute with the same local name
  /// in any namespace is returned. Namespace-sensitive lookups (relationship
  /// ids, `xml:space`) use [attributeInNamespaces] instead.
  String? attribute(String localName) {
    for (final attribute in attributes) {
      if (attribute.localName == localName && attribute.namespaceUri == null) {
        return attribute.value;
      }
    }
    for (final attribute in attributes) {
      if (attribute.localName == localName) return attribute.value;
    }
    return null;
  }

  /// Prefixed attribute value whose namespace is in [namespaces].
  String? attributeInNamespaces(String localName, Set<String> namespaces) {
    for (final attribute in attributes) {
      if (attribute.localName == localName &&
          attribute.namespaceUri != null &&
          namespaces.contains(attribute.namespaceUri)) {
        return attribute.value;
      }
    }
    return null;
  }

  _XmlElement? firstChild(String localName) {
    for (final child in children) {
      if (child is _XmlElement && child.localName == localName) return child;
    }
    return null;
  }

  List<_XmlElement> childrenNamed(String localName) => [
        for (final child in children)
          if (child is _XmlElement && child.localName == localName) child,
      ];

  /// Concatenation of all descendant text nodes in document order.
  String get text {
    final out = StringBuffer();
    _collectText(this, out);
    return out.toString();
  }
}

void _collectText(_XmlElement element, StringBuffer out) {
  for (final child in element.children) {
    if (child is String) {
      out.write(child);
    } else if (child is _XmlElement) {
      _collectText(child, out);
    }
  }
}

Iterable<_XmlElement> _walkElements(_XmlElement root) sync* {
  yield root;
  for (final child in root.children) {
    if (child is _XmlElement) yield* _walkElements(child);
  }
}

String? _relationshipId(_XmlElement element) =>
    element.attributeInNamespaces('id', _relationshipNamespaces);

final class _RawXmlAttribute {
  const _RawXmlAttribute(this.name, this.value);

  final String name;
  final String value;
}

final class _XmlParser {
  _XmlParser(this._text, this._context, this._partName);

  final String _text;
  final _ReadContext _context;
  final String _partName;
  int _pos = 0;
  int _nodes = 0;

  _XmlElement parse() {
    _rejectDtd(_text, _partName);
    if (_startsWith('<?xml')) {
      if (_pos != 0) {
        throw _error('XML声明只能出现在文档最开头');
      }
      final end = _text.indexOf('?>', _pos);
      if (end < 0) throw _error('XML声明未闭合');
      _validateDeclaration(_text.substring(_pos + 5, end));
      _pos = end + 2;
    } else if (_startsWith('<?')) {
      throw _error('处理指令不受支持');
    }
    while (true) {
      _skipWhitespace();
      if (_startsWith('<!--')) {
        _skipComment();
        continue;
      }
      if (_startsWith('<?')) throw _error('处理指令不受支持');
      if (_startsWith('<!')) throw _declarationError();
      break;
    }
    if (_pos >= _text.length) throw _error('缺少根元素');
    final root = _parseElement(const {'xml': _xmlNamespace}, 1);
    while (true) {
      _skipWhitespace();
      if (_startsWith('<!--')) {
        _skipComment();
        continue;
      }
      break;
    }
    if (_pos != _text.length) throw _error('根元素之后存在多余内容');
    return root;
  }

  void _validateDeclaration(String declaration) {
    final pattern = RegExp(
      r'''^\s+version\s*=\s*("1\.0"|'1\.0')(\s+encoding\s*=\s*("[^"]*"|'[^']*'))?(\s+standalone\s*=\s*("(yes|no)"|'(yes|no)'))?\s*$''',
    );
    if (!pattern.hasMatch(declaration)) {
      throw _error('XML声明格式无效（仅支持 version="1.0"、UTF-8 编码）');
    }
    final encoding = RegExp(
      r'''encoding\s*=\s*("([^"]*)"|'([^']*)')''',
    ).firstMatch(declaration);
    if (encoding != null) {
      final value = encoding.group(2) ?? encoding.group(3) ?? '';
      if (value.toLowerCase() != 'utf-8') {
        throw _error('XML声明了非UTF-8编码（$value），不受支持');
      }
    }
  }

  _XmlElement _parseElement(Map<String, String> parentNamespaces, int depth) {
    _context.checkTime();
    if (depth > _context.limits.maxXmlDepth) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        '$_partName的XML嵌套深度超过上限 ${_context.limits.maxXmlDepth}',
      );
    }
    if (!_startsWith('<')) throw _error('缺少元素开始标签');
    _pos++;
    final name = _readName();
    if (name.isEmpty) throw _error('元素名无效');
    if (name == 'xmlns' || name.startsWith('xmlns:')) {
      throw _error('元素名不能使用xmlns前缀');
    }

    final rawAttributes = <_RawXmlAttribute>[];
    final rawNames = <String>{};
    var selfClosing = false;
    while (true) {
      final before = _pos;
      _skipWhitespace();
      if (_startsWith('/>')) {
        _pos += 2;
        selfClosing = true;
        break;
      }
      if (_startsWith('>')) {
        _pos++;
        break;
      }
      if (_pos == before) throw _error('属性之间缺少空白');
      final attributeName = _readName();
      if (attributeName.isEmpty) throw _error('属性名无效');
      if (!rawNames.add(attributeName)) {
        throw _error('属性重复：$attributeName');
      }
      _skipWhitespace();
      if (!_startsWith('=')) throw _error('属性缺少等号');
      _pos++;
      _skipWhitespace();
      if (_pos >= _text.length) throw _error('属性值缺失');
      final quoteUnit = _text.codeUnitAt(_pos);
      if (quoteUnit != 0x22 && quoteUnit != 0x27) {
        throw _error('属性值必须使用引号');
      }
      final quote = quoteUnit == 0x22 ? '"' : "'";
      _pos++;
      final valueEnd = _text.indexOf(quote, _pos);
      if (valueEnd < 0) throw _error('属性值未闭合：$attributeName');
      final rawValue = _text.substring(_pos, valueEnd);
      if (rawValue.contains('<')) throw _error('属性值不能包含<');
      final value = _decodeAttributeValue(rawValue);
      _pos = valueEnd + 1;
      rawAttributes.add(_RawXmlAttribute(attributeName, value));
    }

    // Namespace declarations of this element.
    final namespaces = Map<String, String>.from(parentNamespaces);
    for (final attribute in rawAttributes) {
      if (attribute.name == 'xmlns') {
        if (attribute.value.isEmpty) {
          namespaces.remove('');
        } else {
          namespaces[''] = attribute.value;
        }
      } else if (attribute.name.startsWith('xmlns:')) {
        final prefix = attribute.name.substring(6);
        if (prefix.isEmpty ||
            prefix == 'xmlns' ||
            attribute.value.isEmpty) {
          throw _error('命名空间声明无效：${attribute.name}');
        }
        if (prefix == 'xml') {
          if (attribute.value != _xmlNamespace) {
            throw _error('xml前缀只能绑定到XML命名空间');
          }
          continue;
        }
        namespaces[prefix] = attribute.value;
      }
    }

    final resolvedName = _splitQName(name);
    String? elementNamespace;
    if (resolvedName.prefix.isEmpty) {
      elementNamespace = namespaces[''];
    } else {
      if (resolvedName.prefix == 'xml' || resolvedName.prefix == 'xmlns') {
        throw _error('元素使用了保留命名空间前缀：$name');
      }
      elementNamespace = namespaces[resolvedName.prefix];
      if (elementNamespace == null) {
        throw _error('未声明的命名空间前缀：${resolvedName.prefix}');
      }
    }

    final attributes = <_XmlAttribute>[];
    final resolvedAttributeNames = <String>{};
    for (final raw in rawAttributes) {
      if (raw.name == 'xmlns' || raw.name.startsWith('xmlns:')) continue;
      final split = _splitQName(raw.name);
      String? attributeNamespace;
      if (split.prefix.isNotEmpty) {
        if (split.prefix == 'xml') {
          attributeNamespace = _xmlNamespace;
        } else if (split.prefix == 'xmlns') {
          throw _error('属性使用了保留命名空间前缀：${raw.name}');
        } else {
          attributeNamespace = namespaces[split.prefix];
          if (attributeNamespace == null) {
            throw _error('属性命名空间前缀未声明：${split.prefix}');
          }
        }
      }
      final key = '${attributeNamespace ?? ''}|${split.localName}';
      if (!resolvedAttributeNames.add(key)) {
        throw _error('属性重复：${raw.name}');
      }
      attributes.add(
        _XmlAttribute(raw.name, split.localName, attributeNamespace, raw.value),
      );
    }

    _nodes++;
    if (_nodes > _context.limits.maxXmlNodes) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        '$_partName的XML节点数超过上限 ${_context.limits.maxXmlNodes}',
      );
    }

    final children = <Object>[];
    if (selfClosing) {
      return _XmlElement(
        name,
        resolvedName.localName,
        elementNamespace,
        attributes,
        children,
      );
    }
    while (true) {
      if (_pos >= _text.length) throw _error('元素未闭合：$name');
      _context.checkTime();
      if (_text.codeUnitAt(_pos) == 0x3C) {
        if (_startsWith('</')) {
          _pos += 2;
          final closeName = _readName();
          _skipWhitespace();
          if (!_startsWith('>')) throw _error('结束标签格式无效：$closeName');
          _pos++;
          if (closeName != name) {
            throw _error('结束标签不匹配：期望</$name>，实际</$closeName>');
          }
          return _XmlElement(
            name,
            resolvedName.localName,
            elementNamespace,
            attributes,
            children,
          );
        }
        if (_startsWith('<!--')) {
          _skipComment();
          continue;
        }
        if (_startsWith('<![CDATA[')) {
          _pos += 9;
          final end = _text.indexOf(']]>', _pos);
          if (end < 0) throw _error('CDATA段未闭合');
          final raw = _text.substring(_pos, end);
          _pos = end + 3;
          _appendText(children, _decodeCdata(raw));
          continue;
        }
        if (_startsWith('<!')) throw _declarationError();
        if (_startsWith('<?')) throw _error('处理指令不受支持');
        final child = _parseElement(namespaces, depth + 1);
        children.add(child);
        continue;
      }
      var end = _text.indexOf('<', _pos);
      if (end < 0) end = _text.length;
      final raw = _text.substring(_pos, end);
      _pos = end;
      _appendText(children, _decodeText(raw));
    }
  }

  void _appendText(List<Object> children, String text) {
    if (text.isEmpty) return;
    if (children.isNotEmpty && children.last is String) {
      children[children.length - 1] = (children.last as String) + text;
      return;
    }
    _nodes++;
    if (_nodes > _context.limits.maxXmlNodes) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        '$_partName的XML节点数超过上限 ${_context.limits.maxXmlNodes}',
      );
    }
    children.add(text);
  }

  DocumentReadException _declarationError() {
    if (_startsWith('<!DOCTYPE') ||
        _startsWith('<!ENTITY') ||
        _startsWith('<!ELEMENT') ||
        _startsWith('<!ATTLIST') ||
        _startsWith('<!NOTATION')) {
      return DocumentReadException(
        DocumentReadCategory.xxe,
        '$_partName包含DTD声明，一律拒绝',
      );
    }
    return _error('不受支持的XML声明');
  }

  DocumentReadException _error(String message) =>
      DocumentReadException(DocumentReadCategory.xml, '$_partName：$message');

  bool _startsWith(String value) => _text.startsWith(value, _pos);

  void _skipWhitespace() {
    while (_pos < _text.length) {
      final unit = _text.codeUnitAt(_pos);
      if (unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D) {
        _pos++;
      } else {
        break;
      }
    }
  }

  void _skipComment() {
    final end = _text.indexOf('-->', _pos + 4);
    if (end < 0) throw _error('注释未闭合');
    _pos = end + 3;
  }

  static bool _isNameStart(int unit) =>
      (unit >= 0x41 && unit <= 0x5A) ||
      (unit >= 0x61 && unit <= 0x7A) ||
      unit == 0x5F ||
      unit == 0x3A ||
      unit >= 0x80;

  static bool _isNameChar(int unit) =>
      _isNameStart(unit) ||
      (unit >= 0x30 && unit <= 0x39) ||
      unit == 0x2D ||
      unit == 0x2E;

  String _readName() {
    if (_pos >= _text.length || !_isNameStart(_text.codeUnitAt(_pos))) {
      return '';
    }
    final start = _pos;
    _pos++;
    while (_pos < _text.length && _isNameChar(_text.codeUnitAt(_pos))) {
      _pos++;
    }
    return _text.substring(start, _pos);
  }

  static ({String prefix, String localName}) _splitQName(String name) {
    final colon = name.indexOf(':');
    if (colon < 0) return (prefix: '', localName: name);
    if (colon == 0 ||
        colon == name.length - 1 ||
        name.indexOf(':', colon + 1) >= 0) {
      throw DocumentReadException(
        DocumentReadCategory.xml,
        'XML名称无效：$name',
      );
    }
    return (
      prefix: name.substring(0, colon),
      localName: name.substring(colon + 1),
    );
  }

  String _decodeText(String raw) {
    final out = StringBuffer();
    var i = 0;
    while (i < raw.length) {
      final unit = raw.codeUnitAt(i);
      if (unit == 0x26) {
        final reference = _parseReference(raw, i);
        out.write(reference.value);
        i = reference.next;
      } else if (unit == 0x0D) {
        if (i + 1 < raw.length && raw.codeUnitAt(i + 1) == 0x0A) i++;
        out.write('\n');
        i++;
      } else {
        i = _appendChecked(out, raw, i);
      }
    }
    return out.toString();
  }

  String _decodeAttributeValue(String raw) {
    final out = StringBuffer();
    var i = 0;
    while (i < raw.length) {
      final unit = raw.codeUnitAt(i);
      if (unit == 0x26) {
        final reference = _parseReference(raw, i);
        out.write(reference.value);
        i = reference.next;
      } else if (unit == 0x09 || unit == 0x0A || unit == 0x0D) {
        // XML attribute-value normalisation: literal whitespace becomes space.
        if (unit == 0x0D &&
            i + 1 < raw.length &&
            raw.codeUnitAt(i + 1) == 0x0A) {
          i++;
        }
        out.write(' ');
        i++;
      } else {
        i = _appendChecked(out, raw, i);
      }
    }
    return out.toString();
  }

  String _decodeCdata(String raw) {
    final out = StringBuffer();
    var i = 0;
    while (i < raw.length) {
      final unit = raw.codeUnitAt(i);
      if (unit == 0x0D) {
        if (i + 1 < raw.length && raw.codeUnitAt(i + 1) == 0x0A) i++;
        out.write('\n');
        i++;
      } else {
        i = _appendChecked(out, raw, i);
      }
    }
    return out.toString();
  }

  int _appendChecked(StringBuffer out, String raw, int index) {
    final unit = raw.codeUnitAt(index);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (index + 1 >= raw.length) {
        throw _error('包含未配对的高代理项');
      }
      final low = raw.codeUnitAt(index + 1);
      if (low < 0xDC00 || low > 0xDFFF) {
        throw _error('包含未配对的高代理项');
      }
      out.writeCharCode(unit);
      out.writeCharCode(low);
      return index + 2;
    }
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw _error('包含未配对的低代理项');
    }
    final valid = unit == 0x09 ||
        unit == 0x0A ||
        unit == 0x0D ||
        (unit >= 0x20 && unit <= 0xD7FF) ||
        (unit >= 0xE000 && unit <= 0xFFFD);
    if (!valid) {
      throw _error(
        '包含XML 1.0非法字符 U+${unit.toRadixString(16).padLeft(4, '0')}',
      );
    }
    out.writeCharCode(unit);
    return index + 1;
  }

  ({String value, int next}) _parseReference(String raw, int index) {
    final semicolon = raw.indexOf(';', index + 1);
    if (semicolon < 0 || semicolon - index > 64) {
      throw _error('实体引用未正确结束');
    }
    final body = raw.substring(index + 1, semicolon);
    final String value;
    switch (body) {
      case 'amp':
        value = '&';
      case 'lt':
        value = '<';
      case 'gt':
        value = '>';
      case 'quot':
        value = '"';
      case 'apos':
        value = "'";
      default:
        if (body.startsWith('#x') || body.startsWith('#X')) {
          final hex = body.substring(2);
          if (hex.isEmpty || !RegExp(r'^[0-9A-Fa-f]+$').hasMatch(hex)) {
            throw _error('字符引用无效：&$body;');
          }
          value = _codePointToString(int.tryParse(hex, radix: 16), body);
        } else if (body.startsWith('#')) {
          final decimal = body.substring(1);
          if (decimal.isEmpty || !RegExp(r'^[0-9]+$').hasMatch(decimal)) {
            throw _error('字符引用无效：&$body;');
          }
          value = _codePointToString(int.tryParse(decimal), body);
        } else if (RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*$').hasMatch(body)) {
          throw DocumentReadException(
            DocumentReadCategory.xxe,
            '$_partName包含未声明的实体引用 &$body;（只允许五个预定义实体与数字字符引用）',
          );
        } else {
          throw _error('实体引用格式无效：&$body;');
        }
    }
    return (value: value, next: semicolon + 1);
  }

  String _codePointToString(int? codePoint, String body) {
    if (codePoint == null) throw _error('字符引用无效：&$body;');
    final valid = codePoint == 0x09 ||
        codePoint == 0x0A ||
        codePoint == 0x0D ||
        (codePoint >= 0x20 && codePoint <= 0xD7FF) ||
        (codePoint >= 0xE000 && codePoint <= 0xFFFD) ||
        (codePoint >= 0x10000 && codePoint <= 0x10FFFF);
    if (!valid) throw _error('字符引用不是合法的XML字符：&$body;');
    return String.fromCharCode(codePoint);
  }
}

/// Decodes an XML part's bytes as strict UTF-8 (BOM stripped) and parses it.
_XmlElement _parseXmlPart(
  Uint8List bytes,
  _ReadContext context,
  String partName,
) {
  final text = _decodeUtf8Strict(bytes, 'XML部件 $partName');
  _rejectDtd(text, partName);
  return _XmlParser(text, context, partName).parse();
}
