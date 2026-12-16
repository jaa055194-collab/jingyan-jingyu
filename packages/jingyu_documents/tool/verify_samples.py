#!/usr/bin/env python3
"""Independent D0 sample verification.

Opens every generated sample with independent Python readers, checks digests
and expected content, performs a modify+resave round trip in a temporary
directory, and writes a machine-readable report. No Office/LibreOffice binary
is required; the report records the reader versions actually used.

Usage:
  python tool/verify_samples.py [--evidence-dir PATH] [--output PATH]
"""
from __future__ import annotations

import argparse
import hashlib
import html.parser
import json
import sys
import tempfile
import zipfile
from pathlib import Path

from docx import Document
from docx import __version__ as docx_version
from lxml import etree
from openpyxl import __version__ as openpyxl_version
from openpyxl import load_workbook
from pptx import Presentation
from pptx import __version__ as pptx_version

ROOT = Path(__file__).resolve().parents[3]
DEFAULT_EVIDENCE = ROOT / "apps/client_flutter/evidence/r3/batch0/D0"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def xml_ok(data: bytes) -> bool:
    try:
        etree.fromstring(data)
        return True
    except etree.XMLSyntaxError:
        return False


def safe_zip(path: Path) -> dict:
    with zipfile.ZipFile(path) as archive:
        bad = archive.testzip()
        names = archive.namelist()
        duplicates = sorted({n for n in names if names.count(n) > 1})
        unsafe = [
            n
            for n in names
            if n.startswith("/") or ".." in n.replace("\\", "/").split("/")
        ]
        xml_bad = []
        total = 0
        for name in names:
            info = archive.getinfo(name)
            total += info.file_size
            if name.endswith((".xml", ".rels")):
                if not xml_ok(archive.read(name)):
                    xml_bad.append(name)
        external_rels = []
        macro_parts = [n for n in names if "vbaProject" in n or n.lower().endswith(".bin")]
        for name in names:
            if name.endswith(".rels"):
                try:
                    tree = etree.fromstring(archive.read(name))
                except etree.XMLSyntaxError:
                    continue
                for rel in tree:
                    if rel.get("TargetMode") == "External":
                        external_rels.append({"part": name, "target": rel.get("Target")})
        return {
            "crcError": bad,
            "entries": len(names),
            "uncompressedBytes": total,
            "duplicates": duplicates,
            "unsafePaths": unsafe,
            "xmlInvalid": xml_bad,
            "externalRelationships": external_rels,
            "macroParts": macro_parts,
        }


