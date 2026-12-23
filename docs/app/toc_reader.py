"""
toc_reader - 목차 페이지를 읽어 '쪽번호 제목' 목록을 만든다 (화면의 «자동으로 읽기»)

디자인 PDF는 글자를 윤곽선(그림)으로 바꿔 보내는 일이 많다. 그러면 눈에는 목차가
보여도 글자 정보가 없어 pdf2ebook의 자동 목차가 아무것도 못 찾는다. 글자가 있으면
그것을 쓰고, 없으면 윈도우 내장 글자 인식(ocr.ps1)으로 읽는다.

인식은 가끔 틀리므로 결과를 이북에 바로 넣지 않는다. 사람이 화면에서 보고 고친 것을
--toc-text로 받는다.

목록 형식 (한 줄에 하나):
    인문사회 분야            ← 숫자로 시작하지 않으면 묶음 이름
    8 저탄소 전환 …          ← 이북 쪽번호, 제목
"""
from __future__ import annotations

import json
import re
import statistics
import subprocess
import tempfile
from pathlib import Path

OCR_DPI = 200
MAX_SCAN = 12               # 목차는 앞쪽에 있다. 더 뒤지면 본문 표를 목차로 착각한다
MIN_ENTRIES = 3

_NUM = re.compile(r"^\d{1,3}$")
_BAR = re.compile(r"^[|Il1ㅣ│]$")
_HEAD = re.compile(r"contents|목\s*차|차\s*례", re.I)    # 묶음 이름이 아니라 쪽 제목
_LEADER = re.compile(r"[\s.·•…‥_\-]{2,}$")


class OcrError(Exception):
    pass


def ocr(images: list[Path], tmp: Path) -> list[list]:
    lst, out = tmp / "list.txt", tmp / "out.json"
    lst.write_text("\n".join(map(str, images)), encoding="utf-8")
    r = subprocess.run(
        ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
         str(Path(__file__).parent / "ocr.ps1"), "-List", str(lst), "-Out", str(out)],
        capture_output=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if r.returncode == 3:
        raise OcrError("이 컴퓨터의 윈도우에 한국어 글자 인식이 설치되어 있지 않습니다.")
    if r.returncode != 0 or not out.exists():
        raise OcrError("글자를 인식하지 못했습니다.")
    return [p["words"] for p in json.loads(out.read_text(encoding="utf-8"))]


def fix_latin(t: str) -> str:
    """인식기가 자주 틀리는 글자를 되돌린다 (CuIturaI → Cultural, SlRT3 → SIRT3)."""
    if t == "•":
        return "·"
    t = re.sub(r"(?<=[a-z])I+", lambda m: "l" * len(m[0]), t)
    return re.sub(r"(?<![a-z])l(?=[A-Z])", "I", t)


def rows_of(words: list) -> list[dict]:
    """단어들을 같은 높이끼리 묶어 줄로 만든다. words: (글자, x0, y0, x1, y1)"""
    rows: list[dict] = []
    for w in sorted(words, key=lambda w: (w[2] + w[4]) / 2):
        cy, h = (w[2] + w[4]) / 2, w[4] - w[2]
        if rows and abs(cy - rows[-1]["cy"]) < max(h, rows[-1]["h"]) * 0.45:
            r = rows[-1]
            r["w"].append(w)
            r["cy"] = statistics.fmean((x[2] + x[4]) / 2 for x in r["w"])
            r["h"] = statistics.median(x[4] - x[2] for x in r["w"])
        else:
            rows.append({"cy": cy, "h": h, "w": [w]})
    for r in rows:
        r["w"].sort(key=lambda w: w[1])
    return rows


def text_of(row: dict) -> str:
    out, prev = "", None
    for w in row["w"]:
        # 인식기가 한 낱말을 쪼개 놓은 경우(응용 + 을)는 붙인다
        if prev is not None and w[1] - prev > row["h"] * 0.12:
            out += " "
        out += w[0]
        prev = w[3]
    return out.strip()


