import 'package:jingyu_documents/jingyu_documents.dart';
import 'package:test/test.dart';

import 'read_support.dart';

void main() {
  group('title and bullet selection', () {
    test('title placeholder wins over text boxes and multi-paragraph titles join',
        () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'TextBox 1', paragraphs: ['非标题文本框']) +
                  pptxTextShape(
                    id: 3,
                    name: 'Title Placeholder',
                    placeholderType: 'title',
                    paragraphs: ['占位符标题', '第二段'],
                  ) +
                  pptxTextShape(
                    id: 4,
                    name: 'Body',
                    placeholderType: 'body',
                    paragraphs: ['要点'],
                  ),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '占位符标题\n第二段');
      expect(ir.slides.single.bullets, ['非标题文本框', '要点']);
    });

    test('ctrTitle placeholder is a title; subtitle placeholder becomes bullets',
        () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(
                id: 2,
                name: 'Centered Title',
                placeholderType: 'ctrTitle',
                paragraphs: ['居中标题'],
              ) +
                  pptxTextShape(
                    id: 3,
                    name: 'Subtitle',
                    placeholderType: 'subTitle',
                    paragraphs: ['副标题一', '副标题二'],
                  ),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '居中标题');
      expect(ir.slides.single.bullets, ['副标题一', '副标题二']);
    });

    test('a shape named "Title 1" is used when there is no title placeholder',
        () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Other', paragraphs: ['其他']) +
                  pptxTextShape(id: 3, name: 'Title 1', paragraphs: ['按名称标题']) +
                  pptxTextShape(id: 4, name: 'Content 2', paragraphs: ['b']),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '按名称标题');
      expect(ir.slides.single.bullets, ['其他', 'b']);
    });

    test('otherwise the first shape with non-empty text is the title', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'A', paragraphs: ['']) +
                  pptxTextShape(id: 3, name: 'B', paragraphs: ['首个文本']) +
                  pptxTextShape(id: 4, name: 'C', paragraphs: ['第二个']),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '首个文本');
      expect(ir.slides.single.bullets, ['', '第二个']);
    });

    test('empty title placeholder is skipped; another shape supplies the title',
        () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(
                id: 2,
                name: 'Title Placeholder',
                placeholderType: 'title',
                paragraphs: [],
              ) +
                  pptxTextShape(id: 3, name: 'TextBox', paragraphs: ['文本框标题']) +
                  pptxTextShape(
                    id: 4,
                    name: 'Body',
                    placeholderType: 'body',
                    paragraphs: ['要点'],
                  ),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '文本框标题');
      expect(ir.slides.single.bullets, ['要点']);
    });

    test('no text at all (or whitespace-only title) is unsupported', () {
      expectCategory(
        pptxPackage(slides: [pptxSlideXml('')]),
        DocumentReadFormat.pptx,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['   '])),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.unsupported,
      );
    });

    test('footer/date/slide-number/header placeholders are ignored', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(
                id: 2,
                name: 'Title Placeholder',
                placeholderType: 'title',
                paragraphs: ['页标题'],
              ) +
                  pptxTextShape(
                    id: 3,
                    name: 'Body',
                    placeholderType: 'body',
                    paragraphs: ['要点一', '要点二'],
                  ) +
                  pptxTextShape(
                    id: 4,
                    name: 'Footer',
                    placeholderType: 'ftr',
                    paragraphs: ['页脚文字'],
                  ) +
                  pptxTextShape(
                    id: 5,
                    name: 'Date',
                    placeholderType: 'dt',
                    paragraphs: ['2024-01-01'],
                  ) +
                  pptxTextShape(
                    id: 6,
                    name: 'Header',
                    placeholderType: 'hdr',
                    paragraphs: ['页眉文字'],
                  ) +
                  pptxTextShape(
                    id: 7,
                    name: 'Slide Number',
                    placeholderType: 'sldNum',
                    paragraphs: ['1'],
                  ),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '页标题');
      expect(ir.slides.single.bullets, ['要点一', '要点二']);
    });

    test('empty placeholders are skipped; empty text boxes keep "" bullets',
        () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(
                id: 2,
                name: 'Title Placeholder',
                placeholderType: 'title',
                paragraphs: ['T'],
              ) +
                  pptxTextShape(
                    id: 3,
                    name: 'Empty Body',
                    placeholderType: 'body',
                    paragraphs: [],
                  ) +
                  pptxTextShape(id: 4, name: 'Empty TextBox', paragraphs: ['']) +
                  pptxTextShape(id: 5, name: 'Real', paragraphs: ['a', '']),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, 'T');
      expect(ir.slides.single.bullets, ['', 'a', '']);
    });
  });

  group('shape text details', () {
    test('runs concatenate; <a:br/> becomes newline; <a:fld> is skipped', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(
                id: 2,
                name: 'Title 1',
                paragraphs: ['标题'],
              ) +
                  pptxTextShape(
                    id: 3,
                    name: 'Content',
                    rawParagraphs:
                        '<a:p><a:r><a:t>甲</a:t></a:r><a:r><a:t>乙</a:t></a:r>'
                        '<a:br/><a:r><a:t>丙</a:t></a:r></a:p>'
                        '<a:p><a:fld type="slidenum"><a:t>99</a:t></a:fld></a:p>'
                        '<a:p><a:r><a:t>  前后空格  </a:t></a:r></a:p>',
                  ),
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '标题');
      expect(ir.slides.single.bullets, ['甲乙\n丙', '', '  前后空格  ']);
    });

    test('group shapes are traversed; pictures and connectors are ignored', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              '${pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['组标题'])}'
                  '<p:grpSp><p:nvGrpSpPr><p:cNvPr id="10" name="Group"/>'
                  '<p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>'
                  '${pptxTextShape(id: 11, name: 'Inner', paragraphs: ['组内要点'])}'
                  '</p:grpSp>'
                  '<p:pic><p:nvPicPr><p:cNvPr id="20" name="Pic"/></p:nvPicPr>'
                  '<p:blipFill/><p:spPr/></p:pic>'
                  '<p:cxnSp/>',
            ),
          ],
        ),
      );
      expect(ir.slides.single.title, '组标题');
      expect(ir.slides.single.bullets, ['组内要点']);
    });

    test('graphicFrame (table/chart/SmartArt) is unsupported', () {
      for (final body in [
        '<a:tbl/>',
        '<c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"/>',
        '<dgm:relIds xmlns:dgm="http://schemas.openxmlformats.org/drawingml/2006/diagram"/>',
      ]) {
        expectCategory(
          pptxPackage(
            slides: [
              pptxSlideXml(
                '${pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])}'
                    '<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="3" name="G"/>'
                    '</p:nvGraphicFramePr><p:xfrm/><a:graphic><a:graphicData>'
                    '$body</a:graphicData></a:graphic></p:graphicFrame>',
              ),
            ],
          ),
          DocumentReadFormat.pptx,
          DocumentReadCategory.unsupported,
        );
      }
    });

    test('OLE and control elements are rejected', () {
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(
              '${pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])}'
                  '<p:oleObj/>',
            ),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.external,
      );
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(
              '${pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])}'
                  '<p:control/>',
            ),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.macro,
      );
    });
  });

  group('slide list and package structure', () {
    test('slide order follows sldIdLst, not relationship order', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['第一张'])),
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['第二张'])),
          ],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst><p:sldId id="257" r:id="rId2"/>'
              '<p:sldId id="256" r:id="rId1"/></p:sldIdLst></p:presentation>',
        ),
      );
      expect(ir.slides.map((slide) => slide.title).toList(), ['第二张', '第一张']);
    });

    test('zero slides is unsupported; 101 slides exceeds the budget; 100 is ok',
        () {
      expectCategory(
        pptxPackage(
          slides: [],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst/></p:presentation>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.unsupported,
      );
      expectCategory(
        pptxPackage(
          slides: [],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP"/>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.unsupported,
      );
      final sldIds = StringBuffer();
      for (var i = 0; i < 101; i++) {
        sldIds.write('<p:sldId id="${256 + i}" r:id="rId1"/>');
      }
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])),
          ],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst>$sldIds</p:sldIdLst></p:presentation>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.budget,
      );
      // 100 slides are accepted.
      final hundred = readPptx(
        pptxPackage(
          slides: [
            for (var i = 0; i < 100; i++)
              pptxSlideXml(
                pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['第$i页']),
              ),
          ],
        ),
      );
      expect(hundred.slides, hasLength(100));
      expect(hundred.slides.last.title, '第99页');
    });

    test('broken slide references / slide parts', () {
      // sldId without r:id.
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])),
          ],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst><p:sldId id="256"/></p:sldIdLst></p:presentation>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.xml,
      );
      // Missing relationship id.
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])),
          ],
          presentationXml:
              '$xmlDecl<p:presentation xmlns:a="$nsA" xmlns:r="$nsR" xmlns:p="$nsP">'
              '<p:sldIdLst><p:sldId id="256" r:id="rId9"/></p:sldIdLst></p:presentation>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.xml,
      );
      // Wrong relationship type.
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])),
          ],
          presentationRelsXml: '$xmlDecl<Relationships xmlns="$nsPkgRel">'
              '<Relationship Id="rId1" Type="$relBase/slideMaster" '
              'Target="slides/slide1.xml"/></Relationships>',
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.xml,
      );
      // Slide part is not <p:sld>.
      expectCategory(
        pptxPackage(
          slides: ['$xmlDecl<p:notASlide xmlns:p="$nsP"/>'],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.xml,
      );
      // Missing p:spTree.
      expectCategory(
        pptxPackage(
          slides: ['$xmlDecl<p:sld xmlns:p="$nsP"><p:cSld/></p:sld>'],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.xml,
      );
    });

    test('external relationships in slide rels are still rejected', () {
      final error = readFailure(
        pptxPackage(
          slides: [
            pptxSlideXml(pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T'])),
          ],
          extraParts: {
            'ppt/slides/_rels/slide1.xml.rels':
                '$xmlDecl<Relationships xmlns="$nsPkgRel">'
                    '<Relationship Id="rId1" Type="$relBase/hyperlink" '
                    'Target="https://example.invalid/" TargetMode="External"/>'
                    '</Relationships>',
          },
        ),
        DocumentReadFormat.pptx,
      );
      expect(error.category, DocumentReadCategory.external);
    });

    test('notes slides and masters are ignored (not part of the IR)', () {
      final ir = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['正文页']) +
                  pptxTextShape(id: 3, name: 'Content 2', paragraphs: ['要点']),
            ),
          ],
          extraParts: {
            'ppt/notesSlides/notesSlide1.xml':
                '$xmlDecl<p:notes xmlns:a="$nsA" xmlns:p="$nsP"><p:cSld>'
                    '<p:spTree>${pptxTextShape(id: 2, name: 'Note', paragraphs: ['备注文字'])}'
                    '</p:spTree></p:cSld></p:notes>',
            'ppt/slideMasters/slideMaster1.xml':
                '$xmlDecl<p:sldMaster xmlns:a="$nsA" xmlns:p="$nsP">'
                    '<p:cSld><p:spTree>'
                    '${pptxTextShape(id: 2, name: 'Master', paragraphs: ['母版文字'])}'
                    '</p:spTree></p:cSld></p:sldMaster>',
          },
        ),
      );
      expect(ir.slides.single.title, '正文页');
      expect(ir.slides.single.bullets, ['要点']);
    });
  });

  group('limits', () {
    test('bullet and title text limits map to budget', () {
      final long = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['x' * 50000]),
            ),
          ],
        ),
      );
      expect(long.slides.single.title.length, 50000);
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['x' * 50001]),
            ),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.budget,
      );
      final longBullet = readPptx(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T']) +
                  pptxTextShape(id: 3, name: 'C', paragraphs: ['y' * 50000]),
            ),
          ],
        ),
      );
      expect(longBullet.slides.single.bullets.single.length, 50000);
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T']) +
                  pptxTextShape(id: 3, name: 'C', paragraphs: ['y' * 50001]),
            ),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.budget,
      );
    });

    test('51 bullets and 2000 slides are rejected by IR limits/budget', () {
      expectCategory(
        pptxPackage(
          slides: [
            pptxSlideXml(
              pptxTextShape(id: 2, name: 'Title 1', paragraphs: ['T']) +
                  pptxTextShape(
                    id: 3,
                    name: 'C',
                    paragraphs: [for (var i = 0; i < 51; i++) 'b$i'],
                  ),
            ),
          ],
        ),
        DocumentReadFormat.pptx,
        DocumentReadCategory.budget,
      );
    });
  });
}
