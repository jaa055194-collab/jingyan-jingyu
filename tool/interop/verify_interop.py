# -*- coding: utf-8 -*-
"""R3/D1 (3/3) 互开证据：独立读者（python-docx / openpyxl / python-pptx）校验 Office 与 LibreOffice
修改再保存后的文件，并生成 office/interop-report.json 与 libreoffice/interop-report.json。

    python -X utf8 tool/interop/verify_interop.py --suite office
    python -X utf8 tool/interop/verify_interop.py --suite libreoffice

校验内容：
  - 期望语义来自 evidence/r3/batch1/D1/inputs/*.json（与生成器输入同源，独立于任何应用）。
  - 修改再保存后的文件必须：修改生效；未改内容、结构、公式、中文、换行仍在。
  - 样件本身 SHA-256 必须与 D1 interop-report.json 中记录的期望值一致（证明互开过程没有改动样件）。
本脚本只读样件与互开产物，只写对应 suite 的 interop-report.json。
"""
import argparse
import hashlib
import json
import os
import sys

from docx import Document
from docx.oxml.ns import qn
from openpyxl import load_workbook
from pptx import Presentation

import docx as docx_mod
import openpyxl as openpyxl_mod
import pptx as pptx_mod

STYLE_ALIASES = {
    "title": {"title", "标题"},
    "heading1": {"heading 1", "heading1", "标题 1", "标题1"},
    "body": {"normal", "正文"},
    "bullet": {"list paragraph", "listparagraph", "列表段落"},
}

WORD_APPEND = "【Word 互开修改】本段由 Microsoft Word 追加，用于验证修改再保存。"
LO_APPEND = "【LibreOffice 互开修改】本段由 LibreOffice Writer 追加，用于验证修改再保存。"
PPT_TITLE_WORD = "鲸言鲸语 R3 D1 文档引擎样件（PowerPoint 互开修改）"
PPT_TITLE_LO = "鲸言鲸语 R3 D1 文档引擎样件（LibreOffice 互开修改）"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def load_json(path):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def para_text(paragraph):
    """按 XML 顺序还原段落文本，<w:br/> 记为 \\n。"""
    out = []
    for run in paragraph.runs:
        for child in run._r:
            if child.tag == qn("w:t"):
                out.append(child.text or "")
            elif child.tag == qn("w:br"):
                out.append("\n")
            elif child.tag == qn("w:tab"):
                out.append("\t")
    return "".join(out)


def count_br(paragraph):
    # <w:br/> 位于 <w:r> 内部，必须按后代查找（findall 只查直接子元素会漏掉）
    return len(paragraph._p.findall(".//" + qn("w:br")))


def norm_style(name):
    return (name or "").strip().lower()


# ------------------------------------------------------------------- docx ---
def check_docx(path, inputs, appended_text, label):
    expected = [{"style": "title", "text": inputs["title"]}]
    for p in inputs["paragraphs"]:
        expected.append({"style": p["style"], "text": p["text"]})
    if appended_text:
        expected.append({"style": "body", "text": appended_text})

    doc = Document(path)
    actual = []
    for p in doc.paragraphs:
        actual.append(
            {
                "style": p.style.name if p.style is not None else None,
                "text": para_text(p),
                "brCount": count_br(p),
                "hasNumPr": p._p.pPr is not None and p._p.pPr.numPr is not None,
            }
        )

    checks = {
        "paragraphCountExpected": len(expected),
        "paragraphCountActual": len(actual),
        "paragraphCountMatch": len(expected) == len(actual),
        "textsMatch": True,
        "stylesMatch": True,
        "bulletsHaveNumbering": True,
        "lineBreakVisible": True,
        "mismatches": [],
    }
    for i, exp in enumerate(expected):
        if i >= len(actual):
            checks["textsMatch"] = False
            checks["mismatches"].append({"index": i, "reason": "missing paragraph"})
            continue
        act = actual[i]
        if act["text"] != exp["text"]:
            checks["textsMatch"] = False
            checks["mismatches"].append(
                {
                    "index": i,
                    "reason": "text differs",
                    "expected": exp["text"][:80],
                    "actual": act["text"][:80],
                }
            )
        aliases = STYLE_ALIASES.get(exp["style"], {exp["style"].lower()})
        if norm_style(act["style"]) not in aliases:
            checks["stylesMatch"] = False
            checks["mismatches"].append(
                {"index": i, "reason": "style differs", "expected": exp["style"], "actual": act["style"]}
            )
        if exp["style"] == "bullet" and not act["hasNumPr"]:
            checks["bulletsHaveNumbering"] = False
            checks["mismatches"].append({"index": i, "reason": "bullet lost numPr"})
        if "\n" in exp["text"] and act["brCount"] < exp["text"].count("\n"):
            checks["lineBreakVisible"] = False
            checks["mismatches"].append(
                {"index": i, "reason": "w:br missing", "expectedBr": exp["text"].count("\n"), "actualBr": act["brCount"]}
            )

    long_para = max((p["text"] for p in actual), key=len, default="")
    checks["longestParagraphLength"] = len(long_para)
    checks["stylesSeen"] = sorted({p["style"] for p in actual if p["style"]})
    checks["brElementsTotal"] = sum(p["brCount"] for p in actual)
    checks["numberingParagraphs"] = sum(1 for p in actual if p["hasNumPr"])
    if appended_text:
        checks["appendedText"] = appended_text
        checks["appendedPresent"] = any(p["text"] == appended_text for p in actual)
    checks["passed"] = (
        checks["paragraphCountMatch"]
        and checks["textsMatch"]
        and checks["stylesMatch"]
        and checks["bulletsHaveNumbering"]
        and checks["lineBreakVisible"]
        and checks.get("appendedPresent", True)
    )
    checks["file"] = path
    checks["label"] = label
    return checks


