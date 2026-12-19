part of '../read.dart';

// ---------------------------------------------------------------------------
// Restricted static HTML → HtmlIr
//
// The reader accepts only the restricted block subset emitted by this
// package's HTML writer (and equivalent hand-written documents):
//
//   doctype html (optional) · html > head + body · body > main
//   head: meta (charset / name+content / CSP) · one title · style (optional)
//   main: optional header > h1, then h1..h6 / p / ul / ol > li
//
// Every text run is plain text; the only markup is the block structure above.
// A Content-Security-Policy meta containing `default-src 'none'` is required.
// Any script/iframe/object/embed/link/img/form/base-like element, any URL
// attribute, any external URL in CSS and any event-handler attribute is
// rejected; unknown elements/attributes are rejected as unsupported.
// ---------------------------------------------------------------------------

final RegExp _htmlDtdPattern = RegExp(
  r'<!(ENTITY|ELEMENT|ATTLIST|NOTATION)',
  caseSensitive: false,
);

const Set<String> _htmlVoidTags = {
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

const Set<String> _htmlRawTextTags = {'script', 'style', 'textarea', 'title'};

const Set<String> _htmlExternalCapableTags = {
  'a',
  'applet',
  'area',
  'audio',
  'base',
  'button',
  'canvas',
  'embed',
  'form',
  'frame',
  'frameset',
  'iframe',
  'img',
  'input',
  'link',
  'math',
  'object',
  'option',
  'portal',
  'script',
  'select',
  'source',
  'svg',
  'template',
  'textarea',
  'track',
  'video',
};

const Set<String> _htmlUrlAttributes = {
  'action',
  'archive',
  'background',
  'cite',
  'classid',
  'code',
  'codebase',
  'data',
  'formaction',
  'href',
  'icon',
  'longdesc',
  'manifest',
  'ping',
  'poster',
  'profile',
  'src',
  'srcdoc',
  'srcset',
  'usemap',
  'xlink:href',
};

final class _HtmlElement {
  _HtmlElement(this.tag, this.attributes, this.children);

  final String tag;
  final Map<String, String> attributes;
  final List<Object> children; // _HtmlElement | String
}

HtmlIr _readHtml(Uint8List bytes, _ReadContext context) {
  context.checkTime();
  final text = _decodeUtf8Strict(bytes, 'HTML');
  if (_htmlDtdPattern.hasMatch(text)) {
    throw const DocumentReadException(
      DocumentReadCategory.xxe,
      'HTML包含DTD/实体声明（ENTITY/ELEMENT/ATTLIST/NOTATION），一律拒绝',
    );
  }
  if (text.trim().isEmpty) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML内容为空',
    );
  }
  final root = _HtmlParser(text, context).parse();
  final ir = _htmlBuildIr(root, context);
  return ir;
}

final class _HtmlParser {
  _HtmlParser(this._text, this._context);

  final String _text;
  final _ReadContext _context;
  int _pos = 0;
  int _nodes = 0;

  _HtmlElement parse() {
    var sawDoctype = false;
    while (true) {
      _skipWhitespace();
      if (_startsWith('<!--')) {
        _skipComment();
        continue;
      }
      if (_startsWithIgnoreCase('<!doctype')) {
        if (sawDoctype) {
          throw _error('HTML包含多个doctype');
        }
        sawDoctype = true;
        _parseDoctype();
        continue;
      }
      if (_startsWith('<!')) throw _declarationError();
      if (_startsWith('<?')) throw _error('处理指令不受支持');
      break;
    }
    if (_pos >= _text.length) throw _error('HTML缺少根元素');
    final root = _parseElement(0);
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

  void _parseDoctype() {
    if (_pos + 9 >= _text.length) throw _error('doctype格式无效');
    final afterKeyword = _text.codeUnitAt(_pos + 9);
    if (afterKeyword != 0x20 &&
        afterKeyword != 0x09 &&
        afterKeyword != 0x0A &&
        afterKeyword != 0x0D &&
        afterKeyword != 0x0C) {
      throw _error('doctype格式无效（doctype后必须有空白）');
    }
    final end = _text.indexOf('>', _pos);
    if (end < 0) throw _error('doctype未闭合');
    final content = _text.substring(_pos + 9, end).trim();
    final lower = content.toLowerCase();
    if (lower == 'html') {
      _pos = end + 1;
      return;
    }
    if (content.contains('[') ||
        lower.contains('entity') ||
        lower.contains('system') ||
        lower.contains('public')) {
      throw const DocumentReadException(
        DocumentReadCategory.xxe,
        'HTML doctype携带内部子集/外部标识，一律拒绝',
      );
    }
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      '只接受<!doctype html>，实际为：<!doctype $content>',
    );
  }