def rising(items: list) -> list:
    """위에서 아래로 갈수록 커지는 숫자만 남긴다 (쪽 아래의 쪽번호·연도를 거른다)."""
    best: list[list] = []
    for i, w in enumerate(items):
        prev = max((best[j] for j in range(i) if int(items[j][0]) < int(w[0])),
                   key=len, default=[])
        best.append(prev + [w])
    return max(best, key=len, default=[])


def read_page(words: list, pw: float, ph: float) -> list[dict]:
    """한 쪽에서 목차 항목을 찾는다. [{num, title, group}], 목차가 아니면 []"""
    nums = sorted((w for w in words if _NUM.match(w[0]) and int(w[0]) > 0), key=lambda w: w[1])
    cols: list[list] = []
    for w in nums:
        if cols and w[1] - cols[-1][-1][1] <= pw * 0.03:
            cols[-1].append(w)
        else:
            cols.append([w])
    cols = [c for c in (rising(sorted(c, key=lambda w: w[2])) for c in cols)
            if len(c) >= 2]
    if sum(map(len, cols)) < MIN_ENTRIES:
        return []
    # 제목 뒤에 찍힌 엉뚱한 숫자들이 단으로 잡히지 않도록, 항목 수가 너무 적은 단은 뺀다
    big = max(map(len, cols))
    cols = [c for c in cols if len(c) >= max(2, big * 0.12)]

    others = [w for w in words if not any(w is n for c in cols for n in c)]
    found = []
    for k, col in enumerate(cols):
        x0, x1 = min(w[1] for w in col), max(w[3] for w in col)
        lo = max(w[3] for w in cols[k - 1]) if k else 0
        hi = min(w[1] for w in cols[k + 1]) if k + 1 < len(cols) else pw

        def beside(w, right):
            cy, h = (w[2] + w[4]) / 2, w[4] - w[2]
            return any(abs((o[2] + o[4]) / 2 - cy) < h * 0.6 and
                       (0 <= o[1] - w[3] < pw * 0.1 if right else o[3] <= w[1] and o[1] >= lo)
                       for o in others)
        num_left = sum(beside(w, True) for w in col) >= len(col) * 0.6
        if not num_left and sum(beside(w, False) for w in col) < len(col) * 0.6:
            continue
        area = [w for w in others
                if (w[1] >= x1 - 1 and w[1] < hi - 1 if num_left else w[1] >= lo and w[3] <= x0 + 1)]
        # 묶음 이름은 쪽번호와 같은 자리에서 시작하기도 해서 조금 넓게 본다
        wide = [w for w in others if x0 - pw * 0.02 <= w[1] < hi - 1] if num_left else area
        rows, heads = rows_of(area), rows_of(wide)

        prev_y = 0.0
        for i, n in enumerate(col):
            cy, h = (n[2] + n[4]) / 2, n[4] - n[2]
            end = col[i + 1][2] - h * 0.2 if i + 1 < len(col) else min(ph * 0.94, cy + h * 9)
            mine = [r for r in rows if cy - h * 0.7 <= r["cy"] < end]
            if not mine or abs(mine[0]["cy"] - cy) > h * 0.9:
                continue
            title, size, last = text_of(mine[0]), mine[0]["h"], mine[0]["cy"]
            if num_left:
                # 다음 줄은 제목이 이어지는 것일 수도, 지은이·소속일 수도 있다
                for r in mine[1:3]:
                    if (any(_BAR.match(w[0]) for w in r["w"][1:]) or r["h"] < size * 0.85
                            or r["h"] > size * 1.15 or r["cy"] - last > h * 2.2):
                        break
                    title += " " + text_of(r)
                    last = r["cy"]
            title = _LEADER.sub("", title).strip()
            if len(title) < 2:
                continue
            above = [r for r in heads if prev_y < r["cy"] < cy - h * 0.8
                     and cy - r["cy"] < h * 6 and r["h"] > size * 1.1]
            group = text_of(above[-1]) if above else ""
            found.append({"num": int(n[0]), "title": title,
                          "group": group if 2 <= len(group) <= 24 and not _HEAD.search(group) else ""})
            prev_y = last
    return found if len(found) >= MIN_ENTRIES else []


