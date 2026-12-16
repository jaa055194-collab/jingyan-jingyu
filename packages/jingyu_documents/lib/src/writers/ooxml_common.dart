/// Small shared builders for OOXML package parts: content types, package
/// relationships and the two docProps parts. All parts are deterministic and
/// use fixed metadata (no wall-clock timestamps, no random ids).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'byte_utils.dart';

/// XML declaration shared by every XML part in the packages.
const String kXmlDeclaration =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';

/// Fixed timestamp written to docProps/core.xml. Deterministic by design.
const String kFixedW3cdtf = '2024-01-01T00:00:00Z';

/// Application name written to docProps.
const String kApplicationName = 'Jingyu Documents';

// Content types.
const String kContentTypeRels =
    'application/vnd.openxmlformats-package.relationships+xml';
const String kContentTypeXml = 'application/xml';
const String kContentTypeCore =
    'application/vnd.openxmlformats-package.core-properties+xml';
const String kContentTypeApp =
    'application/vnd.openxmlformats-officedocument.extended-properties+xml';

// Relationship types.
const String kRelOfficeDocument =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument';
const String kRelCoreProperties =
    'http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties';
const String kRelExtendedProperties =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties';

/// Namespaces shared by the WordprocessingML / SpreadsheetML / PresentationML
/// parts.
const String kNsPackageRelationships =
    'http://schemas.openxmlformats.org/package/2006/relationships';

/// Encodes a static XML string as a single UTF-8 byte list.
Uint8List xmlPartBytes(String xml) => Uint8List.fromList(utf8.encode(xml));

/// A content-type override for a single part.
typedef ContentTypeOverride = ({String partName, String contentType});

/// One relationship entry in a `.rels` part.
typedef Relationship = ({String id, String type, String target});

/// Builds `[Content_Types].xml`.
String contentTypesXml(List<ContentTypeOverride> overrides) {
  final out = StringBuffer(kXmlDeclaration)
    ..write(
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
    )
    ..write(
      '<Default Extension="rels" ContentType="$kContentTypeRels"/>'
      '<Default Extension="xml" ContentType="$kContentTypeXml"/>',
    );
  for (final override in overrides) {
    out.write(
      '<Override PartName="${override.partName}" '
      'ContentType="${override.contentType}"/>',
    );
  }
  out.write('</Types>');
  return out.toString();
}

/// Builds a `.rels` part from relationship entries in the given order.
///
/// All values are static ASCII strings supplied by the writers, so no escaping
/// is necessary; ids and targets are kept in one place to keep the package
/// graph consistent.
String relationshipsXml(List<Relationship> relationships) {
  final out = StringBuffer(kXmlDeclaration)
    ..write('<Relationships xmlns="$kNsPackageRelationships">');
  for (final relationship in relationships) {
    out.write(
      '<Relationship Id="${relationship.id}" Type="${relationship.type}" '
      'Target="${relationship.target}"/>',
    );
  }
  out.write('</Relationships>');
  return out.toString();
}

/// Builds `docProps/core.xml`.
///
/// [title] is IR text and is validated/escaped here; [description] is a
/// static package description.
String corePropertiesXml({String? title, String? description}) {
  final out = StringBuffer(kXmlDeclaration)
    ..write(
      '<cp:coreProperties '
      'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:dcterms="http://purl.org/dc/terms/" '
      'xmlns:dcmitype="http://purl.org/dc/dcmitype/" '
      'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">',
    );
  if (title != null) {
    out.write('<dc:title>${escapeXmlText(title, '文档标题')}</dc:title>');
  }
  if (description != null) {
    out.write('<dc:description>$description</dc:description>');
  }
  out
    ..write('<dc:creator>$kApplicationName</dc:creator>')
    ..write('<cp:lastModifiedBy>$kApplicationName</cp:lastModifiedBy>')
    ..write(
      '<dcterms:created xsi:type="dcterms:W3CDTF">$kFixedW3cdtf</dcterms:created>',
    )
    ..write(
      '<dcterms:modified xsi:type="dcterms:W3CDTF">$kFixedW3cdtf</dcterms:modified>',
    )
    ..write('</cp:coreProperties>');
  return out.toString();
}

/// Builds `docProps/app.xml`.
///
/// Elements follow the `CT_Properties` sequence order from ECMA-376.
String extendedPropertiesXml({
  String? presentationFormat,
  int? slides,
  int? pages,
}) {
  final out = StringBuffer(kXmlDeclaration)
    ..write(
      '<Properties '
      'xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
      'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">',
    );
  if (pages != null) out.write('<Pages>$pages</Pages>');
  if (presentationFormat != null) {
    out.write('<PresentationFormat>$presentationFormat</PresentationFormat>');
  }
  if (slides != null) out.write('<Slides>$slides</Slides>');
  out
    ..write('<Application>$kApplicationName</Application>')
    ..write('<AppVersion>1.0</AppVersion>')
    ..write('<DocSecurity>0</DocSecurity>')
    ..write('</Properties>');
  return out.toString();
}