  _HtmlElement _parseElement(int depth) {
    _context.checkTime();
    if (depth > _context.limits.maxXmlDepth) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'HTML嵌套深度超过上限 ${_context.limits.maxXmlDepth}',
      );
    }
    if (!_startsWith('<')) throw _error('缺少元素开始标签');
    _pos++;
    final tag = _readTagName();
    if (tag.isEmpty) throw _error('标签名无效');

    final attributes = <String, String>{};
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
      if (_pos == before) throw _error('标签属性之间缺少空白');
      final name = _readAttributeName();
      if (name.isEmpty) throw _error('属性名无效');
      if (attributes.containsKey(name)) throw _error('属性重复：$name');
      _skipWhitespace();
      var value = '';
      if (_startsWith('=')) {
        _pos++;
        _skipWhitespace();
        if (_pos >= _text.length) throw _error('属性值缺失：$name');
        final unit = _text.codeUnitAt(_pos);
        if (unit == 0x22 || unit == 0x27) {
          final quote = unit == 0x22 ? '"' : "'";
          _pos++;
          final end = _text.indexOf(quote, _pos);
          if (end < 0) throw _error('属性值未闭合：$name');
          final raw = _text.substring(_pos, end);
          if (raw.contains('<')) throw _error('属性值不能包含<');
          value = _decodeText(raw, attribute: true);
          _pos = end + 1;
        } else {
          final start = _pos;
          while (_pos < _text.length) {
            final c = _text.codeUnitAt(_pos);
            if (c == 0x20 ||
                c == 0x09 ||
                c == 0x0A ||
                c == 0x0D ||
                c == 0x0C ||
                c == 0x3E) {
              break;
            }
            if (c == 0x22 ||
                c == 0x27 ||
                c == 0x3C ||
                c == 0x3D ||
                c == 0x60) {
              throw _error('未加引号的属性值包含非法字符：$name');
            }
            _pos++;
          }
          if (_pos == start) throw _error('属性值为空：$name');
          value = _decodeText(_text.substring(start, _pos), attribute: true);
        }
      }
      attributes[name] = value;
    }

    _nodes++;
    if (_nodes > _context.limits.maxXmlNodes) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'HTML节点数超过上限 ${_context.limits.maxXmlNodes}',
      );
    }

    final children = <Object>[];
    if (selfClosing || _htmlVoidTags.contains(tag)) {
      return _HtmlElement(tag, attributes, children);
    }

    if (_htmlRawTextTags.contains(tag)) {
      final closeStart = _findRawClosingTag(tag, _pos);
      if (closeStart < 0) throw _error('元素未闭合：$tag');
      final raw = _text.substring(_pos, closeStart);
      final closeEnd = _text.indexOf('>', closeStart + 2 + tag.length);
      if (closeEnd < 0) throw _error('结束标签未闭合：$tag');
      _pos = closeEnd + 1;
      if (raw.isNotEmpty) {
        _nodes++;
        if (_nodes > _context.limits.maxXmlNodes) {
          throw DocumentReadException(
            DocumentReadCategory.budget,
            'HTML节点数超过上限 ${_context.limits.maxXmlNodes}',
          );
        }
        // title is RCDATA (entities decoded); style/script/textarea are raw.
        children.add(
          tag == 'title'
              ? _decodeText(raw, attribute: false)
              : _decodeRawText(raw),
        );
      }
      return _HtmlElement(tag, attributes, children);
    }

    while (true) {
      if (_pos >= _text.length) throw _error('元素未闭合：$tag');
      _context.checkTime();
      if (_text.codeUnitAt(_pos) == 0x3C) {
        if (_startsWith('</')) {
          _pos += 2;
          final closeTag = _readTagName();
          _skipWhitespace();
          if (!_startsWith('>')) throw _error('结束标签格式无效：$closeTag');
          _pos++;
          if (closeTag != tag) {
            throw _error('结束标签不匹配：期望</$tag>，实际</$closeTag>');
          }
          return _HtmlElement(tag, attributes, children);
        }
        if (_startsWith('<!--')) {
          _skipComment();
          continue;
        }
        if (_startsWith('<!')) throw _declarationError();
        if (_startsWith('<?')) throw _error('处理指令不受支持');
        final child = _parseElement(depth + 1);
        children.add(child);
        continue;
      }
      var end = _text.indexOf('<', _pos);
      if (end < 0) end = _text.length;
      final raw = _text.substring(_pos, end);
      _pos = end;
      final decoded = _decodeText(raw, attribute: false);
      if (decoded.isNotEmpty) {
        if (children.isNotEmpty && children.last is String) {
          children[children.length - 1] = (children.last as String) + decoded;
        } else {
          _nodes++;
          if (_nodes > _context.limits.maxXmlNodes) {
            throw DocumentReadException(
              DocumentReadCategory.budget,
              'HTML节点数超过上限 ${_context.limits.maxXmlNodes}',
            );
          }
          children.add(decoded);
        }
      }
    }
  }

  DocumentReadException _declarationError() {
    if (_startsWithIgnoreCase('<!doctype') ||
        _startsWithIgnoreCase('<!entity') ||
        _startsWithIgnoreCase('<!element') ||
        _startsWithIgnoreCase('<!attlist') ||
        _startsWithIgnoreCase('<!notation')) {
      return const DocumentReadException(
        DocumentReadCategory.xxe,
        'HTML包含DTD/实体声明，一律拒绝',
      );
    }
    return _error('不受支持的HTML声明');
  }

  DocumentReadException _error(String message) =>
      DocumentReadException(DocumentReadCategory.xml, 'HTML：$message');

  bool _startsWith(String value) => _text.startsWith(value, _pos);

  bool _startsWithIgnoreCase(String value) {
    if (_pos + value.length > _text.length) return false;
    return _text.substring(_pos, _pos + value.length).toLowerCase() == value;
  }

  void _skipWhitespace() {
    while (_pos < _text.length) {
      final unit = _text.codeUnitAt(_pos);
      if (unit == 0x20 ||
          unit == 0x09 ||
          unit == 0x0A ||
          unit == 0x0D ||
          unit == 0x0C) {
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

  String _readTagName() {
    final start = _pos;
    while (_pos < _text.length) {
      final unit = _text.codeUnitAt(_pos);
      if (unit == 0x20 ||
          unit == 0x09 ||
          unit == 0x0A ||
          unit == 0x0D ||
          unit == 0x0C ||
          unit == 0x2F ||
          unit == 0x3E ||
          unit == 0x3C ||
          unit == 0x3D) {
        break;
      }
      _pos++;
    }
    return _text.substring(start, _pos).toLowerCase();
  }

  String _readAttributeName() {
    final start = _pos;
    while (_pos < _text.length) {
      final unit = _text.codeUnitAt(_pos);
      if (unit == 0x20 ||
          unit == 0x09 ||
          unit == 0x0A ||
          unit == 0x0D ||
          unit == 0x0C ||
          unit == 0x2F ||
          unit == 0x3E ||
          unit == 0x3C ||
          unit == 0x3D ||
          unit == 0x22 ||
          unit == 0x27) {
        break;
      }
      _pos++;
    }
    return _text.substring(start, _pos).toLowerCase();
  }

  /// Finds the start of `</tag ...>` for a raw-text element, ASCII
  /// case-insensitively, without allocating a lowercased copy of the input.
  int _findRawClosingTag(String tag, int from) {
    var index = from;
    while (true) {
      final found = _text.indexOf('</', index);
      if (found < 0) return -1;
      var candidate = found + 2;
      var matches = true;
      if (candidate + tag.length > _text.length) return -1;
      for (var i = 0; i < tag.length; i++) {
        final unit = _text.codeUnitAt(candidate + i);
        final lower = (unit >= 0x41 && unit <= 0x5A) ? unit + 0x20 : unit;
        if (lower != tag.codeUnitAt(i)) {
          matches = false;
          break;
        }
      }
      if (matches) {
        candidate += tag.length;
        while (candidate < _text.length) {
          final unit = _text.codeUnitAt(candidate);
          if (unit == 0x20 ||
              unit == 0x09 ||
              unit == 0x0A ||
              unit == 0x0D ||
              unit == 0x0C) {
            candidate++;
          } else {
            break;
          }
        }
        if (candidate < _text.length && _text.codeUnitAt(candidate) == 0x3E) {
          return found;
        }
      }
      index = found + 2;
    }
  }

  String _decodeText(String raw, {required bool attribute}) {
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
        out.write(attribute ? ' ' : '\n');
        i++;
      } else if (unit == 0x09 || unit == 0x0A || unit == 0x0C) {
        out.write(attribute ? ' ' : String.fromCharCode(unit));
        i++;
      } else {
        i = _appendHtmlChecked(out, raw, i);
      }
    }
    return out.toString();
  }

  String _decodeRawText(String raw) {
    final out = StringBuffer();
    var i = 0;
    while (i < raw.length) {
      final unit = raw.codeUnitAt(i);
      if (unit == 0x0D) {
        if (i + 1 < raw.length && raw.codeUnitAt(i + 1) == 0x0A) i++;
        out.write('\n');
        i++;
      } else if (unit == 0x09 || unit == 0x0A) {
        out.writeCharCode(unit);
        i++;
      } else {
        i = _appendHtmlChecked(out, raw, i);
      }
    }
    return out.toString();
  }

  int _appendHtmlChecked(StringBuffer out, String raw, int index) {
    final unit = raw.codeUnitAt(index);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (index + 1 >= raw.length) throw _error('包含未配对的高代理项');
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
        '包含非法字符 U+${unit.toRadixString(16).padLeft(4, '0')}',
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
        } else if (RegExp(r'^[A-Za-z][A-Za-z0-9]*$').hasMatch(body)) {
          throw DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含不支持的命名实体 &$body;（只允许五个预定义实体与数字字符引用）',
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
    if (!valid) throw _error('字符引用不是合法字符：&$body;');
    return String.fromCharCode(codePoint);
  }
}