def printed_no(words: list, ph: float, near: int) -> int | None:
    """그 쪽의 위·아래 여백에 찍힌 쪽번호."""
    c = [int(w[0]) for w in words if _NUM.match(w[0])
         and (w[4] < ph * 0.08 or w[2] > ph * 0.9) and abs(int(w[0]) - near) <= 12]
    return min(c, key=lambda v: abs(v - near)) if c else None


def read_toc(doc, plan, rect_of, pages: list[int] | None = None) -> str:
    """목차를 읽어 목록 글자로 돌려준다. 못 찾으면 빈 글자. pages: 이북 쪽번호들"""
    import fitz
    n_pages = len(plan)
    targets = [p for p in (pages or range(1, min(MAX_SCAN, n_pages) + 1)) if 1 <= p <= n_pages]

    def from_text(p):
        src, clip = plan[p - 1]
        r = rect_of(doc, src, clip)
        return ([(w[4], w[0] - r.x0, w[1] - r.y0, w[2] - r.x0, w[3] - r.y0)
                 for w in doc[src].get_text("words", clip=r)], r.width, r.height)

    def from_ocr(ps):
        with tempfile.TemporaryDirectory(prefix="ebook-toc-") as d:
            files = []
            for p in ps:
                src, clip = plan[p - 1]
                f = Path(d) / f"{p}.png"
                doc[src].get_pixmap(dpi=OCR_DPI, clip=rect_of(doc, src, clip)).save(f)
                files.append(f)
            k = 72 / OCR_DPI
            return [[(fix_latin(t), x * k, y * k, (x + w) * k, (y + h) * k) for t, x, y, w, h in ws]
                    for ws in ocr(files, Path(d))]

    def scan(data):
        hits = {}
        for p, (words, pw, ph) in data.items():
            es = [e for e in read_page(words, pw, ph) if e["num"] <= n_pages + 12]
            ns = [e["num"] for e in es]
            if len(es) >= MIN_ENTRIES and sum(b > a for a, b in zip(ns, ns[1:])) >= (len(ns) - 1) * 0.8:
                hits[p] = es
        return hits

    data = {p: from_text(p) for p in targets}
    hits = scan(data)
    if not hits:
        for p, words in zip(targets, from_ocr(targets)):
            data[p] = (words, *data[p][1:])
        hits = scan(data)
    if not hits:
        return ""

    if pages:
        use = sorted(hits)
    else:                   # 가장 그럴듯한 쪽과, 번호가 이어지는 이웃 쪽까지
        best = max(hits, key=lambda p: len(hits[p]))
        use = [best]
        while use[-1] + 1 in hits and hits[use[-1] + 1][0]["num"] > hits[use[-1]][-1]["num"]:
            use.append(use[-1] + 1)
        while use[0] - 1 in hits and hits[use[0] - 1][-1]["num"] < hits[use[0]][0]["num"]:
            use.insert(0, use[0] - 1)

    # 책에 찍힌 쪽번호 → 이북 쪽번호 (표지를 세지 않는 책은 몇 쪽씩 어긋난다)
    offs = [p - no for p in use if (no := printed_no(data[p][0], data[p][2], p)) is not None]
    off = statistics.mode(offs) if offs else 0

    lines = []
    for p in use:
        for e in hits[p]:
            if 1 <= e["num"] + off <= n_pages:
                if e["group"]:
                    lines.append(e["group"])
                lines.append(f"{e['num'] + off} {e['title']}")
    return "\n".join(lines)


def parse_toc_text(text: str, n_pages: int) -> list[dict]:
    """화면에서 받은 목록을 목차로 바꾼다."""
    toc, group = [], None
    for line in text.replace("\ufeff", "").splitlines():
        line = line.strip()
        if not line:
            continue
        m = re.match(r"^(\d{1,4})(?:\s*쪽)?[\s.,)\t]+(.*\S)", line)
        if not m:
            group = line
            continue
        page, title = int(m.group(1)), m.group(2)
        if not 1 <= page <= n_pages:
            print(f"  ⚠ 목차의 쪽번호 {page}가 범위(1~{n_pages}) 밖이라 뺐습니다: {title}")
            continue
        if group:
            toc.append({"level": 1, "title": group, "page": page})
            group = ""
        toc.append({"level": 1 if group is None else 2, "title": title, "page": page})
    return toc
