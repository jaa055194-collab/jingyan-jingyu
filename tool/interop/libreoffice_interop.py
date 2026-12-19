# -*- coding: utf-8 -*-
"""R3/D1 (3/3) 互开证据：LibreOffice UNO 打开 / 核验 / 导出 PDF / 修改再保存 / 重开读回。

必须用 LibreOffice 自带的 python 运行（带 uno 模块），并连接一个已带 socket 监听启动的 soffice：

    <LO>/program/python.exe tool/interop/libreoffice_interop.py --mode open \
        --format writer --source <copy> --pdf <out.pdf> --json <out.json> --port 2002

模式：
  open     载入副本（可见窗口）、读回语义、导出 PDF，写 JSON；文档保持打开供驱动脚本截图。
  modify   找到已打开的文档，做一处真实修改，另存为 OOXML，再重新载入读回，写 JSON。
  terminate 结束 soffice。
本脚本只写 --json / --pdf / --modified 指定的新文件，不改样件。
"""
import argparse
import json
import os
import sys
import time

import uno
from com.sun.star.beans import PropertyValue


def prop(name, value):
    p = PropertyValue()
    p.Name = name
    p.Value = value
    return p


def to_url(path):
    return uno.systemPathToFileUrl(os.path.abspath(path))


def enum_name(value):
    for attr in ("value", "Name"):
        try:
            v = getattr(value, attr)
            if isinstance(v, str):
                return v
        except Exception:
            pass
    return str(value)


def connect(port, timeout=240):
    local = uno.getComponentContext()
    resolver = local.ServiceManager.createInstanceWithContext(
        "com.sun.star.bridge.UnoUrlResolver", local
    )
    url = "uno:socket,host=127.0.0.1,port=%d;urp;StarOffice.ComponentContext" % port
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            ctx = resolver.resolve(url)
            smgr = ctx.ServiceManager
            desktop = smgr.createInstanceWithContext("com.sun.star.frame.Desktop", ctx)
            return ctx, smgr, desktop
        except Exception as exc:  # soffice 尚未就绪
            last = exc
            time.sleep(1.5)
    raise RuntimeError("无法连接 soffice socket: %s" % last)


def product_version(ctx, smgr):
    try:
        provider = smgr.createInstanceWithContext(
            "com.sun.star.configuration.ConfigurationProvider", ctx
        )
        access = provider.createInstanceWithArguments(
            "com.sun.star.configuration.ConfigurationAccess",
            (prop("nodepath", "/org.openoffice.Setup/Product"),),
        )
        out = {}
        for key in ("ooSetupProductVersion", "ooSetupProductName", "ooSetupVersionAboutBox"):
            try:
                out[key] = access.getByName(key)
            except Exception:
                pass
        return out
    except Exception as exc:
        return {"error": str(exc)}


# ------------------------------------------------------------------ dumps ---
def dump_writer(doc):
    text = doc.getText()
    enum = text.createEnumeration()
    paragraphs = []
    while enum.hasMoreElements():
        para = enum.nextElement()
        if not para.supportsService("com.sun.star.text.Paragraph"):
            paragraphs.append(
                {
                    "kind": "non-paragraph",
                    "service": [s for s in ("com.sun.star.text.TextTable",) if para.supportsService(s)],
                }
            )
            continue
        string = para.getString()
        portions = []
        penum = para.createEnumeration()
        while penum.hasMoreElements():
            portion = penum.nextElement()
            try:
                ptype = enum_name(portion.getPropertyValue("TextPortionType"))
            except Exception:
                ptype = "unknown"
            portions.append({"type": ptype, "text": portion.getString()})
        item = {
            "kind": "paragraph",
            "style": para.getPropertyValue("ParaStyleName"),
            "text": string,
            "length": len(string),
            "lineBreakCount": string.count("\n"),
            "portions": portions,
        }
        for key in ("NumberingStyleName", "NumberingLevel", "ListId", "OutlineLevel"):
            try:
                item[key] = para.getPropertyValue(key)
            except Exception:
                item[key] = None
        paragraphs.append(item)
    return {
        "paragraphCount": len(paragraphs),
        "paragraphs": paragraphs,
    }


def cell_address(col, row):
    name = ""
    c = col + 1
    while c > 0:
        c, rem = divmod(c - 1, 26)
        name = chr(ord("A") + rem) + name
    return "%s%d" % (name, row + 1)