// ---------------------------------------------------------------------------
// HTML structure validation → HtmlIr
// ---------------------------------------------------------------------------

bool _isHtmlWhitespaceText(String text) {
  for (final unit in text.codeUnits) {
    if (unit != 0x20 &&
        unit != 0x09 &&
        unit != 0x0A &&
        unit != 0x0D &&
        unit != 0x0C) {
      return false;
    }
  }
  return true;
}

bool _isAllowedHtmlAttribute(String tag, String attribute) {
  switch (tag) {
    case 'html':
      return attribute == 'lang';
    case 'meta':
      return const {'charset', 'name', 'content', 'http-equiv'}
          .contains(attribute);
    case 'main':
    case 'header':
    case 'h1':
    case 'h2':
    case 'h3':
    case 'h4':
    case 'h5':
    case 'h6':
    case 'p':
    case 'ul':
    case 'ol':
    case 'li':
      return attribute == 'class';
    default:
      return false;
  }
}

bool _htmlValueLooksExternal(String value) {
  final lower = value.trim().toLowerCase();
  if (lower.contains('://')) return true;
  if (lower.startsWith('//')) return true;
  if (lower.startsWith('javascript:') ||
      lower.startsWith('data:') ||
      lower.startsWith('vbscript:')) {
    return true;
  }
  return false;
}

