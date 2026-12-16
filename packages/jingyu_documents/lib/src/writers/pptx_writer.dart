/// Streaming PPTX (PresentationML) writer.
///
/// Emits a self-contained minimal 16:9 presentation: presentation part,
/// one slide master, one blank slide layout, one theme, presProps/viewProps,
/// docProps and one slide part + rels per IR slide. Each slide contains two
/// ordinary editable text boxes (title and bullet stack) — not flattened
/// images and not placeholder-dependent — so text can be edited in PowerPoint,
/// Keynote, LibreOffice Impress or python-pptx.
///
/// The number of slides is exactly the number of IR slides (1..100); the
/// sample IR exercises three or more. Chinese text is UTF-8, runs are tagged
/// `zh-CN`, and the theme names a CJK-capable font for the East Asian script.
/// All metadata is fixed, so identical IR yields identical bytes.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors.dart';
import '../ir.dart';
import '../zip_stream.dart';
import 'byte_utils.dart';
import 'ooxml_common.dart';

const String _aNs = 'http://schemas.openxmlformats.org/drawingml/2006/main';
const String _rNs =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _pNs =
    'http://schemas.openxmlformats.org/presentationml/2006/main';

const String _ctPresentation =
    'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml';
const String _ctSlide =
    'application/vnd.openxmlformats-officedocument.presentationml.slide+xml';
const String _ctSlideMaster =
    'application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml';
const String _ctSlideLayout =
    'application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml';
const String _ctTheme =
    'application/vnd.openxmlformats-officedocument.theme+xml';
const String _ctPresProps =
    'application/vnd.openxmlformats-officedocument.presentationml.presProps+xml';
const String _ctViewProps =
    'application/vnd.openxmlformats-officedocument.presentationml.viewProps+xml';

const String _relSlide =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide';
const String _relSlideMaster =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster';
const String _relSlideLayout =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout';
const String _relTheme =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme';
const String _relPresProps =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/presProps';
const String _relViewProps =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships/viewProps';

const String _description =
    'Generated locally from the versioned Jingyu document IR.';

/// Builds the PPTX package for a validated [ir] as a lazy byte stream.
///
/// Every step after the eager chunk-size check happens while the returned
/// iterable is consumed.
Iterable<List<int>> writePptxArchive(
  PptxIr ir, {
  required int chunkSize,
}) sync* {
  if (ir.slides.isEmpty || ir.slides.length > maxPptxSlides) {
    throw const DocumentWriteException('PPTX必须包含1至100张幻灯片');
  }
  final slideCount = ir.slides.length;
  final entries = <ZipEntry>[
    ZipEntry('[Content_Types].xml', [
      xmlPartBytes(_contentTypesXml(slideCount)),
    ]),
    ZipEntry('_rels/.rels', [xmlPartBytes(_packageRelsXml())]),
    ZipEntry('docProps/core.xml', [
      xmlPartBytes(
        corePropertiesXml(
          title: ir.slides.first.title,
          description: _description,
        ),
      ),
    ]),
    ZipEntry('docProps/app.xml', [
      xmlPartBytes(
        extendedPropertiesXml(
          presentationFormat: 'On-screen Show (16:9)',
          slides: slideCount,
        ),
      ),
    ]),
    ZipEntry('ppt/presentation.xml', [
      xmlPartBytes(_presentationXml(slideCount)),
    ]),
    ZipEntry('ppt/_rels/presentation.xml.rels', [
      xmlPartBytes(_presentationRelsXml(slideCount)),
    ]),
    ZipEntry('ppt/presProps.xml', [xmlPartBytes(_presPropsXml)]),
    ZipEntry('ppt/viewProps.xml', [xmlPartBytes(_viewPropsXml)]),
    ZipEntry('ppt/theme/theme1.xml', [xmlPartBytes(_themeXml)]),
    ZipEntry('ppt/slideMasters/slideMaster1.xml', [
      xmlPartBytes(_slideMasterXml),
    ]),
    ZipEntry('ppt/slideMasters/_rels/slideMaster1.xml.rels', [
      xmlPartBytes(_slideMasterRelsXml()),
    ]),
    ZipEntry('ppt/slideLayouts/slideLayout1.xml', [
      xmlPartBytes(_slideLayoutXml),
    ]),
    ZipEntry('ppt/slideLayouts/_rels/slideLayout1.xml.rels', [
      xmlPartBytes(_slideLayoutRelsXml()),
    ]),
    for (var i = 0; i < slideCount; i++)
      ZipEntry('ppt/slides/slide${i + 1}.xml', _slideXml(ir.slides[i])),
    for (var i = 0; i < slideCount; i++)
      ZipEntry('ppt/slides/_rels/slide${i + 1}.xml.rels', [
        xmlPartBytes(_slideRelsXml()),
      ]),
  ];
  yield* writeZipBytes(entries, chunkSize: chunkSize);
}