def dump_calc(doc):
    sheets = doc.getSheets()
    names = list(sheets.getElementNames())
    out = []
    for name in names:
        sheet = sheets.getByName(name)
        cursor = sheet.createCursor()
        cursor.gotoStartOfUsedArea(False)
        cursor.gotoEndOfUsedArea(True)
        ra = cursor.getRangeAddress()
        cells = []
        for row in range(ra.StartRow, ra.EndRow + 1):
            for col in range(ra.StartColumn, ra.EndColumn + 1):
                cell = sheet.getCellByPosition(col, row)
                cells.append(
                    {
                        "address": cell_address(col, row),
                        "string": cell.getString(),
                        "value": cell.getValue(),
                        "formula": cell.getFormula(),
                        "type": enum_name(cell.getType()),
                    }
                )
        out.append(
            {
                "name": name,
                "usedRange": "%s:%s"
                % (cell_address(ra.StartColumn, ra.StartRow), cell_address(ra.EndColumn, ra.EndRow)),
                "cells": cells,
            }
        )
    return {"sheetCount": len(names), "sheets": out}


def dump_impress(doc):
    pages = doc.getDrawPages()
    slides = []
    for i in range(pages.getCount()):
        page = pages.getByIndex(i)
        shapes = []
        for j in range(page.getCount()):
            shape = page.getByIndex(j)
            text = ""
            try:
                if shape.supportsService("com.sun.star.drawing.Text"):
                    text = shape.getString()
            except Exception:
                text = ""
            shapes.append(
                {
                    "index": j,
                    "name": getattr(shape, "Name", ""),
                    "text": text,
                }
            )
        slides.append({"index": i, "shapeCount": page.getCount(), "shapes": shapes})
    return {
        "slideCount": pages.getCount(),
        "pageWidth": doc.getDrawPages().getByIndex(0).Width if pages.getCount() else None,
        "pageHeight": doc.getDrawPages().getByIndex(0).Height if pages.getCount() else None,
        "slides": slides,
    }


DUMPERS = {"writer": dump_writer, "calc": dump_calc, "impress": dump_impress}

PDF_FILTER = {
    "writer": "writer_pdf_Export",
    "calc": "calc_pdf_Export",
    "impress": "impress_pdf_Export",
}

OOXML_FILTER = {
    "writer": "MS Word 2007 XML",
    "calc": "Calc MS Excel 2007 XML",
    "impress": "Impress MS PowerPoint 2007 XML",
}


def find_component(desktop, url):
    comps = desktop.getComponents().createEnumeration()
    while comps.hasMoreElements():
        comp = comps.nextElement()
        try:
            if comp.getURL() == url:
                return comp
        except Exception:
            continue
    return None