DocumentReadException _htmlDisallowedElement(_HtmlElement element) {
  final hasUrlAttribute =
      element.attributes.keys.any(_htmlUrlAttributes.contains);
  final hasUrlValue =
      element.attributes.values.any(_htmlValueLooksExternal);
  if (hasUrlAttribute || hasUrlValue) {
    return DocumentReadException(
      DocumentReadCategory.external,
      'HTML包含外部资源/可执行元素或URL属性：<${element.tag}>',
    );
  }
  if (_htmlExternalCapableTags.contains(element.tag)) {
    return DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML元素<${element.tag}>不在受限静态子集内（不得出现脚本/嵌入/表单/外链元素）',
    );
  }
  return DocumentReadException(
    DocumentReadCategory.unsupported,
    'HTML元素<${element.tag}>不在受限静态子集内',
  );
}

void _checkHtmlAttributes(_HtmlElement element) {
  String? unsupported;
  for (final name in element.attributes.keys) {
    if (_isAllowedHtmlAttribute(element.tag, name)) continue;
    // URL-bearing attributes are external references wherever they appear, so
    // they win over an earlier unsupported attribute (for example
    // <link rel="stylesheet" href="https://...">).
    if (_htmlUrlAttributes.contains(name)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        'HTML元素<${element.tag}>的属性$name引用外部资源或地址',
      );
    }
    if (name.startsWith('on')) {
      unsupported ??= 'HTML事件处理属性$name不受支持：<${element.tag}>';
      continue;
    }
    unsupported ??= 'HTML元素<${element.tag}>不允许属性$name';
  }
  if (unsupported != null) {
    throw DocumentReadException(DocumentReadCategory.unsupported, unsupported);
  }
}