# ------------------------------------------------------------------- xlsx ---
def cell_ref(col, row):
    name = ""
    c = col + 1
    while c > 0:
        c, rem = divmod(c - 1, 26)
        name = chr(ord("A") + rem) + name
    return "%s%d" % (name, row + 1)


def check_xlsx(path, inputs, changes, label):
    wb = load_workbook(path, data_only=False)
    wb_val = load_workbook(path, data_only=True)
    expected_sheets = [s["name"] for s in inputs["sheets"]]
    checks = {
        "sheetNamesExpected": expected_sheets,
        "sheetNamesActual": list(wb.sheetnames),
        "sheetNamesMatch": list(wb.sheetnames) == expected_sheets,
        "cellsMatch": True,
        "textCellsPreserved": True,
        "formulasPreserved": True,
        "mismatches": [],
    }
    changed = {(c["sheet"], c["address"]): c for c in (changes or [])}

    for sheet in inputs["sheets"]:
        name = sheet["name"]
        if name not in wb.sheetnames:
            checks["cellsMatch"] = False
            checks["mismatches"].append({"sheet": name, "reason": "sheet missing"})
            continue
        ws = wb[name]
        ws_val = wb_val[name]
        for r, row in enumerate(sheet["rows"]):
            for c, value in enumerate(row):
                ref = cell_ref(c, r)
                cell = ws[ref]
                override = changed.get((name, ref))
                if isinstance(value, dict) and "formula" in value:
                    expect_formula = "=" + value["formula"]
                    actual_formula = cell.value if isinstance(cell.value, str) else None
                    ok = isinstance(actual_formula, str) and actual_formula.replace(" ", "").upper() == expect_formula.replace(" ", "").upper()
                    if not ok:
                        checks["formulasPreserved"] = False
                        checks["mismatches"].append(
                            {"sheet": name, "cell": ref, "reason": "formula differs", "expected": expect_formula, "actual": cell.value}
                        )
                    cached = ws_val[ref].value
                    if not isinstance(cached, (int, float)):
                        checks["mismatches"].append(
                            {"sheet": name, "cell": ref, "reason": "no cached value", "actual": cached}
                        )
                    continue
                expect = value
                if override is not None:
                    expect = override["after"]
                    if isinstance(expect, str):
                        try:
                            expect = float(expect)
                        except ValueError:
                            pass
                actual = cell.value
                if expect == "" and (actual is None or actual == ""):
                    ok = True  # 空单元格：样件与各应用写法不同（None / 空串）均视为空
                elif isinstance(expect, (int, float)) and not isinstance(expect, bool):
                    ok = isinstance(actual, (int, float)) and abs(float(actual) - float(expect)) < 1e-9
                else:
                    ok = actual == expect
                if not ok:
                    checks["cellsMatch"] = False
                    checks["mismatches"].append(
                        {"sheet": name, "cell": ref, "reason": "value differs", "expected": expect, "actual": actual}
                    )
                if isinstance(expect, str) and expect and not isinstance(actual, str):
                    checks["textCellsPreserved"] = False
                    checks["mismatches"].append(
                        {"sheet": name, "cell": ref, "reason": "text cell became non-string", "actual": actual}
                    )

    # 关键语义单元格
    key = {}
    for sheet_name, ref in (("周报", "D2"), ("周报", "D3"), ("周报", "D4"), ("只读说明", "A2"), ("只读说明", "A3")):
        if sheet_name in wb.sheetnames:
            cell = wb[sheet_name][ref]
            key["%s!%s" % (sheet_name, ref)] = {"value": cell.value, "dataType": cell.data_type}
    checks["keyCells"] = key
    formula_cells = {}
    for sheet_name, ref in (("周报", "C5"), ("明细", "D2"), ("明细", "D3"), ("明细", "D4")):
        if sheet_name in wb.sheetnames:
            formula_cells["%s!%s" % (sheet_name, ref)] = {
                "formula": wb[sheet_name][ref].value,
                "cached": wb_val[sheet_name][ref].value,
                "dataType": wb[sheet_name][ref].data_type,
            }
    checks["formulaCells"] = formula_cells

    if changes:
        checks["changesApplied"] = True
        for c in changes:
            ws = wb[c["sheet"]]
            actual = ws[c["address"]].value
            expect = c["after"]
            try:
                expect_num = float(expect)
            except (TypeError, ValueError):
                expect_num = None
            if expect_num is not None:
                if not (isinstance(actual, (int, float)) and abs(float(actual) - expect_num) < 1e-9):
                    checks["changesApplied"] = False
                    checks["mismatches"].append({"sheet": c["sheet"], "cell": c["address"], "reason": "change not applied", "actual": actual})
            elif actual != expect:
                checks["changesApplied"] = False
                checks["mismatches"].append({"sheet": c["sheet"], "cell": c["address"], "reason": "change not applied", "actual": actual})

    checks["passed"] = (
        checks["sheetNamesMatch"]
        and checks["cellsMatch"]
        and checks["textCellsPreserved"]
        and checks["formulasPreserved"]
        and checks.get("changesApplied", True)
    )
    checks["file"] = path
    checks["label"] = label
    return checks