def load(desktop, path):
    return desktop.loadComponentFromURL(
        to_url(path), "_blank", 0, (prop("Hidden", False), prop("ReadOnly", False))
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=["open", "modify", "terminate"])
    ap.add_argument("--format", choices=["writer", "calc", "impress"])
    ap.add_argument("--source")
    ap.add_argument("--pdf")
    ap.add_argument("--modified")
    ap.add_argument("--json")
    ap.add_argument("--port", type=int, default=2002)
    ap.add_argument("--append-text", default="【LibreOffice 互开修改】本段由 LibreOffice Writer 追加，用于验证修改再保存。")
    ap.add_argument("--title-text", default="鲸言鲸语 R3 D1 文档引擎样件（LibreOffice 互开修改）")
    args = ap.parse_args()

    ctx, smgr, desktop = connect(args.port)

    if args.mode == "terminate":
        try:
            desktop.terminate()
        except Exception as exc:
            print("terminate error: %s" % exc)
        return

    if args.mode == "open":
        doc = load(desktop, args.source)
        data = {
            "mode": "open",
            "format": args.format,
            "source": args.source,
            "url": doc.getURL(),
            "product": product_version(ctx, smgr),
            "dump": DUMPERS[args.format](doc),
        }
        if args.pdf:
            try:
                doc.storeToURL(
                    to_url(args.pdf),
                    (prop("FilterName", PDF_FILTER[args.format]), prop("Overwrite", True)),
                )
                data["pdf"] = {
                    "file": args.pdf,
                    "bytes": os.path.getsize(args.pdf),
                    "filter": PDF_FILTER[args.format],
                    "method": "UNO storeToURL(FilterName=%s)" % PDF_FILTER[args.format],
                    "ok": True,
                }
            except Exception as exc:
                data["pdf"] = {
                    "file": args.pdf,
                    "filter": PDF_FILTER[args.format],
                    "method": "UNO storeToURL(FilterName=%s)" % PDF_FILTER[args.format],
                    "ok": False,
                    "error": "%s: %s" % (type(exc).__name__, exc),
                }
        data["keptOpen"] = True
        write_json(args.json, data)
        return

    # ---- modify
    url = to_url(args.source)
    doc = find_component(desktop, url)
    if doc is None:
        doc = load(desktop, args.source)
    before = DUMPERS[args.format](doc)
    changes = []
    if args.format == "writer":
        text = doc.getText()
        cursor = text.createTextCursor()
        cursor.gotoEnd(False)
        from com.sun.star.text.ControlCharacter import PARAGRAPH_BREAK

        text.insertControlCharacter(cursor, PARAGRAPH_BREAK, False)
        text.insertString(cursor, args.append_text, False)
        changes.append({"op": "append paragraph", "text": args.append_text})
    elif args.format == "calc":
        sheets = doc.getSheets()
        detail = sheets.getByName("明细")
        report = sheets.getByName("周报")
        b2 = detail.getCellByPosition(1, 1)
        d2 = detail.getCellByPosition(3, 1)
        b2_before, d2_before = b2.getValue(), d2.getValue()
        b2.setValue(4)
        doc.calculateAll()
        changes.append(
            {
                "op": "set value",
                "sheet": "明细",
                "address": "B2",
                "before": b2_before,
                "after": b2.getValue(),
                "dependent": "D2=B2*C2",
                "dependentBefore": d2_before,
                "dependentAfter": d2.getValue(),
            }
        )
        c2 = report.getCellByPosition(2, 1)
        c5 = report.getCellByPosition(2, 4)
        c2_before, c5_before = c2.getValue(), c5.getValue()
        c2.setValue(0.9)
        doc.calculateAll()
        changes.append(
            {
                "op": "set value",
                "sheet": "周报",
                "address": "C2",
                "before": c2_before,
                "after": c2.getValue(),
                "dependent": "C5=SUM(C2:C4)",
                "dependentBefore": c5_before,
                "dependentAfter": c5.getValue(),
            }
        )
    else:
        page = doc.getDrawPages().getByIndex(0)
        target = None
        for j in range(page.getCount()):
            shape = page.getByIndex(j)
            if str(getattr(shape, "Name", "")).startswith("Title"):
                target = shape
                break
        if target is None:
            target = page.getByIndex(0)
        before_text = target.getString()
        target.setString(args.title_text)
        changes.append(
            {
                "op": "set title text",
                "shape": getattr(target, "Name", ""),
                "before": before_text,
                "after": args.title_text,
            }
        )

    save_error = None
    try:
        doc.storeToURL(
            to_url(args.modified),
            (prop("FilterName", OOXML_FILTER[args.format]), prop("Overwrite", True)),
        )
    except Exception as exc:
        save_error = "%s: %s" % (type(exc).__name__, exc)
    after_dump = DUMPERS[args.format](doc)
    try:
        doc.close(False)
    except Exception:
        try:
            doc.dispose()
        except Exception:
            pass

    reopen_dump = None
    reopen_url = None
    if save_error is None and os.path.exists(args.modified):
        reopened = load(desktop, args.modified)
        reopen_dump = DUMPERS[args.format](reopened)
        reopen_url = reopened.getURL()
        try:
            reopened.close(False)
        except Exception:
            pass

    data = {
        "mode": "modify",
        "format": args.format,
        "source": args.source,
        "modified": args.modified,
        "modifiedBytes": os.path.getsize(args.modified) if os.path.exists(args.modified) else None,
        "filter": OOXML_FILTER[args.format],
        "saveError": save_error,
        "changes": changes,
        "before": before,
        "afterInMemory": after_dump,
        "reopen": {"url": reopen_url, "dump": reopen_dump},
        "product": product_version(ctx, smgr),
    }
    write_json(args.json, data)


def write_json(path, data):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)


def _safe_main():
    """把未捕获异常写进 --json，便于驱动如实记录失败原因而不是让整个驱动中止。"""
    try:
        main()
    except SystemExit:
        raise
    except Exception:
        import traceback

        err = traceback.format_exc()
        json_path = None
        argv = sys.argv
        for i, arg in enumerate(argv):
            if arg == "--json" and i + 1 < len(argv):
                json_path = argv[i + 1]
        if json_path:
            try:
                write_json(json_path, {"error": err, "argv": argv})
            except Exception:
                pass
        sys.stderr.write(err + "\n")
        sys.exit(2)


if __name__ == "__main__":
    _safe_main()