/// Text-only content of a heading/paragraph/list item/title/style element.
String _htmlTextOnly(_HtmlElement element) {
  final out = StringBuffer();
  for (final child in element.children) {
    if (child is String) {
      out.write(child);
    } else if (child is _HtmlElement) {
      throw _htmlDisallowedElement(child);
    }
  }
  return out.toString();
}

bool _cspSourceIsExternal(String source) {
  if (source == "'self'" || source == '*') return true;
  if (source.startsWith("'")) return false;
  // Any unquoted token is a scheme or host source.
  return true;
}

void _validateHtmlCsp(String content) {
  final directives = <String, List<String>>{};
  for (final rawDirective in content.split(';')) {
    final trimmed = rawDirective.trim();
    if (trimmed.isEmpty) continue;
    final tokens = trimmed.split(RegExp(r'\s+'));
    final name = tokens.first.toLowerCase();
    final sources = [
      for (final token in tokens.skip(1)) token.toLowerCase(),
    ];
    if (directives.containsKey(name)) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        'CSP指令重复：$name',
      );
    }
    directives[name] = sources;
  }
  final defaultSources = directives['default-src'];
  if (defaultSources == null) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'CSP缺少default-src指令',
    );
  }
  if (defaultSources.length != 1 || defaultSources.first != "'none'") {
    if (defaultSources.any(_cspSourceIsExternal)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        'CSP的default-src允许外部来源：${defaultSources.join(' ')}',
      );
    }
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      "CSP的default-src必须恰好是'none'",
    );
  }
  for (final entry in directives.entries) {
    final name = entry.key;
    final sources = entry.value;
    if (name == 'default-src') continue;
    if (sources.isEmpty) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        'CSP指令$name没有来源列表',
      );
    }
    if (name == 'style-src') {
      for (final source in sources) {
        if (source == "'none'" || source == "'unsafe-inline'") continue;
        if (_cspSourceIsExternal(source)) {
          throw DocumentReadException(
            DocumentReadCategory.external,
            'CSP的style-src允许外部来源：$source',
          );
        }
        throw DocumentReadException(
          DocumentReadCategory.unsupported,
          "CSP的style-src只允许'none'与'unsafe-inline'：$source",
        );
      }
      continue;
    }
    if (name == 'base-uri' || name == 'form-action') {
      if (sources.length == 1 && sources.first == "'none'") continue;
      if (sources.any(_cspSourceIsExternal)) {
        throw DocumentReadException(
          DocumentReadCategory.external,
          'CSP的$name允许外部来源：${sources.join(' ')}',
        );
      }
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        "CSP的$name必须恰好是'none'",
      );
    }
    if (sources.length == 1 && sources.first == "'none'") continue;
    if (sources.any(_cspSourceIsExternal)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        'CSP的$name允许外部来源：${sources.join(' ')}',
      );
    }
    throw DocumentReadException(
      DocumentReadCategory.unsupported,
      "CSP指令$name不在受限子集内（只允许值为'none'，style-src除外）",
    );
  }
}

