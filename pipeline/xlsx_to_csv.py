#!/usr/bin/env python3
"""Convert Census's state-geocodes spreadsheet to the CSV the loader reads.

Census publishes this table only as .xlsx. Everything else in the raw
zone is mirrored byte-for-byte; this one file has to be transformed
before `rebuild.sh` can read it, so the conversion lives here, in the
pipeline, rather than being a manual step someone has to remember.

stdlib only, deliberately. An .xlsx is a zip of XML and this sheet has
68 rows of plain text with no formulas, dates, or styling that matters
-- adding openpyxl to the image to read it would be more dependency
than the problem deserves.

The header row is FOUND, not assumed. Census prefixes the sheet with a
title, a source line and an "Internet Release Date" that moves with each
vintage, so a hardcoded skip count would break on the next publication.
"""

from __future__ import annotations

import csv
import re
import sys
import zipfile

HEADER_FIRST_CELL = "Region"


def _column(ref: str) -> int:
    """'A' -> 0, 'B' -> 1, ... 'AA' -> 26."""
    n = 0
    for ch in ref:
        n = n * 26 + (ord(ch) - ord("A") + 1)
    return n - 1


def rows(path: str) -> list[list[str]]:
    with zipfile.ZipFile(path) as z:
        shared: list[str] = []
        if "xl/sharedStrings.xml" in z.namelist():
            raw = z.read("xl/sharedStrings.xml").decode("utf-8")
            # Join the <t> runs inside each <si>: rich text splits one
            # string across several, and concatenating is what every
            # reader does.
            shared = ["".join(re.findall(r"<t[^>]*>([^<]*)</t>", si))
                      for si in re.findall(r"<si>(.*?)</si>", raw, re.S)]

        sheet = z.read("xl/worksheets/sheet1.xml").decode("utf-8")

    out = []
    for row_xml in re.findall(r"<row[^>]*>(.*?)</row>", sheet, re.S):
        cells: dict[int, str] = {}
        for ref, attrs, body in re.findall(
                r'<c [^>]*?r="([A-Z]+)\d+"([^>]*?)(?:/>|>(.*?)</c>)', row_xml, re.S):
            value = re.search(r"<v>([^<]*)</v>", body or "")
            value = value.group(1) if value else ""
            if 't="s"' in attrs and value:
                value = shared[int(value)]
            cells[_column(ref)] = value
        if cells:
            width = max(cells) + 1
            out.append([cells.get(i, "") for i in range(width)])
    return out


def main(src: str, dst: str) -> int:
    table = rows(src)
    start = next((i for i, r in enumerate(table)
                  if r and r[0].strip() == HEADER_FIRST_CELL), None)
    if start is None:
        print(f"{src}: no header row starting with {HEADER_FIRST_CELL!r}; "
              f"the sheet layout has changed.", file=sys.stderr)
        return 1

    body = [r for r in table[start:] if any(c.strip() for c in r)]

    # CRLF, and no terminator on the final line. That is not a style
    # choice -- it reproduces the hand-converted CSV in datasets/ exactly,
    # so this output can be checksum-matched against the file the 144
    # verify assertions were actually developed and proven against.
    # Postgres strips \r in CSV mode, so a plain \n would load equally
    # well; provable equivalence is worth more than tidiness here.
    import io
    buf = io.StringIO()
    csv.writer(buf, lineterminator="\r\n").writerows(body)
    text = buf.getvalue()
    if text.endswith("\r\n"):
        text = text[:-2]
    with open(dst, "w", newline="", encoding="utf-8") as fh:
        fh.write(text)

    print(f"{src} -> {dst} ({len(body) - 1} data rows)")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: xlsx_to_csv.py <in.xlsx> <out.csv>", file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(main(sys.argv[1], sys.argv[2]))