String _contentTypesXml(int slideCount) => contentTypesXml([
  (partName: '/ppt/presentation.xml', contentType: _ctPresentation),
  (partName: '/ppt/presProps.xml', contentType: _ctPresProps),
  (partName: '/ppt/viewProps.xml', contentType: _ctViewProps),
  (partName: '/ppt/theme/theme1.xml', contentType: _ctTheme),
  (partName: '/ppt/slideMasters/slideMaster1.xml', contentType: _ctSlideMaster),
  (partName: '/ppt/slideLayouts/slideLayout1.xml', contentType: _ctSlideLayout),
  for (var i = 0; i < slideCount; i++)
    (partName: '/ppt/slides/slide${i + 1}.xml', contentType: _ctSlide),
  (partName: '/docProps/core.xml', contentType: kContentTypeCore),
  (partName: '/docProps/app.xml', contentType: kContentTypeApp),
]);

String _packageRelsXml() => relationshipsXml([
  (id: 'rId1', type: kRelOfficeDocument, target: 'ppt/presentation.xml'),
  (id: 'rId2', type: kRelCoreProperties, target: 'docProps/core.xml'),
  (id: 'rId3', type: kRelExtendedProperties, target: 'docProps/app.xml'),
]);

/// Presentation relationships: rId1 master, rId2 theme, rId3.. slides,
/// then presProps and viewProps. The slide rIds match `p:sldId` entries in
/// presentation.xml.
String _presentationRelsXml(int slideCount) => relationshipsXml([
  (id: 'rId1', type: _relSlideMaster, target: 'slideMasters/slideMaster1.xml'),
  (id: 'rId2', type: _relTheme, target: 'theme/theme1.xml'),
  for (var i = 0; i < slideCount; i++)
    (id: 'rId${i + 3}', type: _relSlide, target: 'slides/slide${i + 1}.xml'),
  (id: 'rId${slideCount + 3}', type: _relPresProps, target: 'presProps.xml'),
  (id: 'rId${slideCount + 4}', type: _relViewProps, target: 'viewProps.xml'),
]);

String _slideMasterRelsXml() => relationshipsXml([
  (
    id: 'rId1',
    type: _relSlideLayout,
    target: '../slideLayouts/slideLayout1.xml',
  ),
  (id: 'rId2', type: _relTheme, target: '../theme/theme1.xml'),
]);

String _slideLayoutRelsXml() => relationshipsXml([
  (
    id: 'rId1',
    type: _relSlideMaster,
    target: '../slideMasters/slideMaster1.xml',
  ),
]);

String _slideRelsXml() => relationshipsXml([
  (
    id: 'rId1',
    type: _relSlideLayout,
    target: '../slideLayouts/slideLayout1.xml',
  ),
]);

String _presentationXml(int slideCount) {
  final out = StringBuffer(kXmlDeclaration)
    ..write('<p:presentation xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs">')
    ..write(
      '<p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/>'
      '</p:sldMasterIdLst>',
    )
    ..write('<p:sldIdLst>');
  for (var i = 0; i < slideCount; i++) {
    // Slide ids start at 256 and are unique; rIds match the slide rels.
    out.write('<p:sldId id="${256 + i}" r:id="rId${i + 3}"/>');
  }
  out
    ..write('</p:sldIdLst>')
    ..write('<p:sldSz cx="12192000" cy="6858000"/>')
    ..write('<p:notesSz cx="6858000" cy="9144000"/>')
    ..write('</p:presentation>');
  return out.toString();
}

const String _presPropsXml =
    '$kXmlDeclaration<p:presentationPr xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs"/>';

const String _viewPropsXml =
    '$kXmlDeclaration'
    '<p:viewPr xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs">'
    '<p:normalViewPr><p:restoredLeft sz="15620"/><p:restoredTop sz="94660"/></p:normalViewPr>'
    '<p:gridSpacing cx="76200" cy="76200"/>'
    '</p:viewPr>';

const String _groupShapeHeader =
    '<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>'
    '<p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/>'
    '<a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>';