# ------------------------------------------------------------------- pptx ---
def check_pptx(path, inputs, title_override, label):
    prs = Presentation(path)
    expected = inputs["slides"]
    checks = {
        "slideCountExpected": len(expected),
        "slideCountActual": len(prs.slides),
        "slideCountMatch": len(prs.slides) == len(expected),
        "titlesMatch": True,
        "bulletsPresent": True,
        "mismatches": [],
        "slides": [],
    }
    for i, exp in enumerate(expected):
        if i >= len(prs.slides):
            checks["titlesMatch"] = False
            checks["mismatches"].append({"index": i, "reason": "slide missing"})
            continue
        slide = prs.slides[i]
        texts = []
        for shape in slide.shapes:
            if shape.has_text_frame:
                texts.append(shape.text_frame.text)
        joined = "\n".join(texts)
        title = texts[0] if texts else ""
        expect_title = exp["title"]
        if i == 0 and title_override:
            expect_title = title_override
        if title != expect_title:
            checks["titlesMatch"] = False
            checks["mismatches"].append({"index": i, "reason": "title differs", "expected": expect_title, "actual": title})
        for bullet in exp["bullets"]:
            if bullet not in joined:
                checks["bulletsPresent"] = False
                checks["mismatches"].append({"index": i, "reason": "bullet missing", "bullet": bullet})
        checks["slides"].append({"index": i, "shapeTexts": texts})
    if title_override:
        checks["modifiedTitle"] = title_override
        checks["modifiedTitlePresent"] = (
            len(prs.slides) > 0
            and any(shape.has_text_frame and shape.text_frame.text == title_override for shape in prs.slides[0].shapes)
        )
    checks["passed"] = (
        checks["slideCountMatch"]
        and checks["titlesMatch"]
        and checks["bulletsPresent"]
        and checks.get("modifiedTitlePresent", True)
    )
    checks["file"] = path
    checks["label"] = label
    return checks