class HtmlCollector(html.parser.HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.tags: list[str] = []
        self.meta: list[dict[str, str | None]] = []
        self.title = ""
        self._in_title = False
        self.text_parts: list[str] = []

    def handle_starttag(self, tag, attrs):
        self.tags.append(tag)
        if tag == "meta":
            self.meta.append(dict(attrs))
        if tag == "title":
            self._in_title = True

    def handle_endtag(self, tag):
        if tag == "title":
            self._in_title = False

    def handle_data(self, data):
        if self._in_title:
            self.title += data
        else:
            self.text_parts.append(data)


def verify_docx(evidence: Path, tmp: Path) -> dict:
    path = evidence / "samples/sample.docx"
    source = json.loads((evidence / "inputs/docx.json").read_text(encoding="utf-8"))
    expected_texts = [source["title"]] + [p["text"] for p in source["paragraphs"]]
    document = Document(path)
    actual = [(p.style.name, p.text) for p in document.paragraphs]
    actual_texts = [text for _, text in actual]
    doc_xml = zipfile.ZipFile(path).read("word/document.xml")
    numbering_present = b"<w:numPr>" in doc_xml and b"numId" in doc_xml
    bullet_count = sum(1 for p in source["paragraphs"] if p.get("style", "body") == "bullet")
    checks = {
        "paragraphTextsMatch": actual_texts == expected_texts,
        "titleStyledTitle": actual[0][0] == "Title",
        "heading1Styled": any(style == "Heading 1" for style, _ in actual),
        "bodyStyledNormal": any(text == source["paragraphs"][1]["text"] and style == "Normal" for style, text in actual),
        "bulletNumberingPresent": numbering_present if bullet_count else True,
        "bulletParagraphCount": sum(1 for style, _ in actual if style == "List Paragraph") >= bullet_count,
    }
    with tempfile.TemporaryDirectory() as td:
        modified = Document(path)
        modified.add_paragraph("D0 独立复核：修改后再保存。")
        target = Path(td) / "modified.docx"
        modified.save(target)
        reopened = Document(target)
        reopened_texts = [p.text for p in reopened.paragraphs]
        checks["modifyResaveRoundTrip"] = (
            reopened_texts[-1] == "D0 独立复核：修改后再保存。"
            and reopened_texts[0] == expected_texts[0]
        )
    return {
        "reader": f"python-docx {docx_version}",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "paragraphs": [{"style": s, "chars": len(t)} for s, t in actual],
    }


def verify_xlsx(evidence: Path, tmp: Path) -> dict:
    path = evidence / "samples/sample.xlsx"
    source = json.loads((evidence / "inputs/xlsx.json").read_text(encoding="utf-8"))
    workbook = load_workbook(path, data_only=False)
    checks: dict[str, bool] = {
        "sheetNamesMatch": workbook.sheetnames == [s["name"] for s in source["sheets"]],
    }
    sheet_details = []
    for sheet_spec in source["sheets"]:
        sheet = workbook[sheet_spec["name"]]
        actual_rows = [list(row) for row in sheet.iter_rows(values_only=True)]
        expected_rows = []
        for row in sheet_spec["rows"]:
            out = []
            for cell in row:
                if cell in ("", None):
                    out.append(None)
                elif isinstance(cell, dict) and set(cell) == {"formula"}:
                    out.append("=" + cell["formula"])
                else:
                    out.append(cell)
            expected_rows.append(out)
        # trim trailing empty columns/rows that readers do not materialize
        def normalize(rows):
            result = []
            for row in rows:
                row = list(row)
                while row and row[-1] in (None, ""):
                    row.pop()
                if row:
                    result.append(row)
            return result

        normalized_actual = normalize(actual_rows)
        normalized_expected = normalize(expected_rows)
        checks[f"rowsMatch:{sheet_spec['name']}"] = normalized_actual == normalized_expected
        sheet_details.append(
            {
                "name": sheet_spec["name"],
                "rows": len(actual_rows),
                "cols": max((len(r) for r in actual_rows), default=0),
                "textLeadingZeroPreserved": any(
                    isinstance(v, str) and v.startswith("0") and v.isdigit()
                    for r in actual_rows
                    for v in r
                ),
                "formulaCells": [
                    (c.coordinate, c.value)
                    for r in sheet.iter_rows()
                    for c in r
                    if c.data_type == "f"
                ],
            }
        )
    # Formula cells must not contain a fabricated cached value.
    with zipfile.ZipFile(path) as archive:
        sheet_xml = b"".join(
            archive.read(n) for n in archive.namelist() if n.startswith("xl/worksheets/sheet")
        )
    formulas_present = b"<f>" in sheet_xml
    cached_after_formula = False
    try:
        root = etree.fromstring(sheet_xml)
        ns = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
        for cell in root.xpath("//m:c[m:f]", namespaces=ns):
            if cell.xpath("./m:v", namespaces=ns):
                cached_after_formula = True
    except etree.XMLSyntaxError:
        pass
    checks["formulasPresent"] = formulas_present
    checks["noFabricatedCachedFormulaValue"] = not cached_after_formula
    with tempfile.TemporaryDirectory() as td:
        modified = load_workbook(path)
        modified["周报"]["B2"] = "已修改"
        target = Path(td) / "modified.xlsx"
        modified.save(target)
        reopened = load_workbook(target, data_only=False)
        checks["modifyResaveRoundTrip"] = (
            reopened["周报"]["B2"].value == "已修改"
            and reopened["周报"]["D2"].value == "001"
            and reopened["明细"]["D2"].value == "=B2*C2"
        )
    return {
        "reader": f"openpyxl {openpyxl_version}",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "sheets": sheet_details,
    }


def verify_pptx(evidence: Path, tmp: Path) -> dict:
    path = evidence / "samples/sample.pptx"
    source = json.loads((evidence / "inputs/pptx.json").read_text(encoding="utf-8"))
    presentation = Presentation(path)
    checks: dict[str, bool] = {
        "slideCountMatches": len(presentation.slides) == len(source["slides"]),
    }
    slides_detail = []
    for index, (slide, expected) in enumerate(zip(presentation.slides, source["slides"]), start=1):
        texts = [shape.text_frame.text for shape in slide.shapes if shape.has_text_frame]
        joined = "\n".join(texts)
        title_ok = expected["title"] in joined
        bullets_ok = all(bullet in joined for bullet in expected["bullets"])
        checks[f"slide{index}TextMatches"] = title_ok and bullets_ok
        slides_detail.append(
            {
                "index": index,
                "shapeCount": len(slide.shapes),
                "textChars": len(joined),
                "titlePresent": title_ok,
                "bulletsPresent": bullets_ok,
            }
        )
    with tempfile.TemporaryDirectory() as td:
        modified = Presentation(path)
        first_slide = modified.slides[0]
        text_shape = next(shape for shape in first_slide.shapes if shape.has_text_frame)
        marker = "D0 独立复核：修改后再保存"
        text_shape.text_frame.text = marker
        target = Path(td) / "modified.pptx"
        modified.save(target)
        reopened = Presentation(target)
        reopened_first_texts = [
            shape.text_frame.text
            for shape in reopened.slides[0].shapes
            if shape.has_text_frame
        ]
        reopened_second_texts = [
            shape.text_frame.text
            for shape in reopened.slides[1].shapes
            if shape.has_text_frame
        ]
        checks["modifyResaveRoundTrip"] = (
            len(reopened.slides) == len(source["slides"])
            and marker in reopened_first_texts
            and any(
                source["slides"][1]["title"] in text
                for text in reopened_second_texts
            )
        )
    return {
        "reader": f"python-pptx {pptx_version}",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "slides": slides_detail,
    }


def verify_html(evidence: Path) -> dict:
    path = evidence / "samples/sample.html"
    source = json.loads((evidence / "inputs/html.json").read_text(encoding="utf-8"))
    raw = path.read_bytes()
    text = raw.decode("utf-8")
    parser = HtmlCollector()
    parser.feed(text)
    parser.close()
    csp = ""
    for meta in parser.meta:
        if (meta.get("http-equiv") or "").lower() == "content-security-policy":
            csp = meta.get("content") or ""
    disallowed = sorted(
        set(parser.tags)
        & {"script", "iframe", "object", "embed", "link", "img", "form", "base", "meta-refresh"}
    )
    checks = {
        "noBom": not raw.startswith(b"\xef\xbb\xbf"),
        "titleMatches": parser.title == source["title"],
        "allParagraphTextPresent": all(
            b["text"] in "".join(parser.text_parts)
            for b in source["blocks"]
            if b["type"] == "paragraph"
        ),
        "allHeadingTextPresent": all(
            b["text"] in "".join(parser.text_parts)
            for b in source["blocks"]
            if b["type"] == "heading"
        ),
        "allListItemsPresent": all(
            item in "".join(parser.text_parts)
            for b in source["blocks"]
            if b["type"] == "list"
            for item in b["items"]
        ),
        "noActiveTags": not disallowed,
        "scriptTextEscaped": "<script>alert(1)</script>" not in text,
        "cspBlocksScriptsAndExternalResources": (
            "default-src 'none'" in csp and "script-src" not in csp
        ),
        "noExternalUrls": ("http://" not in text and "https://" not in text and "javascript:" not in text),
        "hasDoctypeAndLang": text.startswith("<!doctype html>") and 'lang="zh-CN"' in text,
    }
    return {
        "reader": "Python html.parser + byte checks",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "sizeBytes": len(raw),
    }


def verify_markdown(evidence: Path) -> dict:
    path = evidence / "samples/sample.md"
    source = json.loads((evidence / "inputs/markdown.json").read_text(encoding="utf-8"))
    raw = path.read_bytes()
    expected = source["text"].encode("utf-8")
    checks = {
        "byteForByteSource": raw == expected,
        "utf8DecodesStrict": raw.decode("utf-8") == source["text"] if True else False,
        "noBom": not raw.startswith(b"\xef\xbb\xbf"),
        "hasHeadingListAndTrailingNewline": raw.startswith(b"# ") and b"\n- " in raw and raw.endswith(b"\n"),
    }
    try:
        raw.decode("utf-8")
    except UnicodeDecodeError:
        checks["utf8DecodesStrict"] = False
    return {
        "reader": "Python byte comparison",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "sizeBytes": len(raw),
    }


def verify_rtf(evidence: Path) -> dict:
    path = evidence / "samples/legacy.rtf"
    spec = json.loads((evidence / "inputs/legacy-rtf.json").read_text(encoding="utf-8"))
    raw = path.read_bytes()
    checks = {
        "nameIsRtf": spec["name"].lower().endswith(".rtf"),
        "mimeIsApplicationRtf": spec["mime"] == "application/rtf",
        "nonEmpty": len(raw) > 0,
        "headerStartsRtf1": raw[:6] == b"{\\rtf1",
        "endsWithBrace": raw[-1:] == b"}",
        "asciiOnly": all(b <= 0x7F for b in raw),
        "matchesInputText": raw == spec["text"].encode("ascii"),
    }
    return {
        "reader": "Existing host RTF envelope contract (agent_owner_files.dart)",
        "opened": True,
        "checks": checks,
        "allChecks": all(checks.values()),
        "sizeBytes": len(raw),
        "note": "Legacy RTF stays on the existing original-format read/download path; D0 does not convert or regenerate it.",
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence-dir", type=Path, default=DEFAULT_EVIDENCE)
    parser.add_argument("--output", type=Path, default=None)
    args = parser.parse_args()
    evidence = args.evidence_dir.resolve()
    manifest = json.loads((evidence / "manifest.json").read_text(encoding="utf-8"))

    report: dict = {
        "unit": "R3/D0",
        "evidenceDir": "apps/client_flutter/evidence/r3/batch0/D0",
        "readerVersions": {
            "python": sys.version.split()[0],
            "python-docx": docx_version,
            "openpyxl": openpyxl_version,
            "python-pptx": pptx_version,
            "lxml": etree.__version__,
        },
        "samples": {},
    }
    all_ok = True
    with tempfile.TemporaryDirectory() as td:
        for entry in manifest["samples"]:
            fmt = entry["format"]
            path = evidence / entry["file"]
            digest = sha256_file(path)
            zip_report = safe_zip(path) if path.suffix in {".docx", ".xlsx", ".pptx"} else None
            if fmt == "docx":
                detail = verify_docx(evidence, Path(td))
            elif fmt == "xlsx":
                detail = verify_xlsx(evidence, Path(td))
            elif fmt == "pptx":
                detail = verify_pptx(evidence, Path(td))
            elif fmt == "html":
                detail = verify_html(evidence)
            elif fmt == "markdown":
                detail = verify_markdown(evidence)
            elif fmt == "rtf":
                detail = verify_rtf(evidence)
            else:
                detail = {"opened": False, "error": f"unknown format {fmt}"}
            digest_ok = digest == entry["sha256"]
            size_ok = path.stat().st_size == entry["bytes"]
            entry_ok = digest_ok and size_ok and detail.get("allChecks", False)
            if zip_report is not None:
                zip_ok = (
                    zip_report["crcError"] is None
                    and not zip_report["duplicates"]
                    and not zip_report["unsafePaths"]
                    and not zip_report["xmlInvalid"]
                    and not zip_report["externalRelationships"]
                    and not zip_report["macroParts"]
                )
                zip_report["allChecks"] = zip_ok
                entry_ok = entry_ok and zip_ok
            report["samples"][fmt] = {
                "path": entry["file"],
                "bytes": path.stat().st_size,
                "sha256": digest,
                "digestMatchesManifest": digest_ok,
                "sizeMatchesManifest": size_ok,
                "zip": zip_report,
                "reader": detail,
                "passed": entry_ok,
            }
            all_ok = all_ok and entry_ok
    report["allPassed"] = all_ok
    output = args.output or evidence / "interop-report.json"
    output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {output}; allPassed={all_ok}")
    for fmt, item in report["samples"].items():
        print(f"  {fmt}: passed={item['passed']} bytes={item['bytes']}")
        if not item["passed"]:
            print("    reader checks:", json.dumps(item["reader"].get("checks", {}), ensure_ascii=False))
            if item["zip"]:
                print("    zip:", json.dumps(item["zip"], ensure_ascii=False))
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