const String _slideMasterXml =
    '$kXmlDeclaration'
    '<p:sldMaster xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs">'
    '<p:cSld name="Jingyu Master"><p:spTree>$_groupShapeHeader</p:spTree></p:cSld>'
    '<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" '
    'accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" '
    'accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>'
    '<p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst>'
    '<p:txStyles>'
    '<p:titleStyle><a:lvl1pPr algn="l"><a:defRPr sz="2800" b="1">'
    '<a:solidFill><a:srgbClr val="18212F"/></a:solidFill>'
    '</a:defRPr></a:lvl1pPr></p:titleStyle>'
    '<p:bodyStyle><a:lvl1pPr marL="342900" indent="-342900"><a:defRPr sz="2000">'
    '<a:solidFill><a:srgbClr val="2E3A48"/></a:solidFill>'
    '</a:defRPr></a:lvl1pPr></p:bodyStyle>'
    '<p:otherStyle><a:lvl1pPr><a:defRPr sz="1800"/></a:lvl1pPr></p:otherStyle>'
    '</p:txStyles>'
    '</p:sldMaster>';

const String _slideLayoutXml =
    '$kXmlDeclaration'
    '<p:sldLayout xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs" '
    'type="blank" preserve="1">'
    '<p:cSld name="Blank"><p:spTree>$_groupShapeHeader</p:spTree></p:cSld>'
    '<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>'
    '</p:sldLayout>';

const String _themeXml =
    '$kXmlDeclaration'
    '<a:theme xmlns:a="$_aNs" name="Jingyu">'
    '<a:themeElements>'
    '<a:clrScheme name="Jingyu">'
    '<a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>'
    '<a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>'
    '<a:dk2><a:srgbClr val="18212F"/></a:dk2>'
    '<a:lt2><a:srgbClr val="F7F8FA"/></a:lt2>'
    '<a:accent1><a:srgbClr val="2F6FED"/></a:accent1>'
    '<a:accent2><a:srgbClr val="ED7D31"/></a:accent2>'
    '<a:accent3><a:srgbClr val="A5A5A5"/></a:accent3>'
    '<a:accent4><a:srgbClr val="FFC000"/></a:accent4>'
    '<a:accent5><a:srgbClr val="5B9BD5"/></a:accent5>'
    '<a:accent6><a:srgbClr val="70AD47"/></a:accent6>'
    '<a:hlink><a:srgbClr val="0563C1"/></a:hlink>'
    '<a:folHlink><a:srgbClr val="954F72"/></a:folHlink>'
    '</a:clrScheme>'
    '<a:fontScheme name="Jingyu">'
    '<a:majorFont><a:latin typeface="Aptos Display"/><a:ea typeface="Microsoft YaHei"/>'
    '<a:cs typeface=""/><a:font script="Hans" typeface="Microsoft YaHei"/></a:majorFont>'
    '<a:minorFont><a:latin typeface="Aptos"/><a:ea typeface="Microsoft YaHei"/>'
    '<a:cs typeface=""/><a:font script="Hans" typeface="Microsoft YaHei"/></a:minorFont>'
    '</a:fontScheme>'
    '<a:fmtScheme name="Jingyu">'
    '<a:fillStyleLst>'
    '<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>'
    '<a:solidFill><a:schemeClr val="phClr"><a:tint val="50000"/></a:schemeClr></a:solidFill>'
    '<a:solidFill><a:schemeClr val="phClr"><a:shade val="50000"/></a:schemeClr></a:solidFill>'
    '</a:fillStyleLst>'
    '<a:lnStyleLst>'
    '<a:ln w="6350" cap="flat" cmpd="sng" algn="ctr"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/><a:miter lim="800000"/></a:ln>'
    '<a:ln w="12700" cap="flat" cmpd="sng" algn="ctr"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/><a:miter lim="800000"/></a:ln>'
    '<a:ln w="19050" cap="flat" cmpd="sng" algn="ctr"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:prstDash val="solid"/><a:miter lim="800000"/></a:ln>'
    '</a:lnStyleLst>'
    '<a:effectStyleLst>'
    '<a:effectStyle><a:effectLst/></a:effectStyle>'
    '<a:effectStyle><a:effectLst/></a:effectStyle>'
    '<a:effectStyle><a:effectLst/></a:effectStyle>'
    '</a:effectStyleLst>'
    '<a:bgFillStyleLst>'
    '<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>'
    '<a:solidFill><a:schemeClr val="phClr"><a:tint val="95000"/></a:schemeClr></a:solidFill>'
    '<a:solidFill><a:schemeClr val="phClr"><a:shade val="90000"/></a:schemeClr></a:solidFill>'
    '</a:bgFillStyleLst>'
    '</a:fmtScheme>'
    '</a:themeElements>'
    '<a:objectDefaults/><a:extraClrSchemeLst/>'
    '</a:theme>';

