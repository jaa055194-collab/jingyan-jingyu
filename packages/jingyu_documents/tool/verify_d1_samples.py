#!/usr/bin/env python3
"""Independent D1 sample verification.

Reads the D1 five-format samples with independent Python readers, verifies the
manifest SHA-256 digests, checks package safety (no macros, no external
relationships, safe ZIP/XML), performs a modify+resave round trip for the three
Office formats in a temporary directory, and writes interop-report.json.

Usage:
  python -X utf8 tool/verify_d1_samples.py [--evidence-dir PATH] [--output PATH]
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
DEFAULT_EVIDENCE = ROOT / "apps/client_flutter/evidence/r3/batch1/D1"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def package_safety(path: Path) -> dict:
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
        external_rels = []
        macro_parts = [
            n for n in names if "vbaProject" in n or n.lower().endswith(".bin")
        ]
        for name in names:
            data = archive.read(name)
            if name.endswith((".xml", ".rels")):
                try:
                    tree = etree.fromstring(data)
                except etree.XMLSyntaxError:
                    xml_bad.append(name)
                    continue
                if name.endswith(".rels"):
                    for rel in tree:
                        if rel.get("TargetMode") == "External":
                            external_rels.append(
                                {"part": name, "target": rel.get("Target")}
                            )
        return {
            "crcError": bad,
            "entries": len(names),
            "duplicates": duplicates,
            "unsafeNames": unsafe,
            "xmlErrors": xml_bad,
            "macroParts": macro_parts,
            "externalRelationships": external_rels,
            "passed": not any(
                [bad, duplicates, unsafe, xml_bad, macro_parts, external_rels]
            ),
        }


def check_docx(path: Path, tmp: Path) -> dict:
    doc = Document(path)
    paragraphs = doc.paragraphs
    texts = [p.text for p in paragraphs]
    title = texts[0]
    styles = sorted({p.style.name for p in paragraphs})
    with zipfile.ZipFile(path) as archive:
        document_xml = archive.read("word/document.xml").decode("utf-8")
        has_numbering = "<w:numPr>" in document_xml
        br_count = document_xml.count("<w:br/>")
    multiline = next(p for p in paragraphs if p.text.startswith("第一行：段内换行"))
    # python-docx renders <w:br/> as a newline in paragraph.text.
    multiline_ok = "\n第二行：中文长段落" in multiline.text
    long_paragraph = max(paragraphs, key=lambda p: len(p.text))
    modified = tmp / "docx-modified.docx"
    doc.add_paragraph("互开修改：在 python-docx 中追加一段。")
    doc.save(modified)
    reopened = Document(modified)
    appended = reopened.paragraphs[-1].text == "互开修改：在 python-docx 中追加一段。"
    kept_title = reopened.paragraphs[0].text == title
    kept_breaks = any(
        p.text.startswith("第一行：段内换行") and "\n第二行" in p.text
        for p in reopened.paragraphs
    )
    return {
        "title": title,
        "paragraphCount": len(paragraphs),
        "styles": styles,
        "realNumbering": has_numbering,
        "lineBreakElements": br_count,
        "multilineReadBack": multiline_ok,
        "longParagraphCodeUnits": len(long_paragraph.text),
        "modifyResave": {
            "appended": appended,
            "titleKept": kept_title,
            "lineBreaksKept": kept_breaks,
        },
        "passed": all(
            [
                title.startswith("鲸言鲸语 R3 D1"),
                has_numbering,
                br_count >= 1,
                multiline_ok,
                len(long_paragraph.text) > 400,
                appended,
                kept_title,
                kept_breaks,
            ]
        ),
    }


def check_xlsx(path: Path, tmp: Path) -> dict:
    wb = load_workbook(path, data_only=False)
    names = wb.sheetnames
    weekly = wb["周报"]
    detail = wb["明细"]
    notes = wb["只读说明"]
    values = {
        "leadingZero": weekly["D2"].value,
        "equalsText": weekly["D3"].value,
        "signText": weekly["D4"].value,
        "sumFormula": weekly["C5"].value,
        "detailFormula": detail["D2"].value,
        "noteEquals": notes["A3"].value,
    }
    types = {
        "leadingZero": weekly["D2"].data_type,
        "equalsText": weekly["D3"].data_type,
        "signText": weekly["D4"].data_type,
        "sumFormula": weekly["C5"].data_type,
        "progressNumber": weekly["C2"].data_type,
    }
    with zipfile.ZipFile(path) as archive:
        sheet_xml = archive.read("xl/worksheets/sheet1.xml").decode("utf-8")
        has_formula = "<f>SUM(C2:C4)</f>" in sheet_xml
        no_cached_value = "<f>SUM(C2:C4)</f><v>" not in sheet_xml
    weekly["D2"] = "001-改"
    modified = tmp / "xlsx-modified.xlsx"
    wb.save(modified)
    reopened = load_workbook(modified, data_only=False)
    round_trip = {
        "modifiedCell": reopened["周报"]["D2"].value == "001-改",
        "formulaKept": reopened["周报"]["C5"].value == "=SUM(C2:C4)",
        "equalsTextKept": reopened["周报"]["D3"].value == "=保持文本",
        "sheetsKept": reopened.sheetnames == names,
    }
    passed = all(
        [
            names == ["周报", "明细", "只读说明"],
            values["leadingZero"] == "001",
            values["equalsText"] == "=保持文本",
            values["signText"] == "+7 与 -9 与 @文本",
            values["sumFormula"] == "=SUM(C2:C4)",
            values["detailFormula"] == "=B2*C2",
            values["noteEquals"] == "=1+1",
            types["leadingZero"] == "s",
            types["equalsText"] == "s",
            types["signText"] == "s",
            types["sumFormula"] == "f",
            types["progressNumber"] == "n",
            has_formula,
            no_cached_value,
            all(round_trip.values()),
        ]
    )
    return {
        "sheets": names,
        "values": values,
        "cellTypes": types,
        "formulaWithoutCachedValue": no_cached_value,
        "modifyResave": round_trip,
        "passed": passed,
    }


def check_pptx(path: Path, tmp: Path) -> dict:
    prs = Presentation(path)
    slides = []
    for slide in prs.slides:
        texts = [shape.text for shape in slide.shapes if shape.has_text_frame]
        slides.append(texts)
    modified = tmp / "pptx-modified.pptx"
    first_text_shape = next(
        shape for shape in prs.slides[0].shapes if shape.has_text_frame
    )
    original_first = first_text_shape.text
    first_text_shape.text_frame.paragraphs[0].text = original_first + "（已修改）"
    prs.save(modified)
    reopened = Presentation(modified)
    round_trip = {
        "slideCount": len(reopened.slides) == 4,
        "modifiedTitle": reopened.slides[0].shapes[0].text.endswith("（已修改）"),
        "secondSlideKept": "预算与安全边界"
        in [s.text for s in reopened.slides[1].shapes if s.has_text_frame],
    }
    passed = (
        len(slides) == 4
        and all(len(texts) >= 2 for texts in slides)
        and "鲸言鲸语 R3 D1 文档引擎样件" in slides[0][0]
        and any("预算与安全边界" in t for t in slides[1])
        and all(round_trip.values())
    )
    return {
        "slideCount": len(slides),
        "titles": [texts[0] for texts in slides],
        "bulletsPerSlide": [len(texts) - 1 for texts in slides],
        "modifyResave": round_trip,
        "passed": passed,
    }


class RestrictedHtmlCheck(html.parser.HTMLParser):
    FORBIDDEN = {"script", "iframe", "object", "embed", "link", "img", "form", "base"}

    def __init__(self) -> None:
        super().__init__()
        self.forbidden: list[str] = []
        self.headings: list[str] = []
        self._capture: str | None = None
        self._text: list[str] = []

    def handle_starttag(self, tag, attrs):
        if tag in self.FORBIDDEN:
            self.forbidden.append(tag)
        if tag in ("h1", "h2"):
            self._capture = tag
            self._text = []

    def handle_endtag(self, tag):
        if self._capture == tag:
            self.headings.append("".join(self._text))
            self._capture = None

    def handle_data(self, data):
        if self._capture:
            self._text.append(data)


def check_html(path: Path) -> dict:
    text = path.read_text(encoding="utf-8")
    parser = RestrictedHtmlCheck()
    parser.feed(text)
    csp_ok = "default-src 'none'" in text and "script-src" not in text
    escaped = "&lt;script&gt;alert(1)&lt;/script&gt;" in text
    raw_script = "<script>alert(1)</script>" in text
    newline_kept = "第一行：总量预算已接入生成路径。\n第二行：" in text
    return {
        "headings": parser.headings,
        "forbiddenTags": parser.forbidden,
        "csp": csp_ok,
        "scriptEscaped": escaped and not raw_script,
        "newlinePreserved": newline_kept,
        "passed": all(
            [
                not parser.forbidden,
                csp_ok,
                escaped,
                not raw_script,
                newline_kept,
                "本周进展" in parser.headings,
                "下周计划" in parser.headings,
            ]
        ),
    }


def check_markdown(path: Path, source: Path) -> dict:
    generated = path.read_bytes()
    expected = json.loads(source.read_text(encoding="utf-8"))["text"].encode("utf-8")
    return {
        "bytes": len(generated),
        "verbatim": generated == expected,
        "passed": generated == expected,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence-dir", default=str(DEFAULT_EVIDENCE))
    parser.add_argument("--output", default=None)
    args = parser.parse_args()
    evidence = Path(args.evidence_dir)
    manifest = json.loads((evidence / "manifest.json").read_text(encoding="utf-8"))

    digests = {}
    for entry in manifest["samples"]:
        actual = sha256_file(evidence / entry["file"])
        digests[entry["format"]] = {
            "expected": entry["sha256"],
            "actual": actual,
            "match": actual == entry["sha256"],
            "bytes": entry["bytes"],
        }

    checks = {}
    with tempfile.TemporaryDirectory(prefix="jingyu-d1-") as tmp_name:
        tmp = Path(tmp_name)
        checks["docx"] = check_docx(evidence / "samples/sample.docx", tmp)
        checks["xlsx"] = check_xlsx(evidence / "samples/sample.xlsx", tmp)
        checks["pptx"] = check_pptx(evidence / "samples/sample.pptx", tmp)
        for fmt in ("docx", "xlsx", "pptx"):
            checks[fmt]["packageSafety"] = package_safety(
                evidence / f"samples/sample.{fmt}"
            )
            checks[fmt]["passed"] = (
                checks[fmt]["passed"] and checks[fmt]["packageSafety"]["passed"]
            )
    checks["html"] = check_html(evidence / "samples/sample.html")
    checks["markdown"] = check_markdown(
        evidence / "samples/sample.md", evidence / "inputs/markdown.json"
    )

    all_passed = all(d["match"] for d in digests.values()) and all(
        c["passed"] for c in checks.values()
    )
    report = {
        "unit": "R3/D1",
        "scope": "Independent Python read-back, package safety and "
        "modify+resave round trip. Real Microsoft Office / LibreOffice "
        "interop is recorded separately.",
        "readers": {
            "python": sys.version.split()[0],
            "python-docx": docx_version,
            "openpyxl": openpyxl_version,
            "python-pptx": pptx_version,
            "lxml": etree.__version__,
        },
        "digests": digests,
        "checks": checks,
        "allPassed": all_passed,
    }
    output = Path(args.output) if args.output else evidence / "interop-report.json"
    output.write_text(
        json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(f"allPassed={all_passed} -> {output}")
    for fmt, check in checks.items():
        print(f"{fmt}: passed={check['passed']}")
    return 0 if all_passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