void _validateHtmlCss(String css) {
  if (css.contains('\\')) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'CSS转义序列不受支持（可能隐藏外部引用）',
    );
  }
  final lower = css.toLowerCase();
  for (final marker in const [
    '@import',
    'url(',
    '@font-face',
    '@namespace',
    'image-set(',
    'cross-fade(',
  ]) {
    if (lower.contains(marker)) {
      throw DocumentReadException(
        DocumentReadCategory.external,
        'CSS包含外部资源引用（$marker），拒绝',
      );
    }
  }
  for (final marker in const [
    'expression(',
    'javascript:',
    'vbscript:',
    'behavior',
    '-moz-binding',
  ]) {
    if (lower.contains(marker)) {
      throw DocumentReadException(
        DocumentReadCategory.unsupported,
        'CSS包含主动/脚本内容（$marker），拒绝',
      );
    }
  }
}

HtmlIr _htmlBuildIr(_HtmlElement root, _ReadContext context) {
  if (root.tag != 'html') {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      '受限HTML的根元素必须是<html>',
    );
  }
  _checkHtmlAttributes(root);

  _HtmlElement? head;
  _HtmlElement? body;
  for (final child in root.children) {
    if (child is String) {
      if (!_isHtmlWhitespaceText(child)) {
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          'HTML根元素包含裸文本内容',
        );
      }
      continue;
    }
    if (child is _HtmlElement) {
      if (child.tag == 'head') {
        if (head != null) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含多个head',
          );
        }
        head = child;
      } else if (child.tag == 'body') {
        if (body != null) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含多个body',
          );
        }
        body = child;
      } else {
        throw _htmlDisallowedElement(child);
      }
    }
  }
  if (head == null) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML缺少head',
    );
  }
  if (body == null) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML缺少body',
    );
  }

  _checkHtmlAttributes(head);
  String? headTitle;
  var titleSeen = false;
  var cspCount = 0;
  for (final child in head.children) {
    if (child is String) {
      if (!_isHtmlWhitespaceText(child)) {
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          'HTML head包含非空白文本',
        );
      }
      continue;
    }
    if (child is! _HtmlElement) continue;
    _checkHtmlAttributes(child);
    switch (child.tag) {
      case 'title':
        if (titleSeen) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含多个title',
          );
        }
        titleSeen = true;
        headTitle = _htmlTextOnly(child);
      case 'meta':
        final httpEquiv = child.attributes['http-equiv'];
        if (httpEquiv != null) {
          final lower = httpEquiv.toLowerCase();
          if (lower == 'content-security-policy') {
            cspCount++;
            final content = child.attributes['content'];
            if (content == null) {
              throw const DocumentReadException(
                DocumentReadCategory.unsupported,
                'CSP meta缺少content属性',
              );
            }
            _validateHtmlCsp(content);
          } else if (lower == 'refresh') {
            throw const DocumentReadException(
              DocumentReadCategory.external,
              'meta http-equiv="refresh"可触发外部跳转，拒绝',
            );
          } else {
            throw DocumentReadException(
              DocumentReadCategory.unsupported,
              '不支持的meta http-equiv：$httpEquiv',
            );
          }
        } else {
          final charset = child.attributes['charset'];
          if (charset != null && charset.toLowerCase() != 'utf-8') {
            throw DocumentReadException(
              DocumentReadCategory.unsupported,
              'meta charset只支持utf-8，实际为：$charset',
            );
          }
          final name = child.attributes['name'];
          if (name != null && child.attributes['content'] == null) {
            throw const DocumentReadException(
              DocumentReadCategory.unsupported,
              'meta name缺少content属性',
            );
          }
          if (charset == null && name == null) {
            throw const DocumentReadException(
              DocumentReadCategory.unsupported,
              'meta缺少charset/name/http-equiv之一',
            );
          }
        }
      case 'style':
        _validateHtmlCss(_htmlTextOnly(child));
      default:
        throw _htmlDisallowedElement(child);
    }
  }
  if (cspCount == 0) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      "HTML缺少Content-Security-Policy meta（必须包含default-src 'none'）",
    );
  }
  if (cspCount > 1) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML包含多个CSP meta',
    );
  }

  _checkHtmlAttributes(body);
  _HtmlElement? main;
  for (final child in body.children) {
    if (child is String) {
      if (!_isHtmlWhitespaceText(child)) {
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          'HTML body包含裸文本内容',
        );
      }
      continue;
    }
    if (child is _HtmlElement) {
      if (child.tag == 'main') {
        if (main != null) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含多个main',
          );
        }
        main = child;
      } else {
        throw _htmlDisallowedElement(child);
      }
    }
  }
  if (main == null) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML缺少main内容容器',
    );
  }
  _checkHtmlAttributes(main);

  final blocks = <Map<String, Object?>>[];
  String? headerTitle;
  var headerSeen = false;
  for (final child in main.children) {
    if (child is String) {
      if (!_isHtmlWhitespaceText(child)) {
        throw const DocumentReadException(
          DocumentReadCategory.unsupported,
          'HTML main包含裸文本（文本必须位于h1..h6/p/li内）',
        );
      }
      continue;
    }
    if (child is! _HtmlElement) continue;
    _checkHtmlAttributes(child);
    switch (child.tag) {
      case 'header':
        if (headerSeen) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML包含多个header',
          );
        }
        headerSeen = true;
        String? headerH1;
        for (final headerChild in child.children) {
          if (headerChild is String) {
            if (!_isHtmlWhitespaceText(headerChild)) {
              throw const DocumentReadException(
                DocumentReadCategory.unsupported,
                'HTML header包含非空白文本',
              );
            }
            continue;
          }
          if (headerChild is! _HtmlElement) continue;
          if (headerChild.tag != 'h1') {
            throw _htmlDisallowedElement(headerChild);
          }
          if (headerH1 != null) {
            throw const DocumentReadException(
              DocumentReadCategory.unsupported,
              'HTML header包含多个h1',
            );
          }
          _checkHtmlAttributes(headerChild);
          headerH1 = _htmlTextOnly(headerChild);
        }
        if (headerH1 == null) {
          throw const DocumentReadException(
            DocumentReadCategory.unsupported,
            'HTML header缺少h1标题',
          );
        }
        headerTitle = headerH1;
      case 'h1':
      case 'h2':
      case 'h3':
      case 'h4':
      case 'h5':
      case 'h6':
        final level = child.tag.codeUnitAt(1) - 0x30;
        blocks.add({
          'type': 'heading',
          'text': _htmlTextOnly(child),
          'level': level,
        });
      case 'p':
        blocks.add({
          'type': 'paragraph',
          'text': _htmlTextOnly(child),
        });
      case 'ul':
      case 'ol':
        final items = <String>[];
        for (final item in child.children) {
          if (item is String) {
            if (!_isHtmlWhitespaceText(item)) {
              throw DocumentReadException(
                DocumentReadCategory.unsupported,
                'HTML列表包含裸文本（列表项必须位于li内）',
              );
            }
            continue;
          }
          if (item is! _HtmlElement) continue;
          if (item.tag != 'li') throw _htmlDisallowedElement(item);
          _checkHtmlAttributes(item);
          items.add(_htmlTextOnly(item));
        }
        blocks.add({
          'type': 'list',
          'ordered': child.tag == 'ol',
          'items': items,
        });
      default:
        throw _htmlDisallowedElement(child);
    }
  }

  String? title;
  if (headerTitle != null && headTitle != null) {
    if (headerTitle == headTitle) {
      title = headerTitle;
    } else if (headerTitle.isEmpty || headTitle.isEmpty) {
      title = headerTitle.isEmpty ? headTitle : headerTitle;
    } else {
      throw const DocumentReadException(
        DocumentReadCategory.unsupported,
        'HTML的<title>与header中的h1标题不一致',
      );
    }
  } else {
    title = headerTitle ?? headTitle;
  }
  if (title == null) {
    throw const DocumentReadException(
      DocumentReadCategory.unsupported,
      'HTML缺少标题（<title>或header h1）',
    );
  }

  final ir = _validateRead(
    {
      'schemaVersion': 1,
      'kind': 'html',
      'title': title,
      'blocks': blocks,
    },
    context,
    'HTML',
  );
  return ir as HtmlIr;
}