const String _titleShapeOpen =
    '<p:sp><p:nvSpPr><p:cNvPr id="2" name="Title 1"/>'
    '<p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>'
    '<p:spPr><a:xfrm><a:off x="594360" y="502920"/>'
    '<a:ext cx="10972800" cy="640080"/></a:xfrm>'
    '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr>'
    '<p:txBody><a:bodyPr wrap="square" lIns="0" tIns="0" rIns="0" bIns="0" anchor="ctr">'
    '<a:normAutofit/></a:bodyPr><a:lstStyle/>';

const String _bodyShapeOpen =
    '<p:sp><p:nvSpPr><p:cNvPr id="3" name="Content 2"/>'
    '<p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>'
    '<p:spPr><a:xfrm><a:off x="777240" y="1508760"/>'
    '<a:ext cx="10515600" cy="4389120"/></a:xfrm>'
    '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr>'
    '<p:txBody><a:bodyPr wrap="square" lIns="45720" tIns="45720" '
    'rIns="45720" bIns="45720" anchor="t"><a:normAutofit/></a:bodyPr>'
    '<a:lstStyle/>';

const String _shapeClose = '</p:txBody></p:sp>';

String _titleParagraphXml(String title, String context) {
  if (title.isEmpty) {
    return '<a:p><a:endParaRPr lang="zh-CN" altLang="en-US" sz="2800" b="1" dirty="0"/></a:p>';
  }
  final escaped = escapeXmlText(title, context);
  return '<a:p><a:pPr algn="l"/><a:r>'
      '<a:rPr lang="zh-CN" altLang="en-US" sz="2800" b="1" dirty="0">'
      '<a:solidFill><a:srgbClr val="18212F"/></a:solidFill></a:rPr>'
      '<a:t xml:space="preserve">$escaped</a:t></a:r></a:p>';
}

String _bulletParagraphXml(String bullet, String context) {
  const pPr =
      '<a:pPr marL="342900" indent="-342900">'
      '<a:spcBef><a:spcPts val="600"/></a:spcBef>'
      '<a:buFont typeface="Arial"/><a:buChar char="\u2022"/></a:pPr>';
  if (bullet.isEmpty) {
    return '<a:p>$pPr'
        '<a:endParaRPr lang="zh-CN" altLang="en-US" sz="2000" dirty="0"/></a:p>';
  }
  final escaped = escapeXmlText(bullet, context);
  return '<a:p>$pPr<a:r>'
      '<a:rPr lang="zh-CN" altLang="en-US" sz="2000" dirty="0">'
      '<a:solidFill><a:srgbClr val="2E3A48"/></a:solidFill></a:rPr>'
      '<a:t xml:space="preserve">$escaped</a:t></a:r></a:p>';
}

Iterable<List<int>> _slideXml(PptxSlide slide) sync* {
  yield _utf8(
    '$kXmlDeclaration<p:sld xmlns:a="$_aNs" xmlns:r="$_rNs" xmlns:p="$_pNs">'
    '<p:cSld>'
    '<p:bg><p:bgPr><a:solidFill><a:srgbClr val="F7F8FA"/></a:solidFill>'
    '<a:effectLst/></p:bgPr></p:bg>'
    '<p:spTree>$_groupShapeHeader',
  );
  // Title text box (always present).
  yield _utf8(
    '$_titleShapeOpen${_titleParagraphXml(slide.title, '幻灯片标题')}$_shapeClose',
  );
  // Bullet text box: only when the slide has bullets, mirroring the reference
  // (a slide with no bullets shows just its title). One <a:p> per bullet,
  // each slice escaped on its own.
  if (slide.bullets.isNotEmpty) {
    yield _utf8(_bodyShapeOpen);
    for (final bullet in slide.bullets) {
      yield _utf8(_bulletParagraphXml(bullet, '幻灯片要点'));
    }
    yield _utf8(_shapeClose);
  }
  yield _utf8(
    '</p:spTree></p:cSld>'
    '<p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>'
    '</p:sld>',
  );
}

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));