def read_evidence_meta(raw_path):
    if not os.path.exists(raw_path):
        return None
    try:
        return load_json(raw_path)
    except Exception as exc:  # pragma: no cover
        return {"error": str(exc)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", required=True, choices=["office", "libreoffice"])
    ap.add_argument("--repo-root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))
    args = ap.parse_args()

    evidence = os.path.join(args.repo_root, "apps", "client_flutter", "evidence", "r3", "batch1", "D1")
    samples = os.path.join(evidence, "samples")
    inputs = {
        "docx": load_json(os.path.join(evidence, "inputs", "docx.json")),
        "xlsx": load_json(os.path.join(evidence, "inputs", "xlsx.json")),
        "pptx": load_json(os.path.join(evidence, "inputs", "pptx.json")),
    }
    baseline = load_json(os.path.join(evidence, "interop-report.json"))
    expected_digests = {k: v["expected"] for k, v in baseline["digests"].items()}

    sample_files = {
        "docx": "sample.docx",
        "xlsx": "sample.xlsx",
        "pptx": "sample.pptx",
        "html": "sample.html",
        "markdown": "sample.md",
    }
    digest_checks = {}
    all_samples_ok = True
    for key, name in sample_files.items():
        path = os.path.join(samples, name)
        actual = sha256(path)
        ok = actual == expected_digests[key]
        digest_checks[key] = {"file": name, "expected": expected_digests[key], "actual": actual, "match": ok}
        all_samples_ok = all_samples_ok and ok

    if args.suite == "office":
        out_dir = os.path.join(evidence, "office")
        docx_path = os.path.join(out_dir, "word-mod.docx")
        xlsx_path = os.path.join(out_dir, "excel-mod.xlsx")
        pptx_path = os.path.join(out_dir, "powerpoint-mod.pptx")
        raw_path = os.path.join(out_dir, "office-raw.json")
        append_text = WORD_APPEND
        title_override = PPT_TITLE_WORD
        changes = [
            {"sheet": "明细", "address": "B2", "after": 4},
            {"sheet": "周报", "address": "C2", "after": 0.9},
        ]
    else:
        out_dir = os.path.join(evidence, "libreoffice")
        docx_path = os.path.join(out_dir, "writer-mod.docx")
        xlsx_path = os.path.join(out_dir, "calc-mod.xlsx")
        pptx_path = os.path.join(out_dir, "impress-mod.pptx")
        raw_path = os.path.join(out_dir, "libreoffice-raw.json")
        append_text = LO_APPEND
        title_override = PPT_TITLE_LO
        changes = [
            {"sheet": "明细", "address": "B2", "after": 4},
            {"sheet": "周报", "address": "C2", "after": 0.9},
        ]

    checks = {}
    for name, path in (("docx", docx_path), ("xlsx", xlsx_path), ("pptx", pptx_path)):
        if not os.path.exists(path):
            checks[name] = {"passed": False, "reason": "file missing", "file": path}
            continue
        if name == "docx":
            checks[name] = check_docx(path, inputs["docx"], append_text, "%s 修改再保存" % args.suite)
        elif name == "xlsx":
            checks[name] = check_xlsx(path, inputs["xlsx"], changes, "%s 修改再保存" % args.suite)
        else:
            checks[name] = check_pptx(path, inputs["pptx"], title_override, "%s 修改再保存" % args.suite)

    raw = read_evidence_meta(raw_path)
    report = {
        "unit": "R3/D1",
        "suite": args.suite,
        "scope": "独立读者校验 %s 修改再保存产物；语义期望来自 inputs/*.json。" % args.suite,
        "generatedBy": "python -X utf8 tool/interop/verify_interop.py --suite %s" % args.suite,
        "readers": {
            "python": sys.version.split()[0],
            "python-docx": docx_mod.__version__,
            "openpyxl": openpyxl_mod.__version__,
            "python-pptx": pptx_mod.__version__,
        },
        "samplesUnchanged": all_samples_ok,
        "sampleDigests": digest_checks,
        "checks": checks,
        "rawEvidence": os.path.relpath(raw_path, args.repo_root).replace("\\", "/") if raw else None,
    }
    if raw:
        report["app"] = _app_summary(raw, args.suite)
    report["allPassed"] = all_samples_ok and all(c.get("passed") for c in checks.values())

    out_path = os.path.join(out_dir, "interop-report.json")
    os.makedirs(out_dir, exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(report, fh, ensure_ascii=False, indent=2)
    print("wrote %s allPassed=%s" % (out_path, report["allPassed"]))


def _app_summary(raw, suite):
    out = {}
    if suite == "office":
        for key in ("word", "excel", "powerpoint"):
            section = raw.get(key) or {}
            app = section.get("app") or {}
            out[key] = {
                "name": app.get("name"),
                "version": app.get("version"),
                "build": app.get("build"),
                "exe": app.get("exe"),
            }
            probe = section.get("dialogProbe") or {}
            out[key]["repairDialogProbe"] = {
                "state": probe.get("state"),
                "blockedByModalDialog": probe.get("blockedByModalDialog"),
                "dialogCount": probe.get("dialogCount"),
                "openError": probe.get("openError"),
            }
    else:
        out["install"] = (raw.get("install") or {})
        for key, section in (raw.get("formats") or {}).items():
            out[key] = {
                "app": section.get("app"),
                "sofficeCommand": section.get("sofficeCommand"),
                "window": section.get("window"),
                "openWorkerExit": (section.get("openWorker") or {}).get("exitCode"),
                "modifyWorkerExit": (section.get("modifyWorker") or {}).get("exitCode"),
            }
        out["headlessConvert"] = raw.get("headlessConvert")
    return out


if __name__ == "__main__":
    main()
