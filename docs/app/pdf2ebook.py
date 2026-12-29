#!/usr/bin/env python3
"""
pdf2ebook - PDF를 정적 웹 이북(플립북)으로 변환한다.

디자인을 100% 그대로 유지하는 고정 레이아웃 방식으로, 각 페이지를 여러 해상도의
이미지로 렌더링하고 자체 뷰어와 함께 정적 폴더로 묶는다. 결과 폴더를 웹 서버에
그대로 올리면 된다.

이미지 형식은 기본이 auto다. 지면을 몇 장 구워 보고 PNG와 JPG 중 나은 쪽을 고른다.
글자·도형 위주의 회보·소식지는 PNG가 JPG보다 선명하면서 오히려 작고(쓰는 색이
몇백 개뿐이라 256색으로 줄여도 티가 안 난다), 사진이 많은 사보는 반대다.

WebP(--format webp)가 가장 작지만, 오래된 서버(특히 윈도우 IIS)는 .webp를 모르는
확장자로 보고 파일을 아예 404로 막아 버린다 — 클라이언트 서버에 올렸을 때 그림만
전부 엑스박스로 뜨는 사고의 대부분이 이것이다. 내가 직접 관리하는 서버가 아니면
쓰지 않는다.

    python pdf2ebook.py "input.pdf" -o out/vol1 --title "○○소식지 7+8월호"

주요 옵션은 --help 참고.
"""
from __future__ import annotations

import argparse
import concurrent.futures as futures
import io
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

try:
    import fitz  # PyMuPDF
except ImportError:
    sys.exit("PyMuPDF가 필요합니다:  pip install pymupdf pillow")

try:
    from PIL import Image
except ImportError:
    sys.exit("Pillow가 필요합니다:  pip install pymupdf pillow")


import lockbook
import share_image
import toc_reader

VIEWER_FILES = ("index.html", "viewer.css", "viewer.js")
# 서버 설정 파일. 없어도 변환은 되지만, 있으면 결과 폴더에 함께 배포한다.
# .htaccess는 아파치용, web.config는 IIS(윈도우 서버)용이다. 서로 상대 서버에서는
# 그냥 안 읽히는 텍스트 파일이므로 둘 다 넣어 둔다.
EXTRA_FILES = (".htaccess", "web.config")


# --------------------------------------------------------------------------- #
# 렌더링
# --------------------------------------------------------------------------- #

# 256색으로 줄였을 때 "티가 난다"고 볼 기준.
# 색이 ±12 넘게 어긋난 표본이 전체의 이 비율을 넘으면 8비트를 포기한다.
PNG8_DRIFT_LIMIT = 0.005


def color_drift(a: "Image.Image", b: "Image.Image", thr: int = 12) -> float:
    """두 이미지에서 색이 thr 넘게 어긋난 표본의 비율.

    평균 오차(RMSE)를 쓰면 안 된다. 256색으로 줄일 때 생기는 사고는 '전체가
    조금씩 틀어지는 것'이 아니라 '하늘·그라데이션 한 군데가 띠(banding)로
    뭉치는 것'이라, 평균을 내면 그 사고가 묻혀 버린다. 크게 어긋난 표본이
    얼마나 되는지를 세야 그 지면을 걸러낼 수 있다.
    """
    from PIL import ImageChops
    h = ImageChops.difference(a.convert("RGB"), b.convert("RGB")).histogram()
    total = bad = 0
    for ch in range(3):
        for v in range(256):
            c = h[ch * 256 + v]
            total += c
            if v > thr: bad += c
    return bad / total if total else 0.0


def save_png(img: "Image.Image", dst: Path) -> None:
    """PNG로 저장한다. 티가 나지 않는 지면은 256색(8비트)으로 줄여서 굽는다.

    사보·회보 지면은 대부분 '검은 본문 글씨 + 브랜드 색 몇 가지'라 실제로 쓰는
    색이 몇백 개뿐이다. 이런 지면은 256색 PNG가 24비트 PNG보다 2~3배 작으면서
    눈으로는 구분되지 않는다(실제 회보 47쪽으로 확인, 전부 해당).

    사진이 많은 지면은 그라데이션이 띠로 뭉치므로 그대로 24비트 무손실로 굽는다.
    어느 쪽이든 확장자는 .png 하나라, 뷰어도 서버도 신경 쓸 것이 없다.
    """
    q = img.quantize(colors=256, method=Image.MEDIANCUT, dither=Image.NONE)
    if color_drift(img, q) < PNG8_DRIFT_LIMIT:
        q.save(dst, "PNG", optimize=True)
    else:
        img.save(dst, "PNG", optimize=True)
    del q


def render_one(args) -> dict:
    """워커 프로세스에서 페이지 한 장을 모든 해상도 단계로 렌더링한다.

    프로세스마다 PDF를 새로 열어야 하므로(fitz 객체는 프로세스 간 전달 불가)
    경로와 순수 데이터만 주고받는다.

    clip이 주어지면 원본 쪽의 그 영역만 잘라 한 쪽으로 만든다(리플렛 분할).
    """
    pdf_path, out_no, src_pno, clip, out_dir, tiers, fmt, sharpen = args
    out_dir = Path(out_dir)
    doc = fitz.open(pdf_path)
    page = doc[src_pno]
    rect = fitz.Rect(*clip) if clip else page.rect
    result = {"page": out_no, "files": {}}

    try:
        for tier, (target_w, quality) in tiers.items():
            scale = target_w / rect.width
            pix = page.get_pixmap(matrix=fitz.Matrix(scale, scale), alpha=False,
                                  clip=rect if clip else None)
            img = Image.frombytes("RGB", (pix.width, pix.height), pix.samples)

            # 썸네일은 축소 과정에서 무뎌지므로 아주 약하게만 선명도를 보정한다.
            if sharpen and tier == "thumb":
                from PIL import ImageFilter
                img = img.filter(ImageFilter.UnsharpMask(radius=0.6, percent=45, threshold=3))

            dst = out_dir / tier / f"{out_no}.{fmt}"
            if fmt == "webp":
                img.save(dst, "WEBP", quality=quality, method=6)
            elif fmt == "png":
                save_png(img, dst)
            else:
                img.save(dst, "JPEG", quality=quality, optimize=True,
                         progressive=True, subsampling=0)

            result["files"][tier] = {
                "w": img.width,
                "h": img.height,
                "bytes": dst.stat().st_size,
            }
            # 600 DPI 단계는 한 장이 100MB를 넘는다. 다음 단계로 넘어가기 전에
            # 확실히 놓아주지 않으면 워커 여러 개가 동시에 메모리를 물고 있게 된다.
            del img, pix
        result["w_pt"] = rect.width
        result["h_pt"] = rect.height
    finally:
        doc.close()
    return result


def render_locked(args) -> dict:
    """한 장을 렌더링하고 곧바로 암호화한다 (비밀번호 잠금)."""
    job, key = args
    res = render_one(job)
    for tier, info in res["files"].items():
        info["bytes"] = lockbook.seal_file(
            key, f"{tier}/{res['page']}", Path(job[4]) / tier / f"{res['page']}.{job[6]}")
    return res


# --------------------------------------------------------------------------- #
# 쪽 구성 (분할 · 순서)
# --------------------------------------------------------------------------- #
#
# 리플렛처럼 한 장(아트보드)에 두 쪽이 나란히 들어 있는 PDF를 위해, "출력 쪽"과
# "원본 쪽"을 분리해서 다룬다. 아래 plan은 출력 쪽 순서대로
#   (원본 쪽 번호(0부터), 잘라낼 영역 또는 None)
# 을 담은 목록이고, 렌더링·검색·링크·목차가 모두 이 목록을 기준으로 돈다.

MAX_BLEED_PT = 10 / 25.4 * 72       # 재단여백으로 인정할 최대 폭 (10mm)


def base_rect(page, trim: bool) -> tuple:
    """자르기 전의 기준 영역과, 재단여백을 실제로 떼어냈는지 여부.

    인쇄용 PDF는 판형 바깥으로 3mm쯤 그림을 흘려 둔다(재단여백). 그대로 두면
    화면에 여백이 보이고, 여러 쪽으로 나눌 때는 자르는 위치까지 밀린다.
    TrimBox가 CropBox 안쪽으로 조금 들어와 있을 때만 그 크기로 맞춘다.

    PyMuPDF의 trimbox는 회전을 반영하지 않은 좌표라, 회전된 쪽은 건드리지 않는다.
    """
    r = page.rect
    if not trim or page.rotation:
        return r, False

    cb, tb = page.cropbox, fitz.Rect(page.trimbox)
    tb = (tb - fitz.Rect(cb.x0, cb.y0, cb.x0, cb.y0)) & r
    if tb.is_empty or tb.width < 1 or tb.height < 1:
        return r, False

    margin = max(tb.x0 - r.x0, tb.y0 - r.y0, r.x1 - tb.x1, r.y1 - tb.y1)
    if margin <= 0.5 or margin > MAX_BLEED_PT:
        return r, False
    return tb, True


def parse_split_order(spec: str | None, n_sheets: int, cols: int,
                      rtl: bool) -> list[int]:
    """잘라낸 칸들을 어떤 순서로 읽을지 정한다.

    직접 지정할 때는 **왼쪽 칸부터 차례로, 그 칸이 몇 쪽인지**를 적는다.
    (PDF를 왼쪽부터 훑으며 "이 칸은 몇 쪽" 하고 적어 내려가는 순서)

      reading  자른 그대로.  아트보드가 이미 1|2, 3|4 …인 경우
      saddle   중철 인쇄 배열을 풀어낸다(2등분 전용).  겉장이 [마지막쪽|1쪽]인 경우
      "6,7,8,1,2,3,4,5"  1번 칸이 6쪽, 2번 칸이 7쪽 … 이라는 뜻

    돌려주는 값은 반대로 '읽는 순서대로 나열한 칸 번호(0부터)'다. 렌더링·목차가
    쪽 순서대로 돌기 때문에, 받은 값을 여기서 한 번 뒤집어 둔다.
    """
    total = n_sheets * cols
    spec = (spec or "reading").strip().lower()

    if spec == "reading":
        return list(range(total))

    if spec == "saddle":
        if cols != 2:
            sys.exit(f"--split-order saddle 은 2등분(--split 2)일 때만 쓸 수 있습니다 "
                     f"(지금은 {cols}등분). 칸마다 몇 쪽인지 직접 적어 주세요: "
                     f"--split-order \"1,2,…,{total}\"")
        # a번째 장(0부터): 짝수면 [마지막쪽 | 첫쪽], 홀수면 [다음쪽 | 그 앞쪽]
        order: list[int | None] = [None] * total
        for a in range(n_sheets):
            left, right = (total - a, a + 1) if a % 2 == 0 else (a + 1, total - a)
            li = 2 * a + (1 if rtl else 0)
            ri = 2 * a + (0 if rtl else 1)
            order[left - 1], order[right - 1] = li, ri
        return [o for o in order if o is not None]

    nums = [x for x in re.split(r"[,\s]+", spec) if x]
    try:
        idx = [int(x) for x in nums]
    except ValueError:
        sys.exit(f"--split-order 값을 읽을 수 없습니다: {spec!r} "
                 f"(reading / saddle / \"1,2,…,{total}\" 형식)")
    if len(idx) != total or sorted(idx) != list(range(1, total + 1)):
        sys.exit(f"--split-order 는 칸이 {total}개이므로 쪽 번호 1~{total}을 "
                 f"한 번씩 모두 써야 합니다 ({n_sheets}장 × {cols}칸). "
                 f"받은 값: {spec!r}")

    order = [0] * total
    for slot, page in enumerate(idx):       # idx[칸] = 그 칸의 쪽 번호
        order[page - 1] = slot              # order[쪽] = 그 쪽에 놓을 칸
    return order


def build_page_plan(doc, cols: int, order_spec: str | None, rtl: bool,
                    trim: bool) -> tuple[list[tuple[int, tuple | None]], bool]:
    """출력 쪽 목록과, 재단여백을 떼어냈는지 여부를 돌려준다."""
    n = doc.page_count
    slots: list[tuple[int, tuple | None]] = []
    trimmed = False

    for i in range(n):
        page = doc[i]
        r, cut = base_rect(page, trim)
        trimmed = trimmed or cut

        if cols <= 1:
            slots.append((i, (r.x0, r.y0, r.x1, r.y1) if cut else None))
            continue

        edges = [r.x0 + r.width * k / cols for k in range(cols + 1)]
        panels = [(i, (edges[k], r.y0, edges[k + 1], r.y1)) for k in range(cols)]
        if rtl:
            panels.reverse()
        slots.extend(panels)

    if cols <= 1:
        return slots, trimmed
    order = parse_split_order(order_spec, n, cols, rtl)
    return [slots[k] for k in order], trimmed


SPREAD_RATIO = 1.5      # 가장 좁은 장보다 이만큼 넓으면 두 쪽이 붙은 장으로 본다


def build_spread_plan(doc, rtl: bool,
                      trim: bool) -> tuple[list[tuple[int, tuple | None]], bool]:
    """양면이 한 장으로 붙은 원고를 한 쪽씩 푼다. 낱장으로 들어 있는 쪽은 그대로 둔다.

    표지만 낱장이고 본문은 양면인 PDF가 흔하다. 모든 장을 똑같이 반으로 자르면
    표지가 두 동강 나므로, 장마다 가로세로 비율을 보고 양면인 장만 자른다.
    모든 장의 비율이 비슷하면 견줄 낱장이 없으니, 가로로 넓은 장을 양면으로 본다.
    """
    rects = [base_rect(doc[i], trim) for i in range(doc.page_count)]
    ratios = [r.width / r.height for r, _ in rects]
    lo = min(ratios)
    limit = lo * SPREAD_RATIO if max(ratios) >= lo * SPREAD_RATIO else 1.0

    plan: list[tuple[int, tuple | None]] = []
    for i, ((r, cut), ratio) in enumerate(zip(rects, ratios)):
        if ratio < limit or ratio <= 1.0:
            plan.append((i, (r.x0, r.y0, r.x1, r.y1) if cut else None))
            continue
        mid = r.x0 + r.width / 2
        halves = [(i, (r.x0, r.y0, mid, r.y1)), (i, (mid, r.y0, r.x1, r.y1))]
        plan.extend(reversed(halves) if rtl else halves)
    if len(plan) == doc.page_count:
        sys.exit("양면이 붙어 있는 장을 찾지 못했습니다. 이미 한 쪽씩 나뉜 PDF로 보입니다.\n"
                 "나누기를 끄고 다시 만들어 주세요.")
    return plan, any(cut for _, cut in rects)


def spread_start_for(plan: list) -> int:
    """붙어 있던 두 쪽이 펼쳤을 때도 나란히 놓이는 시작 방식(0 또는 1)을 고른다."""
    at = [k for k in range(len(plan) - 1) if plan[k][0] == plan[k + 1][0]]
    odd = sum(k % 2 for k in at)            # 1쪽이 혼자 서야 짝이 맞는 장의 수
    start = 1 if odd * 2 > len(at) else 0
    off = [k + 1 for k in at if k % 2 != start]
    if off:
        print("  ⚠ 낱장이 중간에 섞여 있어 다음 쪽은 원래 짝과 나란히 놓이지 않습니다: "
              + ", ".join(f"{p}–{p + 1}쪽" for p in off))
    return start


def plan_rect(doc, src: int, clip: tuple | None):
    return fitz.Rect(*clip) if clip else doc[src].rect


# --------------------------------------------------------------------------- #
# 텍스트 / 링크 / 목차 추출
# --------------------------------------------------------------------------- #

_WS = re.compile(r"\s+")


def _n01(v: float) -> float:
    """0~1 밖으로 삐져나간 좌표를 잘라 넣는다(반쪽 경계에 걸친 글자)."""
    return round(min(1.0, max(0.0, v)), 4)


def extract_search_index(doc, plan) -> list[dict]:
    """페이지별 검색용 텍스트와 단어 위치(0~1 정규화)를 뽑는다.

    좌표를 정규화해 두면 뷰어가 어떤 해상도로 표시하든 하이라이트 위치가 맞는다.
    분할한 경우에는 그 반쪽 안에서의 위치로 다시 정규화한다.
    """
    index = []
    for src, clip in plan:
        page = doc[src]
        rect = plan_rect(doc, src, clip)
        pw, ph = rect.width, rect.height
        words = []
        for x0, y0, x1, y1, word, *_ in page.get_text("words", clip=rect):
            words.append([
                _n01((x0 - rect.x0) / pw), _n01((y0 - rect.y0) / ph),
                _n01((x1 - rect.x0) / pw), _n01((y1 - rect.y0) / ph),
                word,
            ])
        text = _WS.sub(" ", page.get_text("text", clip=rect)).strip()
        index.append({"text": text, "words": words})
    return index


def load_toc_csv(path: Path, n_pages: int) -> list[dict]:
    """직접 작성한 목차 CSV를 읽는다.  형식:  쪽번호,제목[,단계]

    첫 줄이 헤더여도 되고(숫자로 시작하지 않으면 건너뜀), 빈 줄과 # 주석은 무시한다.
    """
    import csv

    toc = []
    with path.open(encoding="utf-8-sig", newline="") as fh:
        for lineno, row in enumerate(csv.reader(fh), 1):
            if not row or not row[0].strip() or row[0].lstrip().startswith("#"):
                continue
            try:
                page = int(row[0].strip())
            except ValueError:
                if lineno == 1:
                    continue        # 헤더 줄
                print(f"  ⚠ {path.name} {lineno}행: 쪽번호를 읽을 수 없어 건너뜁니다: {row}")
                continue
            if len(row) < 2 or not row[1].strip():
                print(f"  ⚠ {path.name} {lineno}행: 제목이 비어 건너뜁니다")
                continue
            if not (1 <= page <= n_pages):
                print(f"  ⚠ {path.name} {lineno}행: 쪽번호 {page}가 범위(1~{n_pages}) 밖입니다")
                continue
            level = 1
            if len(row) >= 3 and row[2].strip():
                try:
                    level = max(1, min(3, int(row[2].strip())))
                except ValueError:
                    pass
            toc.append({"level": level, "title": row[1].strip(), "page": page})
    toc.sort(key=lambda t: t["page"])
    return toc


def extract_links(doc, plan, src_to_out: dict[int, int]) -> list[list]:
    """페이지 안의 하이퍼링크를 0~1 정규화 좌표로 뽑는다.

    분할한 경우, 링크는 겹치는 반쪽에만 넣고 좌표도 그 반쪽 기준으로 바꾼다.
    쪽 이동 링크의 목적지는 원본 쪽 번호이므로 출력 쪽 번호로 옮겨 준다.
    """
    all_links = []
    for src, clip in plan:
        page = doc[src]
        rect = plan_rect(doc, src, clip)
        pw, ph = rect.width, rect.height
        items = []
        for link in page.get_links():
            r = link.get("from")
            if r is None:
                continue
            hit = r & rect
            if hit.is_empty:
                continue
            box = [_n01((hit.x0 - rect.x0) / pw), _n01((hit.y0 - rect.y0) / ph),
                   _n01((hit.x1 - rect.x0) / pw), _n01((hit.y1 - rect.y0) / ph)]
            if link.get("kind") == fitz.LINK_URI and link.get("uri"):
                items.append({"box": box, "uri": link["uri"]})
            elif link.get("kind") == fitz.LINK_GOTO and link.get("page") is not None:
                items.append({"box": box, "page": src_to_out.get(link["page"], 1)})
        all_links.append(items)
    return all_links


# Acrobat이 여러 파일을 합칠 때 원본 파일명을 그대로 북마크로 남기는 경우가 많다.
# 그런 항목은 목차로서 의미가 없으므로 걸러낸다.
_FILENAME_BOOKMARK = re.compile(r"\.(pdf|indd|ai|hwp|hwpx|docx?|jpe?g|png|tiff?)\s*$", re.I)


def extract_toc(doc, keep_filenames: bool = False) -> tuple[list[dict], int]:
    """PDF 북마크를 목차로 변환한다. (목차, 걸러낸 항목 수)를 돌려준다."""
    toc, dropped = [], 0
    for lvl, title, pno in doc.get_toc():
        if not pno or pno <= 0:
            continue
        title = (title or "").strip()
        if not title:
            continue
        if not keep_filenames and _FILENAME_BOOKMARK.search(title):
            dropped += 1
            continue
        toc.append({"level": lvl, "title": title, "page": pno})
    return toc, dropped


_TOC_NUM = re.compile(r"^\s*(?:p\.?\s*)?(\d{1,3})\s*$", re.I)
_TOC_TRAIL = re.compile(r"^(.*?\S)[\s.·…‥_\-]{2,}(\d{1,3})\s*$")
_TOC_WORD = re.compile(r"contents|목\s*차|차\s*례", re.I)


def detect_toc_page(doc, plan, search_index: list[dict], n_pages: int,
                    max_scan: int = 10) -> tuple[list[dict], int | None, dict[int, list[dict]]]:
    """북마크가 없는 PDF에서 앞쪽의 '목차 페이지'를 찾아 목차로 만든다.

    목차 페이지는 보통 [제목  쪽번호] 줄이 세로로 늘어선 모양이다. 같은 높이에 있는
    글자끼리 한 줄로 묶고, 숫자 칸 오른쪽 글자를 제목, 왼쪽 글자를 상위 묶음(단계 1)으로
    본다. 인쇄된 쪽번호와 PDF 쪽 순서가 어긋나는 경우(표지 등)는 그 쪽 본문에 해당 숫자가
    찍혀 있는지로 보정값을 찾는다.
    목차가 여러 쪽이면 쪽번호가 이어지는 이웃 쪽까지 함께 읽는다.
    돌려주는 값: (목차, 목차가 시작하는 출력 쪽, {출력 쪽: 덧붙일 클릭 영역들})
    """
    cands = {}
    for i, (src, clip) in enumerate(plan[:max_scan]):
        page = doc[src]
        rect = plan_rect(doc, src, clip)
        pw, ph = rect.width, rect.height
        lines = []
        for b in page.get_text("dict", clip=rect)["blocks"]:
            for l in b.get("lines", []):
                t = "".join(s["text"] for s in l["spans"]).strip()
                if t:
                    lines.append((fitz.Rect(l["bbox"]), t))

        # 차례가 2단 이상이면 같은 높이에 옆 단의 제목이 함께 걸린다. 숫자가 세로로
        # 늘어선 자리(단)를 먼저 찾아 두고, 제목은 자기 단 안에서만 고른다.
        cols_x: list[list[float]] = []
        for x in sorted(r.x0 for r, t in lines if _TOC_NUM.match(t)):
            if cols_x and x - cols_x[-1][-1] <= pw * 0.03:
                cols_x[-1].append(x)
            else:
                cols_x.append([x])
        cols_x = [c for c in cols_x if len(c) >= 2]      # 홀로 있는 숫자는 단이 아니다

        entries = []   # (num, title, group, rowRect)
        used = set()
        for k, (r, t) in enumerate(lines):
            m = _TOC_NUM.match(t)
            if m:
                cy, h = (r.y0 + r.y1) / 2, max(4, r.height)
                row = [(j, rr, tt) for j, (rr, tt) in enumerate(lines)
                       if j != k and abs((rr.y0 + rr.y1) / 2 - cy) < h * 0.5
                       and not _TOC_NUM.match(tt)]
                lo = max((c[0] for c in cols_x if c[-1] < r.x0 - 1), default=float("-inf"))
                hi = min((c[0] for c in cols_x if c[0] > r.x1), default=float("inf"))
                right = sorted([x for x in row if r.x1 - 1 <= x[1].x0 < hi - 1],
                               key=lambda x: x[1].x0)
                left = sorted([x for x in row if x[1].x1 <= r.x0 + 1], key=lambda x: x[1].x0)
                if right:       # 왼쪽 글자는 묶음 이름. 옆 단의 글자는 뺀다
                    left = left if lo == float("-inf") else []
                    row = left + right
                if right:
                    title = " ".join(x[2] for x in right)
                    group = " ".join(x[2] for x in left) or None
                elif left:
                    title, group = " ".join(x[2] for x in left), None
                else:
                    continue
                title = re.sub(r"[\s.·•…‥_\-]{2,}$", "", title)     # 제목과 숫자를 잇는 점선
                box = fitz.Rect(r)
                for x in row:
                    box |= x[1]
                    used.add(x[0])
                entries.append((int(m.group(1)), title, group, box, r.x0))
                continue
            m = _TOC_TRAIL.match(t)
            if m and k not in used:
                entries.append((int(m.group(2)), m.group(1).strip(), None, fitz.Rect(r), r.x0))

        if len(entries) < 3:
            continue

        def rise(es):
            return sum(1 for a, b in zip(es, es[1:]) if b[0] >= a[0])

        # 가로로 읽는 순서와 단별로 읽는 순서 중 쪽번호가 더 잘 이어지는 쪽을 쓴다
        entries.sort(key=lambda e: (e[3].y0, e[3].x0))
        if len(cols_x) > 1:
            by_col = sorted(entries, key=lambda e: (
                sum(1 for c in cols_x if c[0] <= e[4] + 1), e[3].y0))
            if rise(by_col) > rise(entries):
                entries = by_col
        nums = [e[0] for e in entries]
        rising = rise(entries)
        if rising < (len(nums) - 1) * 0.8 or max(nums) > n_pages + 10:
            continue
        has_word = bool(_TOC_WORD.search(search_index[i]["text"][:400]))
        score = len(entries) + (5 if has_word else 0)
        cands[i] = (score, entries, pw, ph, rect)

    if not cands:
        return [], None, {}
    use = [max(cands, key=lambda i: (cands[i][0], -i))]
    while use[-1] + 1 in cands and cands[use[-1] + 1][1][0][0] > cands[use[-1]][1][-1][0]:
        use.append(use[-1] + 1)
    while use[0] - 1 in cands and cands[use[0] - 1][1][-1][0] < cands[use[0]][1][0][0]:
        use.insert(0, use[0] - 1)
    toc_out = use[0]
    entries = [(*e, i) for i in use for e in cands[i][1]]

    # 인쇄된 쪽번호 → 실제 출력 쪽 보정값
    def hits(off):
        n = 0
        for num, *_ in entries:
            p = num + off
            if 1 <= p <= n_pages:
                toks = set(search_index[p - 1]["text"].split())
                if str(num) in toks or f"{num:02d}" in toks:
                    n += 1
        return n
    off = max(range(-6, 7), key=lambda o: (hits(o), -abs(o)))
    if hits(off) == 0:
        off = 0

    toc, clicks, last_group = [], {}, None
    for num, title, group, box, _x, at in entries:
        _, _, pw, ph, rect = cands[at]
        p = num + off
        if not (1 <= p <= n_pages):
            continue
        if group and group != last_group:
            toc.append({"level": 1, "title": group, "page": p})
            last_group = group
        toc.append({"level": 2 if last_group else 1, "title": title, "page": p})
        clicks.setdefault(at, []).append({"box": [_n01((box.x0 - rect.x0) / pw), _n01((box.y0 - rect.y0) / ph),
                               _n01((box.x1 - rect.x0) / pw), _n01((box.y1 - rect.y0) / ph)],
                       "page": p})
    return toc, toc_out, clicks


# --------------------------------------------------------------------------- #
# 메인
# --------------------------------------------------------------------------- #

FORMAT_NOTE = {
    "png": "이번 이북은 **PNG**로 만들었습니다. 서버에 별도 설정이 없어도 그림은 "
           "정상적으로 보입니다. 아래 설정 파일은 압축·캐시 최적화용이라 없어도 "
           "동작합니다.",
    "jpg": "이번 이북은 **JPG**로 만들었습니다. 서버에 별도 설정이 없어도 그림은 "
           "정상적으로 보입니다. 아래 설정 파일은 압축·캐시 최적화용이라 없어도 "
           "동작합니다.",
    "webp": "⚠️ 이번 이북은 **WebP**로 만들었습니다. 서버에 `.webp` MIME 타입이 "
            "등록되어 있지 않으면 **뷰어 틀만 뜨고 그림이 전부 엑스박스로 뜹니다** "
            "(윈도우 IIS 서버가 특히 그렇습니다). 아래 설정 파일을 반드시 함께 "
            "올려 주세요.",
}


LOCK_NOTE = """
---

## 비밀번호 잠금 이북입니다

- 접속하면 비밀번호 창이 먼저 뜹니다. **서버에서 따로 설정할 것은 없습니다.**
- 주소가 반드시 **`https://`** 여야 합니다. `http://`에서는 비밀번호가 맞아도 열리지 않습니다.
- 서버에 올리지 않고 폴더 안의 `index.html`을 더블클릭해도 비밀번호를 넣어 볼 수 있습니다.
  (압축을 먼저 풀어야 합니다)
- 비밀번호는 이 문서와 파일 어디에도 적혀 있지 않습니다. 담당자에게 따로 받아 주세요.
"""


def make_package(out_dir: Path, title: str, n_pages: int,
                 deploy_path: str = "", deploy_url: str = "",
                 fmt: str = "jpg", locked: bool = False) -> Path:
    """배포용 ZIP을 만든다. 결과물 폴더 + 퍼블리셔용 배포요청서를 함께 담는다.

    zipfile은 항상 '/' 구분자를 쓰므로 맥·리눅스에서도 폴더 구조 그대로 풀린다.
    (윈도우 탐색기의 '보내기 → 압축'이나 .NET CreateFromDirectory는 역슬래시를
    넣어버려서, 받는 쪽이 맥이면 폴더 없이 파일만 쏟아지는 사고가 난다.)
    """
    import zipfile

    slug = out_dir.name
    files = sorted(p for p in out_dir.rglob("*") if p.is_file())
    total = sum(f.stat().st_size for f in files)

    note = ""
    tpl = Path(__file__).parent / "viewer" / "배포요청서_템플릿.md"
    if tpl.exists():
        note = (tpl.read_text(encoding="utf-8")
                .replace("{TITLE}", title)
                .replace("{SLUG}", slug)
                .replace("{PAGES}", str(n_pages))
                .replace("{FILES}", str(len(files)))
                .replace("{SIZE}", human(total))
                .replace("{EXT}", "js" if locked else fmt)
                .replace("{FORMAT_NOTE}", "페이지 이미지는 암호화해 `.js` 파일에 담았습니다. 별도 MIME 설정이 필요 없습니다."
                         if locked else FORMAT_NOTE.get(fmt, FORMAT_NOTE["jpg"]))
                .replace("{DEPLOY_PATH}",
                         deploy_path or f"[ ⚠ 기입 필요.  예: /public_html/ebook/{slug}/ ]")
                .replace("{DEPLOY_URL}",
                         deploy_url or f"[ ⚠ 기입 필요.  예: https://도메인/ebook/{slug}/ ]"))

    if note and locked:
        note += LOCK_NOTE

    zip_path = out_dir.parent / f"{slug}.zip"
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for f in files:
            z.write(f, f"{slug}/{f.relative_to(out_dir).as_posix()}")
        if note:
            z.writestr("배포요청서.md", note)

    # 경로가 이미 채워졌다면 ZIP 하나만 보내면 되므로 밖에 사본을 두지 않는다.
    # 비어 있을 때만, 채워 넣어 함께 보낼 편집용 사본을 만든다.
    # (양쪽에 다 두면 한쪽만 채워져 내용이 어긋나기 쉽다.)
    outside = out_dir.parent / f"{slug}_배포요청서.md"
    if note and not (deploy_path and deploy_url):
        outside.write_text(note, encoding="utf-8")
    elif outside.exists():
        outside.unlink()

    with zipfile.ZipFile(zip_path) as z:
        names = z.namelist()
        assert not any("\\" in n for n in names), "ZIP 경로에 역슬래시가 섞였습니다"
        for f in EXTRA_FILES:
            if not any(n.endswith(f) for n in names):
                print(f"  ⚠ ZIP에 {f}가 없습니다. 서버 설정을 따로 안내해야 합니다.")
    return zip_path


# 해상도 기본값은 A4 폭(210mm)을 기준으로 잡혀 있다. 리플렛 한 칸처럼 훨씬 좁은
# 쪽에 그대로 쓰면 1,300 DPI 같은 값이 나와, 얻는 것 없이 용량과 시간만 폭증한다.
A4_W_IN = 210 / 25.4
DEFAULT_WIDTHS = {"base_width": 1700, "zoom_width": 2600, "deep_width": 5200}

# 화질 모드. 서버 용량이 부담스러운 곳이 있어 상황에 따라 고른다.
# (72쪽 소식지 JPG 기준 실측 용량)
#   light  ≈ 66MB  — 예전에 구매해 쓰던 이북과 비슷한 용량 (그쪽은 830/1669px, 70MB)
#   medium ≈ 115MB — 평소 화면·확대는 high와 같고, 아주 크게 확대하는 deep만 뺌
#   high   ≈ 340MB — deep(5200px)까지. 글자를 크게 키워도 선명
# quality는 jpg 기준이고, webp면 형식 기본값을 쓴다. 직접 적은 값은 언제나 우선한다.
MODES = {
    "light":  {"base_width": 1300, "zoom_width": 2000, "deep_width": 0,    "quality": 82},
    "medium": {"base_width": 1700, "zoom_width": 2600, "deep_width": 0,    "quality": 88},
    "high":   {"base_width": 1700, "zoom_width": 2600, "deep_width": 5200, "quality": 88},
}
MODE_LABEL = {"light": "가벼움", "medium": "중간 화질", "high": "고화질"}
WEBP_MAX_PX = 16383                 # WebP가 담을 수 있는 한 변의 최대 픽셀
JPEG_MAX_PX = 65500                 # JPEG가 담을 수 있는 한 변의 최대 픽셀
PNG_MAX_PX = 1 << 20                # PNG는 사실상 제한이 없다

# --format 값이 그대로 파일 확장자가 되고 manifest에도 그대로 들어간다.
# 뷰어는 manifest의 format을 붙여 주소를 만들 뿐이라, 여기 값만 맞으면 된다.
FMT_MAX_PX = {"webp": WEBP_MAX_PX, "jpg": JPEG_MAX_PX, "jpeg": JPEG_MAX_PX,
              "png": PNG_MAX_PX}


def choose_format(pdf_path: Path, plan: list, width: int, quality: int) -> str:
    """지면을 몇 장 구워 보고 PNG와 JPG 중 어느 쪽이 나은지 정한다.

    글자·도형 위주의 회보·소식지는 PNG(256색)가 JPG보다 **더 선명하면서 더
    작다.** 쓰는 색이 몇백 개뿐이라 압축이 잘 먹기 때문이다. 반대로 사진이 많은
    사보는 PNG가 JPG의 2~3배로 불어난다. 지면 성격에 달린 문제라 미리 정해 둘
    수 없어서, 실제로 구워 보고 고른다.

    무손실인 PNG를 기본으로 놓고, JPG보다 눈에 띄게 클 때만 JPG로 돌아선다.
    """
    doc = fitz.open(pdf_path)
    try:
        # 앞·중간·뒤가 골고루 섞이도록 훑는다. 표지만 보면 사진 한 장 때문에
        # 본문 40쪽의 성격을 잘못 판단한다.
        step = max(1, len(plan) // 6)
        picks = list(range(0, len(plan), step))[:6]
        png = jpg = 0
        for k in picks:
            src, clip = plan[k]
            rect = fitz.Rect(*clip) if clip else doc[src].rect
            sc = width / rect.width
            pix = doc[src].get_pixmap(matrix=fitz.Matrix(sc, sc), alpha=False,
                                      clip=rect if clip else None)
            img = Image.frombytes("RGB", (pix.width, pix.height), pix.samples)

            buf = io.BytesIO()
            q = img.quantize(colors=256, method=Image.MEDIANCUT, dither=Image.NONE)
            if color_drift(img, q) < PNG8_DRIFT_LIMIT:
                q.save(buf, "PNG", optimize=True)
            else:
                img.save(buf, "PNG", optimize=True)
            png += buf.tell()

            buf = io.BytesIO()
            img.save(buf, "JPEG", quality=quality, optimize=True,
                     progressive=True, subsampling=0)
            jpg += buf.tell()
            del img, pix, q
    finally:
        doc.close()

    # 5%까지는 PNG가 커도 감수한다. 무손실이라 글자 획이 뭉개지지 않는다.
    return "png" if png <= jpg * 1.05 else "jpg"


def resolve_widths(args: argparse.Namespace, page_in: float, cols: int) -> None:
    """지정하지 않은 해상도 기본값을, 쪽 폭에 맞춰 같은 DPI가 되도록 환산한다.

    직접 적어 준 값은 그대로 둔다(argparse가 SUPPRESS라 속성 자체가 없다).
    """
    factor = min(1.0, page_in / A4_W_IN)
    scaled = cols > 1 and factor < 0.98
    widths = MODES.get(getattr(args, "mode", "high"), DEFAULT_WIDTHS)
    for name in DEFAULT_WIDTHS:
        dflt = widths[name]
        if not hasattr(args, name):
            # 0은 '그 단계를 만들지 않음'이라 환산하지 않는다
            setattr(args, name, max(600, int(round(dflt * factor / 10) * 10))
                    if scaled and dflt else dflt)
    if not hasattr(args, "thumb_width"):
        args.thumb_width = 300      # 썸네일은 화면에 놓이는 크기라 환산하지 않는다
    if scaled:
        print(f"  · 쪽 폭이 A4보다 좁아 해상도 기본값을 {factor * 100:.0f}%로 "
              f"환산했습니다 (DPI는 그대로). 직접 지정하면 그 값을 씁니다.")


def human(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}GB"


def clean_output(out_dir: Path) -> None:
    """출력 폴더를 비운다.

    폴더째 지우려 하면 탐색기로 열어 두었거나 백신·검색 색인이 훑는 중일 때
    '액세스가 거부되었습니다'로 실패한다. 폴더는 그대로 두고 파일만 지우면
    이런 잠금에 걸리지 않으면서 결과는 같다.
    """
    if not out_dir.exists():
        return

    stubborn = []
    for f in sorted(out_dir.rglob("*"), key=lambda p: -len(p.parts)):
        if not f.is_file():
            continue
        for attempt in range(3):
            try:
                f.unlink()
                break
            except PermissionError:
                if attempt == 2:
                    stubborn.append(f)
                else:
                    time.sleep(0.3)

    # 빈 폴더는 정리하되, 지워지지 않아도 어차피 다시 쓸 자리라 넘어간다
    for d in sorted(out_dir.rglob("*"), key=lambda p: -len(p.parts)):
        if d.is_dir():
            try:
                d.rmdir()
            except OSError:
                pass

    if stubborn:
        print(f"  ⚠ 파일 {len(stubborn)}개를 지우지 못해 덮어씁니다 "
              f"(예: {stubborn[0].name}). 해당 폴더를 연 창이 있으면 닫아 주세요.")


def stamp_versions(out_dir: Path) -> None:
    """쪽 그림과 검색 파일의 내용에서 뽑은 짧은 값을 manifest에 적는다.

    뷰어가 이 값을 주소 끝(1.jpg?v=…)에 붙인다. 그림은 브라우저에 1년 저장되므로,
    이것이 없으면 고친 이북을 같은 주소에 올려도 방문자는 옛 그림을 계속 본다.
    시각이 아니라 내용으로 만들어, 바뀌지 않은 쪽은 저장된 그림을 그대로 쓴다.
    그림 없이 뷰어 파일만 있는 폴더면 이미 적힌 값을 그대로 둔다.
    """
    import hashlib
    mf = out_dir / "manifest.json"
    try:
        data = json.loads(mf.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    if "locked" in data or not data.get("pages"):
        return          # 잠긴 이북은 만들 때마다 바뀌는 salt를 쓴다
    fmt = data.get("format", "webp")
    for no, page in enumerate(data["pages"], 1):
        base = out_dir / "pages" / "base" / f"{no}.{fmt}"
        if not base.exists():
            continue
        h = hashlib.sha1(base.read_bytes())
        # 화질 설정만 바꿔 다시 만든 경우도 구별되게 다른 단계의 크기를 섞는다
        for tier in ("thumb", "zoom", "deep"):
            f = out_dir / "pages" / tier / f"{no}.{fmt}"
            h.update(f"{tier}:{f.stat().st_size if f.exists() else 0};".encode())
        page["v"] = h.hexdigest()[:8]
    search = out_dir / "search.json"
    if search.exists():
        data["searchRev"] = hashlib.sha1(search.read_bytes()).hexdigest()[:8]
    mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")


def write_data_js(out_dir: Path) -> str:
    """manifest.json → manifest.js, search.json → search.js. manifest 해시를 돌려준다."""
    import hashlib
    h = ""
    for name, var in (("manifest", "EBOOK_MANIFEST"), ("search", "EBOOK_SEARCH")):
        src = out_dir / f"{name}.json"
        if not src.exists():
            continue
        body = src.read_text(encoding="utf-8").strip()
        # </script> 같은 문자열이 본문에 있어도 외부 .js라 상관없지만,
        # U+2028/2029는 예전 JS 엔진에서 문법 오류라 이스케이프해 둔다.
        body = body.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")
        (out_dir / f"{name}.js").write_text(f"window.{var}={body};\n", encoding="utf-8")
        if name == "manifest":
            h = hashlib.sha1(body.encode("utf-8")).hexdigest()[:8]
    return h


def clean_site_url(url: str | None) -> str:
    """이북이 올라갈 주소를 'https://…/vol1/' 꼴로 다듬는다. 쓸 수 없는 값이면 ""."""
    from urllib.parse import quote, urlsplit
    url = (url or "").strip()
    if not url:
        return ""
    if "://" not in url:
        url = "https://" + url
    try:
        u = urlsplit(url)
    except ValueError:
        return ""
    if u.scheme.lower() not in ("http", "https") or "." not in u.netloc or " " in u.netloc:
        return ""
    path = re.sub(r"/index\.html?$", "/", u.path, flags=re.I)
    return f"{u.scheme.lower()}://{u.netloc}{quote(path, safe='/%:@!$&()*+,;=~-._')}".rstrip("/") + "/"


def is_locked(out_dir: Path) -> bool:
    try:
        return "locked" in json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False


def logo_background(img: "Image.Image") -> str:
    """로고 뒤에 깔 색을 고른다.

    불투명한 그림은 그 바탕색을 이어 쓰고, 투명한 로고는 흰 배경에 둔다.
    흰 글자가 많은 로고는 흰 배경에서 안 보이므로 어두운 배경으로 바꾼다.
    """
    w, h = img.size
    if img.getchannel("A").getextrema()[0] == 255:
        c = [img.getpixel(p) for p in ((0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1))]
        if all(max(p[i] for p in c) - min(p[i] for p in c) <= 12 for i in range(3)):
            return "#%02x%02x%02x" % c[0][:3]
        return "#ffffff"
    small = img.copy()
    small.thumbnail((200, 200))
    px = small.tobytes()
    seen = [px[i:i + 3] for i in range(0, len(px), 4) if px[i + 3] > 128]
    if seen and sum(min(c) > 225 for c in seen) / len(seen) > 0.3:
        return "#17191d"
    return "#ffffff"


def clean_svg(data: bytes) -> bytes:
    """SVG에서 그림만 남기고 크기를 맞춘다. SVG가 아니면 ValueError.

    일러스트레이터 등은 작업 파일 경로나 만든 사람 이름을 함께 적어 두므로, 그림이
    아닌 것(메타데이터·주석·프로그램 전용 값)은 걷어 낸다. 크기가 안 적혔거나 아이콘처럼
    작게 적힌 SVG도 화면에서 제 크기로 보이도록 긴 변을 1200으로 맞춘다.
    """
    import xml.etree.ElementTree as ET
    svg, xlink = "http://www.w3.org/2000/svg", "http://www.w3.org/1999/xlink"
    xml = "http://www.w3.org/XML/1998/namespace"
    ET.register_namespace("", svg)
    ET.register_namespace("xlink", xlink)
    try:
        root = ET.fromstring(data)
    except ET.ParseError as e:
        raise ValueError(str(e))
    if root.tag != f"{{{svg}}}svg":
        raise ValueError("svg가 아닙니다")

    for el in list(root.iter()):
        for kid in list(el):
            name = kid.tag.rpartition("}")
            if name[0] != "{" + svg or name[2] in ("metadata", "script"):
                el.remove(kid)
        for k in list(el.attrib):
            if k.startswith("{") and not k.startswith((f"{{{xlink}}}", f"{{{xml}}}")):
                del el.attrib[k]

    box = [float(v) for v in re.findall(r"-?[\d.]+(?:e-?\d+)?", root.get("viewBox", ""))]
    if len(box) != 4 or box[2] <= 0 or box[3] <= 0:
        size = [re.match(r"\s*([\d.]+)\s*(?:px|pt|mm|cm|in)?\s*$", root.get(k, ""))
                for k in ("width", "height")]
        if not all(size) or not all(float(m[1]) for m in size):
            raise ValueError("크기를 알 수 없습니다")
        box = [0, 0] + [float(m[1]) for m in size]
        root.set("viewBox", " ".join(f"{v:g}" for v in box))
    k = 1200 / max(box[2:])
    root.set("width", f"{box[2] * k:.0f}")
    root.set("height", f"{box[3] * k:.0f}")
    return ET.tostring(root, encoding="utf-8")


def draw_svg(data: bytes) -> "Image.Image":
    """배경색을 고르려고 SVG를 작게 그려 본다. 이북에 들어가는 그림은 아니다.

    일러스트레이터는 색을 <style>의 .st0 {fill:#fff} 꼴로 따로 적는데 MuPDF는 이것을
    읽지 않아 전부 검게 그린다. 그러면 흰 로고를 못 알아보므로 색을 도형에 옮겨 적는다.
    """
    import xml.etree.ElementTree as ET
    root = ET.fromstring(data)
    rules: dict[str, dict] = {}
    for el in root.iter("{http://www.w3.org/2000/svg}style"):
        css = re.sub(r"/\*.*?\*/", "", el.text or "", flags=re.S)
        for names, body in re.findall(r"([^{}]+)\{([^{}]*)\}", css):
            props = dict(re.findall(r"([\w-]+)\s*:\s*([^;]+)", body))
            for n in re.findall(r"\.([\w-]+)\s*(?:,|$)", names.strip()):
                rules.setdefault(n, {}).update(props)
    for el in root.iter():
        props = {}
        for n in el.get("class", "").split():
            props.update(rules.get(n, {}))
        props.update(re.findall(r"([\w-]+)\s*:\s*([^;]+)", el.get("style", "")))
        for k, v in props.items():
            el.set(k, v.strip())
    with fitz.open(stream=ET.tostring(root, encoding="utf-8"), filetype="svg") as doc:
        pix = doc[0].get_pixmap(matrix=fitz.Matrix(.4, .4), alpha=True)
    return Image.frombytes("RGBa", (pix.width, pix.height), pix.samples).convert("RGBA")


def load_logo(path: str) -> dict:
    """시작 로고를 읽어 manifest에 적을 값으로 돌려준다.

    그림을 따로 두지 않고 manifest 안에 통째로 넣는다. 그래야 잠긴 이북에서 로고도 함께
    암호화되고, .svg를 모르는 서버에서도 보인다.
    """
    import base64
    import hashlib
    from PIL import ImageOps
    name = Path(path).name
    try:
        if Path(path).suffix.lower() == ".svg":
            data, mime = clean_svg(Path(path).read_bytes()), "image/svg+xml"
            try:
                bg = logo_background(draw_svg(data))
            except Exception:
                bg = "#ffffff"
        else:
            with Image.open(path) as src:
                img = ImageOps.exif_transpose(src).convert("RGBA")
            box = img.getchannel("A").getbbox()
            if not box:
                raise ValueError("비어 있는 그림")
            img = img.crop(box)         # 둘레의 투명한 여백 때문에 작아 보이지 않게
            img.thumbnail((900, 900), Image.LANCZOS)
            bg = logo_background(img)
            buf = io.BytesIO()
            img.save(buf, "PNG", optimize=True)
            data, mime = buf.getvalue(), "image/png"
    except Exception as e:
        sys.exit(f"로고 그림을 쓸 수 없습니다. SVG·PNG·JPG 파일인지 확인해 주세요: {name} ({e})")
    return {"v": hashlib.sha1(data + bg.encode()).hexdigest()[:8], "bg": bg,
            "src": f"data:{mime};base64," + base64.b64encode(data).decode("ascii")}


# --------------------------------------------------------------------------- #
# 소리 (배경음악 · 넘김 소리 · 읽어주기)
# --------------------------------------------------------------------------- #

AUDIO_EXT = (".mp3", ".m4a", ".wav")


def scrub_mp4(data: bytes) -> bytes:
    """MP4·M4A에 딸린 정보(찍은 곳·기기·만든 사람)를 지운다."""
    out = bytearray(data)

    def scrub(at: int, end: int) -> None:
        # 크기를 바꾸면 소리의 위치 기록이 어긋나므로, 자리는 두고 내용만 0으로 지운다
        while at + 8 <= end:
            size, head = int.from_bytes(out[at:at + 4], "big"), 8
            if size == 1:
                size, head = int.from_bytes(out[at + 8:at + 16], "big"), 16
            size = size or end - at
            if size < head or at + size > end:
                return
            kind = bytes(out[at + 4:at + 8])
            if kind in (b"udta", b"meta", b"uuid"):
                out[at + 4:at + 8] = b"free"
                out[at + head:at + size] = bytes(size - head)
            elif kind in (b"moov", b"trak"):
                scrub(at + head, at + size)
            at += size

    scrub(0, len(out))
    return bytes(out)


def clean_audio(path: Path) -> bytes:
    """소리만 남기고 파일에 딸린 정보(제목·만든 사람·녹음한 곳·앨범 그림)를 지운다."""
    data = path.read_bytes()
    ext = path.suffix.lower()
    if ext == ".mp3":
        while data[:3] == b"ID3" and len(data) > 10:
            size = (data[6] << 21) | (data[7] << 14) | (data[8] << 7) | data[9]
            data = data[10 + size + (10 if data[5] & 0x10 else 0):]
        if data[-128:-125] == b"TAG":
            data = data[:-128]
        data = data.lstrip(b"\0")
        if len(data) < 4 or data[0] != 0xFF or data[1] & 0xE0 != 0xE0:
            raise ValueError("MP3가 아닙니다")
        return data
    if ext == ".wav":
        if data[:4] != b"RIFF" or data[8:12] != b"WAVE":
            raise ValueError("WAV가 아닙니다")
        body, at = b"", 12
        while at + 8 <= len(data):
            size = int.from_bytes(data[at + 4:at + 8], "little")
            if data[at:at + 4] in (b"fmt ", b"fact", b"data"):
                part = data[at + 8:at + 8 + size]
                body += data[at:at + 4] + len(part).to_bytes(4, "little") + part + b"\0" * (len(part) % 2)
            at += 8 + size + size % 2
        return b"RIFF" + (4 + len(body)).to_bytes(4, "little") + b"WAVE" + body
    if data[4:8] != b"ftyp":
        raise ValueError("M4A가 아닙니다")
    at = data.find(b"stsd")
    if at > 0 and b"alac" in data[at:at + 200]:
        raise ValueError("브라우저에서 안 나오는 무손실 형식입니다. MP3로 바꿔 주세요")
    return scrub_mp4(data)


# --------------------------------------------------------------------------- #
# 쪽 위에 넣는 링크 · 영상
# --------------------------------------------------------------------------- #

_YOUTUBE = re.compile(r"(?:youtu\.be/|youtube(?:-nocookie)?\.com/(?:watch\?(?:[^#]*&)?v=|(shorts)/|embed/|live/))"
                      r"([\w-]{11})(?![\w-])", re.I)
LOCKED_VIDEO_MAX = 80 << 20         # 잠긴 이북의 영상은 통째로 받아 풀어야 해서 크면 폰이 버티지 못한다


def load_hotspots(path: str, n_pages: int, locked: bool) -> tuple[list[tuple[int, dict]], dict[str, bytes]]:
    """제조기에서 그린 자리를 읽어 (쪽, 링크) 목록과 넣을 영상 파일을 돌려준다.

    형식: [{"page": 3, "box": [x0, y0, x1, y1], "kind": "link"|"video", "to": "…"}, …]
    video에 "thumb": false를 주면 썸네일 없이 재생 버튼만 얹는다.
    link의 to는 웹 주소나 이 책의 쪽 번호, video의 to는 유튜브 주소나 MP4 파일 경로다.
    """
    spots, media, seen = [], {}, {}
    for h in json.loads(Path(path).read_text(encoding="utf-8-sig")):
        page, to = int(h["page"]), str(h["to"]).strip()
        if not 1 <= page <= n_pages:
            sys.exit(f"이 책은 {n_pages}쪽인데 {page}쪽에 링크·영상이 있습니다.")
        item = {"box": [_n01(float(v)) for v in h["box"]]}
        if h["kind"] == "link":
            if to.isdigit():
                if not 1 <= int(to) <= n_pages:
                    sys.exit(f"{page}쪽 링크가 가리키는 {to}쪽이 없습니다.")
                item["page"] = int(to)
            else:
                if not re.match(r"(https?://|mailto:|tel:)", to, re.I):
                    to = "https://" + to
                if re.search(r"\s", to) or not re.match(r"(https?://[^/]+\.[^/]+|mailto:.+@|tel:[\d+])", to, re.I):
                    sys.exit(f"{page}쪽 링크 주소를 확인해 주세요: {to}")
                item["uri"] = to
        elif m := _YOUTUBE.search(to):
            item["video"] = {"yt": m[2]}
            if m[1]:
                item["video"]["tall"] = 1
            if t := re.search(r"[?&](?:t|start)=(\d+)s?(?:&|$)", to):
                item["video"]["at"] = int(t[1])
        else:
            f = Path(to)
            if f.suffix.lower() != ".mp4":
                sys.exit(f"{page}쪽 영상은 유튜브 주소나 MP4 파일이어야 합니다: {to}")
            if to not in seen:
                seen[to] = _load_video(f, len(seen) + 1, locked, media)
            item["video"] = dict(seen[to])
        if "video" in item and h.get("thumb", True):
            _add_poster(item["video"], Path(to), media)
        spots.append((page, item))
    return spots, media


def _youtube_poster(yt: str, tall: bool) -> bytes | None:
    """유튜브 썸네일. 없는 크기는 404가 오므로 큰 것부터 받아 본다."""
    import urllib.request
    names = ["maxresdefault", "sddefault", "hqdefault"]
    for name in (["oardefault"] if tall else []) + names:
        try:
            req = urllib.request.Request(f"https://i.ytimg.com/vi/{yt}/{name}.jpg",
                                         headers={"User-Agent": "Mozilla/5.0"})
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.read(8 << 20)
        except OSError:
            continue
    return None


def _mp4_poster(f: Path) -> bytes | None:
    """MP4의 한 장면. 윈도우 탐색기가 보여 주는 미리보기 그림을 쓴다."""
    import tempfile
    with tempfile.TemporaryDirectory(prefix="pdf2ebook-") as tmp:
        out = Path(tmp) / "thumb"
        try:
            subprocess.run(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                            str(Path(__file__).parent / "video-thumb.ps1"), "-In", str(f.resolve()), "-Out", str(out)],
                           capture_output=True, timeout=40, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            return out.read_bytes()
        except (OSError, subprocess.SubprocessError):
            return None


def _add_poster(video: dict, f: Path, media: dict[str, bytes]) -> None:
    """영상 자리에 깔 썸네일을 받아 video["poster"]에 적는다. 이북에 넣어 두므로 볼 때 유튜브에 묻지 않는다."""
    import hashlib
    from PIL import Image
    tall = bool(video.get("tall"))
    raw = _youtube_poster(video["yt"], tall) if "yt" in video else _mp4_poster(f)
    try:
        with Image.open(io.BytesIO(raw or b"")) as src:
            im = src.convert("RGB")
    except (OSError, ValueError):
        print("  ⚠ 영상 썸네일을 가져오지 못해 재생 버튼만 넣었습니다. 인터넷 연결을 확인해 주세요."
              if "yt" in video else "  ⚠ MP4에서 썸네일을 뽑지 못해 재생 버튼만 넣었습니다.")
        return
    if "yt" in video:                   # 유튜브가 붙인 검은 띠를 잘라 낸다
        want = 9 / 16 if tall else 16 / 9
        w, h = im.size
        cw, ch = min(w, round(h * want)), min(h, round(w / want))
        im = im.crop(((w - cw) // 2, (h - ch) // 2, (w + cw) // 2, (h + ch) // 2))
    im.thumbnail((1280, 1280))
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=85)
    name = next((k for k, v in media.items() if v == buf.getvalue()), None) \
        or f"p{sum(k[0] == 'p' for k in media) + 1}"
    media[name] = buf.getvalue()
    video["poster"] = {"file": name, "v": hashlib.sha1(media[name]).hexdigest()[:8]}


def _load_video(f: Path, no: int, locked: bool, media: dict[str, bytes]) -> dict:
    import hashlib
    try:
        size = f.stat().st_size
        if locked and size > LOCKED_VIDEO_MAX:
            sys.exit(f"비밀번호를 건 이북에는 {human(LOCKED_VIDEO_MAX)}까지의 영상만 넣을 수 있습니다: {f.name} ({human(size)})")
        data = f.read_bytes()
    except OSError:
        sys.exit(f"영상 파일을 읽을 수 없습니다: {f}")
    if data[4:8] != b"ftyp":
        sys.exit(f"MP4 영상이 아닙니다: {f.name}")
    kinds = b"".join(data[m.end():m.end() + 40] for m in re.finditer(b"stsd", data))
    if not any(k in kinds for k in (b"avc1", b"avc3", b"av01", b"vp09")):       # HEVC·옛 MPEG-4 등
        sys.exit(f"브라우저에서 안 나올 수 있는 영상 형식입니다. H.264 MP4로 바꿔 주세요: {f.name}")
    media[f"v{no}"] = scrub_mp4(data)
    return {"file": f"v{no}", "v": hashlib.sha1(media[f"v{no}"]).hexdigest()[:8]}


def add_missing_posters(out_dir: Path) -> int:
    """썸네일이 없던 때 만든 이북의 유튜브 영상에 썸네일을 넣는다(--viewer-only)."""
    mf = out_dir / "manifest.json"
    data = json.loads(mf.read_text(encoding="utf-8")) if mf.exists() else {}
    if not isinstance(data.get("links"), list):      # 잠긴 이북은 비밀번호 없이 고칠 수 없다
        return 0
    media: dict[str, bytes] = {}
    for item in (i for page in data["links"] for i in page):
        if item.pop("hot", 0) and "yt" in item.get("video", {}) and "poster" not in item["video"]:
            _add_poster(item["video"], Path(), media)
    if media:
        for name, blob in media.items():
            (out_dir / "media").mkdir(exist_ok=True)
            (out_dir / "media" / f"{name}.jpg").write_bytes(blob)
        mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        print(f"  영상 썸네일 {len(media)}개를 넣었습니다")
    return len(media)


def add_media(out_dir: Path, media: dict[str, bytes], key: bytes | None) -> None:
    root = out_dir / "media"
    if root.exists():
        shutil.rmtree(root, ignore_errors=True)
    for no, data in media.items():
        root.mkdir(parents=True, exist_ok=True)
        if key:
            lockbook.seal_bytes(key, f"media/{no}", data, root / f"{no}.js")
        else:
            (root / f"{no}.{'jpg' if no[0] == 'p' else 'mp4'}").write_bytes(data)


def write_previews(doc, plan, folder: Path) -> None:
    """링크·영상 자리를 그릴 때 볼 쪽 그림. 앞쪽부터 한 장씩 만들어 기다리지 않게 한다."""
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "count.txt").write_text(str(len(plan)), encoding="ascii")
    for i, (src, clip) in enumerate(plan, 1):
        rect = plan_rect(doc, src, clip)
        z = min(1000 / rect.width, 1200 / rect.height)
        pix = doc[src].get_pixmap(matrix=fitz.Matrix(z, z), clip=rect, alpha=False)
        tmp = folder / f"{i}.tmp"
        tmp.write_bytes(pix.tobytes("png"))
        tmp.replace(folder / f"{i}.png")        # 다 쓴 뒤에 이름을 붙여야 반쪽 그림을 읽지 않는다


def find_recordings(folder: Path, n_pages: int) -> dict[int, Path]:
    """녹음 폴더에서 쪽마다 파일을 찾는다. 파일 이름의 마지막 숫자가 쪽 번호다."""
    found: dict[int, Path] = {}
    for f in sorted(folder.iterdir()) if folder.is_dir() else []:
        if f.suffix.lower() not in AUDIO_EXT:
            continue
        nums = re.findall(r"\d+", f.stem)
        if not nums:
            sys.exit(f"녹음 파일 이름에 쪽 번호를 넣어 주세요. 예) 03.mp3: {f.name}")
        p = int(nums[-1])
        if not 1 <= p <= n_pages:
            sys.exit(f"이 책은 {n_pages}쪽인데 {p}쪽 녹음이 있습니다: {f.name}")
        if p in found:
            sys.exit(f"{p}쪽 녹음이 두 개입니다: {found[p].name}, {f.name}")
        found[p] = f
    if not found:
        sys.exit("녹음 폴더에 소리 파일(MP3·M4A·WAV)이 없습니다.")
    return found


def load_sound(args: argparse.Namespace, n_pages: int) -> dict[str, tuple[str, bytes]]:
    """넣을 소리를 모두 읽는다. 오래 걸리는 그림 작업 전에 불러 잘못된 파일을 먼저 알린다."""
    want = {}
    if args.bgm:
        want["bgm"] = Path(args.bgm)
    if args.read_dir:
        want.update({f"read/{p}": f for p, f in find_recordings(Path(args.read_dir), n_pages).items()})
    out = {}
    for key, f in want.items():
        try:
            if f.suffix.lower() not in AUDIO_EXT:
                raise ValueError("MP3·M4A·WAV만 됩니다")
            out[key] = (f.suffix.lower()[1:], clean_audio(f))
        except (OSError, ValueError) as e:
            sys.exit(f"소리 파일을 쓸 수 없습니다: {f.name} ({e})")
    return out


def add_sound(out_dir: Path, files: dict, args: argparse.Namespace, key: bytes | None) -> dict | None:
    """소리 파일을 sound/ 에 넣고 manifest에 적을 내용을 돌려준다. 잠긴 이북이면 소리도 잠근다."""
    import hashlib
    root = out_dir / "sound"
    if root.exists():
        shutil.rmtree(root, ignore_errors=True)
    info: dict = {}
    pages: dict = {}
    for name, (ext, data) in files.items():
        dst = root / f"{name}.{ext}"
        dst.parent.mkdir(parents=True, exist_ok=True)
        if key:
            lockbook.seal_bytes(key, f"sound/{name}", data, dst.with_suffix(".js"))
        else:
            dst.write_bytes(data)
        one = {"ext": ext, "v": hashlib.sha1(data).hexdigest()[:8]}
        if name == "bgm":
            info["bgm"] = one
        else:
            pages[name.split("/")[1]] = one
    if args.flip_sound:
        info["flip"] = True
    if pages:
        info["read"] = {"pages": pages}
    elif args.read_aloud:
        info["read"] = {}
    return info or None


def ensure_share_image(out_dir: Path, fmt: str) -> bool:
    """공유 미리보기 그림(share.jpg)이 없으면 표지로 만든다. 있으면 True.

    이미 있는 share.jpg는 건드리지 않는다. 자동으로 잘린 자리가 마음에 안 들어
    손으로 만든 그림을 넣어 둔 것일 수 있다. 실패해도 이북 자체는 멀쩡하므로
    멈추지 않고, 예전처럼 표지 그림을 그대로 건다.
    """
    dst = out_dir / share_image.SHARE_NAME
    if dst.exists():
        return True
    # 제목 둘레만 당겨 자르므로 큰 그림(zoom)에서 떠야 흐려지지 않는다
    for tier in ("zoom", "base"):
        src = out_dir / "pages" / tier / f"1.{fmt}"
        if not src.exists():
            continue
        try:
            with Image.open(src) as img:
                share_image.make_share(img, dst)
            return True
        except Exception as e:
            dst.unlink(missing_ok=True)
            print(f"  ⚠ 공유 그림을 만들지 못해 표지를 그대로 씁니다: {e}")
            return False
    return False


def copy_viewer(out_dir: Path, title: str | None = None,
                fmt: str | None = None, site_url: str | None = None) -> str:
    """뷰어 파일을 출력 폴더로 복사하고, 캐시 무효화용 버전 스탬프를 찍는다.

    viewer.js/css가 바뀌면 index.html이 참조하는 주소(`viewer.js?v=…`)도 함께
    바뀌므로, 방문자 브라우저가 옛 버전을 계속 쓰는 일이 없다. 내용이 그대로면
    해시도 그대로라 불필요한 재다운로드도 일어나지 않는다.

    제목은 index.html에 직접 박아 넣는다. 자바스크립트로만 넣으면 카카오톡·
    페이스북 같은 곳에 링크를 공유할 때 미리보기에 제목이 뜨지 않는다.

    이미지 확장자도 마찬가지다. 쪽 이미지는 뷰어가 manifest의 format을 보고
    불러오지만, 파비콘(과 share.jpg를 못 만들었을 때의 og:image)은 브라우저·SNS가 html만 읽고 바로 가져가므로
    실제 확장자로 바꿔 두지 않으면 공유 미리보기와 탭 아이콘이 깨진다.

    og:image는 https://로 시작하는 전체 주소여야 카카오톡 등에서 확실히 뜬다.
    올릴 주소를 알 때만 채울 수 있고, 모르면 상대경로로 남는다.
    """
    import hashlib
    from html import escape

    viewer_src = Path(__file__).parent / "viewer"
    missing = [f for f in VIEWER_FILES if not (viewer_src / f).exists()]
    if missing:
        sys.exit(f"뷰어 파일이 없습니다: {', '.join(missing)} (위치: {viewer_src})")

    out_dir.mkdir(parents=True, exist_ok=True)

    # 제목·형식을 따로 받지 못했으면 이미 만들어 둔 manifest에서 가져온다
    if title is None or fmt is None or site_url is None:
        mf = out_dir / "manifest.json"
        if mf.exists():
            try:
                data = json.loads(mf.read_text(encoding="utf-8"))
            except (ValueError, OSError):
                data = {}
            if title is None:
                title = data.get("title")
            if fmt is None:
                fmt = data.get("format")
            if site_url is None:
                site_url = data.get("siteUrl")
    fmt = fmt or "webp"

    # manifest.json·search.json을 <script>로 읽히는 .js로도 써 둔다.
    # 브라우저는 file://(더블클릭)에서 fetch를 막고, 일부 서버는 .json을 막거나
    # 모르는 형식으로 404를 낸다. .js는 둘 다 통과한다. json은 retitle·mail-html이
    # 읽으므로 원본으로 그대로 둔다.
    stamp_versions(out_dir)
    js_hash = write_data_js(out_dir)

    digest = hashlib.sha1()
    for f in ("viewer.css", "viewer.js"):
        digest.update((viewer_src / f).read_bytes())
    version = digest.hexdigest()[:8]

    html = (viewer_src / "index.html").read_text(encoding="utf-8")
    og_image = ('<meta property="og:image" content="./share.jpg">\n'
                '<meta property="og:image:width" content="1200">\n'
                '<meta property="og:image:height" content="600">\n')
    if is_locked(out_dir):
        # 표지도 암호화되어 있어 공유 미리보기 그림과 탭 아이콘으로 쓸 수 없다
        html = (html.replace(og_image, "")
                    .replace('<link rel="icon" href="./pages/thumb/1.webp">',
                             '<link rel="icon" href="data:,">'))
    elif not ensure_share_image(out_dir, fmt):
        html = html.replace(
            og_image, '<meta property="og:image" content="./pages/base/1.webp">\n')
    html = (html.replace('href="./viewer.css"', f'href="./viewer.css?v={version}"')
                .replace('src="./viewer.js"',   f'src="./viewer.js?v={version}"')
                .replace('src="./manifest.js"', f'src="./manifest.js?v={js_hash}"'))
    if fmt != "webp":
        html = (html.replace("./pages/base/1.webp",  f"./pages/base/1.{fmt}")
                    .replace("./pages/thumb/1.webp", f"./pages/thumb/1.{fmt}"))
    if title:
        safe = escape(title, quote=True)
        html = (html.replace("<title>이북</title>", f"<title>{safe}</title>")
                    .replace('<meta property="og:title" content="이북">',
                             f'<meta property="og:title" content="{safe}">'))
    site_url = clean_site_url(site_url)
    if site_url:
        safe_url = escape(site_url, quote=True)
        html = html.replace('<meta property="og:image" content="./',
                            f'<meta property="og:url" content="{safe_url}">\n'
                            f'<meta property="og:image" content="{safe_url}')
    (out_dir / "index.html").write_text(html, encoding="utf-8")

    for f in VIEWER_FILES:
        if f != "index.html":
            shutil.copy2(viewer_src / f, out_dir / f)
    for f in EXTRA_FILES:
        if (viewer_src / f).exists():
            shutil.copy2(viewer_src / f, out_dir / f)
    return version


def build(args: argparse.Namespace) -> int:
    if args.viewer_only:
        out_dir = Path(args.out).resolve()
        new_posters = add_missing_posters(out_dir)

        # --title을 같이 주면 제목만 바꾼다. 제목은 manifest.json에 들어 있어서
        # 예전에는 오타 하나 고치려고 전체를 다시 렌더링해야 했다.
        changed_title = None
        if args.deploy_url:
            mf = out_dir / "manifest.json"
            if not mf.exists():
                sys.exit(f"manifest.json이 없습니다: {mf}")
            data = json.loads(mf.read_text(encoding="utf-8"))
            data["siteUrl"] = args.deploy_url
            mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                          encoding="utf-8")
            print(f"  올릴 주소: {args.deploy_url}")
        if args.title:
            mf = out_dir / "manifest.json"
            if not mf.exists():
                sys.exit(f"manifest.json이 없습니다: {mf}\n"
                         f"제목만 바꾸려면 이미 변환된 폴더를 지정해야 합니다.")
            data = json.loads(mf.read_text(encoding="utf-8"))
            old = data.get("title", "")
            data["title"] = args.title
            mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                          encoding="utf-8")
            changed_title = args.title
            print(f"  제목 변경: {old!r} → {args.title!r}")

        if args.view:
            mf = out_dir / "manifest.json"
            if not mf.exists():
                sys.exit(f"manifest.json이 없습니다: {mf}")
            data = json.loads(mf.read_text(encoding="utf-8"))
            data.pop("view", None)
            if args.view == "slide":
                data["view"] = "slide"
            mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                          encoding="utf-8")
            print(f"  보기 방식: {args.view}")

        if args.logo is not None:       # 빈 값이면 로고를 뺀다
            mf = out_dir / "manifest.json"
            if not mf.exists():
                sys.exit(f"manifest.json이 없습니다: {mf}")
            data = json.loads(mf.read_text(encoding="utf-8"))
            if "locked" in data:
                sys.exit("비밀번호를 건 이북은 로고만 따로 바꿀 수 없습니다. 이북을 다시 만들어 주세요.")
            data.pop("logo", None)
            if args.logo:
                data["logo"] = load_logo(args.logo)
            mf.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                          encoding="utf-8")
            print(f"  시작 로고: {'넣음' if args.logo else '뺌'}")

        had_share = (out_dir / share_image.SHARE_NAME).exists()
        version = copy_viewer(out_dir, changed_title)
        extra = ("" if had_share or not (out_dir / share_image.SHARE_NAME).exists()
                 else "\n  공유 그림 share.jpg도 새로 만들었으니 함께 올려 주세요.")
        if new_posters:
            extra += "\n  영상 썸네일이 들어 있는 media 폴더도 함께 올려 주세요."
        print(f"✓ 뷰어 파일만 갱신했습니다 (버전 {version}) → {out_dir}")
        # 제목만 바꿔도 뷰어가 새 버전으로 갈릴 수 있다. 세 파일만 올리면 서버의 옛
        # viewer.js가 새 버전 이름으로 저장돼 버리므로 늘 다섯 개를 함께 올리게 한다.
        print("  index.html · viewer.css · viewer.js · manifest.js · manifest.json 다섯 파일을 서버에 덮어쓰세요." + extra)
        return 0

    pdf_path = Path(args.pdf).resolve()
    if not pdf_path.exists():
        sys.exit(f"PDF를 찾을 수 없습니다: {pdf_path}")

    out_dir = Path(args.out).resolve()
    pages_dir = out_dir / "pages"
    logo = load_logo(args.logo) if args.logo else None

    doc = fitz.open(pdf_path)
    n_src = doc.page_count
    if n_src == 0:
        sys.exit("페이지가 없는 PDF입니다.")

    # 한 장에 여러 쪽이 들어 있는 PDF(리플렛·스프레드)를 쪽 단위로 풀어낸다
    if args.split_spreads:
        cols = 2
        plan, trimmed = build_spread_plan(doc, args.rtl, not args.no_trim)
    else:
        cols = args.split or 1
        plan, trimmed = build_page_plan(doc, cols, args.split_order, args.rtl,
                                        not args.no_trim)
    # 인쇄용 표지는 [뒤표지|앞표지]가 한 판이라, 낱장으로 내보내면 뒤표지가 맨 앞에 온다.
    # 그대로 두면 표지가 안 보일 뿐 아니라 펼침면 좌우 짝도 전부 한 쪽씩 밀린다.
    if args.back_first:
        plan = plan[1:] + plan[:1]
        print("  첫 장(뒤표지)을 맨 뒤로 옮겼습니다")
    n_pages = len(plan)

    if args.read_toc is not None:
        pages = []
        for a, b in re.findall(r"(\d+)(?:\s*[-~–]\s*(\d+))?", args.read_toc):
            pages += range(int(a), min(int(b or a), int(a) + 20) + 1)
        try:
            text = toc_reader.read_toc(doc, plan, plan_rect, pages or None)
        except toc_reader.OcrError as e:
            sys.exit(str(e))
        Path(args.out).write_text(text, encoding="utf-8")
        return 0

    if args.page_previews:
        write_previews(doc, plan, Path(args.out))
        return 0

    sounds = load_sound(args, n_pages)
    spots, media = load_hotspots(args.hotspots, n_pages, bool(args.password)) if args.hotspots else ([], {})

    # 원본 쪽 → 그 쪽이 처음 나오는 출력 쪽 (목차·쪽이동 링크를 옮길 때 쓴다)
    src_to_out: dict[int, int] = {}
    for out_no, (src, _) in enumerate(plan, 1):
        src_to_out.setdefault(src, out_no)

    # 아트보드가 이미 읽는 순서(1|2, 3|4 …)라면 자른 쪽들은 원래 짝대로 붙어야
    # 디자인이 이어진다. 그래서 이 경우에만 처음부터 두 쪽씩 펼친다.
    if args.spread_start is None and args.split_spreads:
        args.spread_start = spread_start_for(plan)
    elif args.spread_start is None:
        reading = (args.split_order or "reading").strip().lower() == "reading"
        # 뒤표지를 뒤로 보냈으면 이제 1쪽이 앞표지이므로 혼자 선다
        args.spread_start = 0 if (cols == 2 and reading and not args.back_first) else 1

    # doc.close() 이후에는 page 객체를 쓸 수 없으므로 필요한 치수를 먼저 확보한다
    r0 = plan_rect(doc, *plan[0])
    page_w_pt, page_h_pt = r0.width, r0.height
    page_in = page_w_pt / 72.0
    resolve_widths(args, page_in, cols)

    # 품질은 형식마다 체감이 달라, 적어 주지 않았을 때만 형식에 맞춰 채운다.
    # JPEG는 같은 숫자에서 WebP보다 무디게 나오므로 조금 올려 잡는다.
    # (PNG는 무손실이라 이 값을 쓰지 않는다.)
    if args.quality is None:
        args.quality = 82 if args.format == "webp" else MODES[args.mode]["quality"]
    if args.thumb_quality is None:
        args.thumb_quality = 72 if args.format == "webp" else 80

    if args.format == "auto":
        print("  지면 성격 확인 중...", end="", flush=True)
        args.format = choose_format(pdf_path, plan, args.base_width, args.quality)
        why = ("글자·도형 위주라 PNG가 더 선명하면서 더 작습니다"
               if args.format == "png" else
               "사진이 많아 PNG는 너무 커집니다")
        print(f" {args.format.upper()} 선택 ({why})")

    if args.jobs <= 0:
        import os
        args.jobs = max(1, min(8, (os.cpu_count() or 4)))
        # 5200px 단계는 한 장을 펼치는 데만 100MB 넘게 쓴다. 워커를 그대로 두면
        # 메모리를 다 먹으므로 줄인다.
        if args.deep_width >= 4000:
            args.jobs = max(1, min(4, args.jobs))
    # 큰 단계부터 렌더링해야 워커마다 메모리 최대치를 일찍 찍고 안정된다
    tiers = {}
    if args.deep_width > 0:
        tiers["deep"] = (args.deep_width, args.quality)
    tiers["zoom"] = (args.zoom_width, args.quality)
    tiers["base"] = (args.base_width, args.quality)
    tiers["thumb"] = (args.thumb_width, args.thumb_quality)

    # 세로로 길쭉한 쪽(리플렛 한 칸 등)은 형식이 담을 수 있는 높이를 넘길 수 있다
    aspect = page_h_pt / page_w_pt
    max_px = FMT_MAX_PX.get(args.format, WEBP_MAX_PX)
    for tier, (w, q) in list(tiers.items()):
        if w * aspect > max_px:
            w2 = int(max_px / aspect)
            print(f"  ⚠ {tier} 단계가 {args.format.upper()} 한계({max_px}px)를 넘어 "
                  f"{w}px → {w2}px로 줄였습니다.")
            tiers[tier] = (w2, q)

    print(f"입력   : {pdf_path.name}")
    print(f"모드   : {MODE_LABEL[args.mode]}")
    size = (f"판형 {page_w_pt / 72 * 25.4:.0f}×{page_h_pt / 72 * 25.4:.0f}mm")
    if cols > 1:
        note = "재단여백 떼고 " if trimmed else ""
        how = (f"양면 {n_pages - n_src}장만 반으로" if args.split_spreads
               else f"한 장을 {cols}등분")
        print(f"페이지 : {n_src}장 → {n_pages}쪽 ({note}{how})"
              f"  |  쪽 {size}")
    else:
        print(f"페이지 : {n_pages}쪽  |  "
              f"{'재단여백 뗀 ' if trimmed else ''}{size}")
    for tier, (w, q) in tiers.items():
        # PNG는 무손실이라 품질 숫자가 없다
        qtxt = "무손실" if args.format == "png" else f"q{q}"
        print(f"  {tier:<6} {w:>5}px  ({w / page_in:>3.0f} DPI)  {args.format} {qtxt}")
    print(f"출력   : {out_dir}")
    print()

    if args.clean:
        clean_output(out_dir)
    for tier in tiers:
        (pages_dir / tier).mkdir(parents=True, exist_ok=True)

    # --- 페이지 렌더링 (병렬) ---
    jobs = [(str(pdf_path), i + 1, src, clip, str(pages_dir), tiers,
             args.format, not args.no_sharpen)
            for i, (src, clip) in enumerate(plan)]
    worker, key, salt = render_one, None, b""
    if args.password:
        import os
        salt = os.urandom(16)
        key = lockbook.derive_key(args.password, salt)
        worker, jobs = render_locked, [(j, key) for j in jobs]
        print("  비밀번호 잠금: 켜짐")
    results: list[dict | None] = [None] * n_pages
    t0 = time.time()
    done = 0

    with futures.ProcessPoolExecutor(max_workers=args.jobs) as pool:
        for res in pool.map(worker, jobs):
            results[res["page"] - 1] = res
            done += 1
            pct = done / n_pages
            bar = "█" * int(pct * 30) + "·" * (30 - int(pct * 30))
            elapsed = time.time() - t0
            eta = elapsed / done * (n_pages - done)
            print(f"\r  렌더링 [{bar}] {done}/{n_pages}  "
                  f"경과 {elapsed:.0f}초  남은시간 {eta:.0f}초 ", end="", flush=True)
    print(f"\r  렌더링 [{'█' * 30}] {n_pages}/{n_pages}  "
          f"완료 ({time.time() - t0:.0f}초){' ' * 20}")

    # --- 부가 데이터 ---
    print("  텍스트·링크·목차 추출 중...", end="", flush=True)
    search_index = extract_search_index(doc, plan)
    links = extract_links(doc, plan, src_to_out)
    n_words = sum(len(p["words"]) for p in search_index)
    n_links = sum(len(p) for p in links)

    dropped = 0
    toc = []
    if args.toc_text:
        toc = toc_reader.parse_toc_text(
            Path(args.toc_text).read_text(encoding="utf-8-sig"), n_pages)
    if toc:
        print(f" 단어 {n_words:,}개 / 링크 {n_links}개 / 목차 {len(toc)}항목 (직접 입력)")
    elif args.toc_csv:
        csv_path = Path(args.toc_csv)
        if not csv_path.exists():
            sys.exit(f"목차 CSV를 찾을 수 없습니다: {csv_path}")
        toc = load_toc_csv(csv_path, n_pages)
        print(f" 단어 {n_words:,}개 / 링크 {n_links}개 / 목차 {len(toc)}항목 (CSV)")
    else:
        toc, dropped = extract_toc(doc, args.keep_file_bookmarks)
        # 북마크의 쪽 번호는 원본 기준이라, 분할·재배열했으면 옮겨 줘야 한다
        if cols > 1 or args.back_first:
            for t in toc:
                t["page"] = src_to_out.get(t["page"] - 1, 1)
            toc.sort(key=lambda t: t["page"])
        print(f" 단어 {n_words:,}개 / 링크 {n_links}개 / 목차 {len(toc)}항목")
        # 북마크가 없거나 부실하면 PDF 안의 목차 페이지를 읽어 목차를 만든다.
        # 합본 PDF는 '○○ 44-49낱장'처럼 확장자 없는 작업용 이름이 한두 개 걸러지지
        # 않고 남는데, 그것을 진짜 목차로 믿으면 이 단계를 통째로 건너뛰게 된다.
        if not args.keep_file_bookmarks and (dropped or len(toc) < 3):
            found, toc_out, clicks = detect_toc_page(doc, plan, search_index, n_pages)
            if len(found) > len(toc):
                if toc:
                    print(f"  북마크 {len(toc)}개는 목차로 보기 어려워 쓰지 않았습니다: "
                          + ", ".join(t["title"] for t in toc[:5]))
                toc = found
                print(f"  목차 페이지({toc_out + 1}쪽)에서 목차 {len(toc)}항목을 읽었습니다")
                # 이미 링크가 걸린 목차 페이지는 그대로 둔다
                for at, boxes in clicks.items():
                    if not any("page" in l for l in links[at]):
                        links[at].extend(boxes)

            elif dropped and 0 < len(toc) < 3:
                print("  ⚠ 합본 PDF에 남은 작업용 북마크로 보여 목차에서 뺐습니다: "
                      + ", ".join(t["title"] for t in toc))
                toc = []

    if dropped:
        print(f"  ⚠ 파일명으로 된 북마크 {dropped}개를 목차에서 제외했습니다 "
              f"(합본 PDF의 자동 생성 북마크). 그대로 쓰려면 --keep-file-bookmarks")
    if not toc:
        print("  ⚠ 목차 정보가 없습니다. --toc-csv toc.csv 로 직접 지정할 수 있습니다 "
              "(형식: 쪽번호,제목[,단계])")

    meta = doc.metadata or {}
    title = args.title or meta.get("title") or pdf_path.stem
    doc.close()

    # --- manifest ---
    manifest = {
        "title": title,
        "pageCount": n_pages,
        "format": args.format,
        "aspect": round(page_h_pt / page_w_pt, 6),
        "tiers": {t: {"width": results[0]["files"][t]["w"],
                      "height": results[0]["files"][t]["h"]} for t in tiers},
        "spreadStart": args.spread_start,
        "rtl": args.rtl,
        "toc": toc,
        "links": links,
        "siteUrl": args.deploy_url or "",
        "pages": [{"w": r["files"]["base"]["w"], "h": r["files"]["base"]["h"]}
                  for r in results],
    }
    for page, item in spots:
        links[page - 1].append(item)
    add_media(out_dir, media, key)
    if spots:
        print(f"  직접 넣은 링크·영상: {len(spots)}개")
    sound = add_sound(out_dir, sounds, args, key)
    if sound:
        manifest["sound"] = sound
        print("  소리: " + ", ".join(n for k, n in (("bgm", "배경음악"), ("flip", "넘김 소리"), ("read", "읽어주기")) if k in sound))
        if sound.get("read") == {}:
            blank = sum(not p["words"] for p in search_index)
            if blank * 2 > n_pages:     # 글자를 윤곽선으로 바꾼 PDF
                print(f"  읽을글자없음: {blank}/{n_pages}")
    if logo:
        manifest["logo"] = logo         # 잠글 때 함께 암호화되도록 잠그기 전에 넣는다
    if key:
        # 밖에서 읽히는 것은 제목·형식·올릴 주소뿐이다. 목차·링크·본문은 암호문 안에 있다.
        manifest = {
            "title": title, "format": args.format, "siteUrl": manifest["siteUrl"],
            "locked": {"v": 1, "iterations": lockbook.ITERATIONS, "salt": salt.hex(),
                       "data": lockbook.seal_json(key, "manifest", manifest)},
        }
        search_index = {"data": lockbook.seal_json(key, "search", search_index)}
        # 예전에 잠그지 않고 만든 그림이 지워지지 않고 남았으면 그대로 새어 나간다
        expected = {pages_dir / t / f"{i}.js"
                    for t in tiers for i in range(1, n_pages + 1)}
        stray = [f for f in pages_dir.rglob("*") if f.is_file() and f not in expected]
        if stray:
            sys.exit(f"잠기지 않은 예전 파일이 남아 있어 중단했습니다: {stray[0]}\n"
                     f"폴더를 연 창을 닫고 다시 시도하거나, 폴더 이름을 바꿔 주세요.")
    if args.view == "slide":
        manifest["view"] = "slide"      # 잠긴 이북에서도 겉에 적는다 (viewer.js askPassword)
    (out_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    (out_dir / "search.json").write_text(
        json.dumps(search_index, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    # --- 뷰어 복사 ---
    # 새로 만들 때는 표지가 바뀌었을 수 있으니 예전 공유 그림을 치우고 다시 뜬다.
    # 잠긴 이북에 예전 표지가 남아 새어 나가는 일도 막는다.
    (out_dir / share_image.SHARE_NAME).unlink(missing_ok=True)
    copy_viewer(out_dir, title, args.format, args.deploy_url or "")
    if not args.deploy_url and not key:
        print("  ⚠ 올릴 주소를 적지 않아, 링크를 공유할 때 표지 그림이 안 뜰 수 있습니다.")

    # --- 결과 요약 ---
    print()
    totals = {t: sum(r["files"][t]["bytes"] for r in results) for t in tiers}
    grand = sum(totals.values())
    print("  단계별 용량")
    for t in ("thumb", "base", "zoom", "deep"):
        if t not in totals:
            continue
        avg = totals[t] / n_pages
        note = "  ← 크게 확대할 때만 내려받음" if t == "deep" else ""
        print(f"    {t:<6} {human(totals[t]):>9}   (장당 평균 {human(avg)}){note}")
    print(f"    {'합계':<6} {human(grand):>9}")
    if args.zip:
        print("  배포용 ZIP 생성 중...", end="", flush=True)
        zip_path = make_package(out_dir, title, n_pages,
                                args.deploy_path or "", args.deploy_url or "",
                                args.format, bool(key))
        print(f" {human(zip_path.stat().st_size)} → {zip_path.name}")
        if args.deploy_path and args.deploy_url:
            print("    이 ZIP 하나만 퍼블리셔에게 전달하면 됩니다 (배포요청서 포함).")
        else:
            print(f"    ZIP과 함께 '{out_dir.name}_배포요청서.md'의 빈칸을 채워 보내세요.")
            print("    또는 --deploy-path / --deploy-url 을 주면 ZIP 하나로 끝납니다.")

    print()
    print(f"✓ 완료 → {out_dir}")
    print(f"  로컬 확인:  python -m http.server 8000 --bind 127.0.0.1 --directory \"{out_dir}\"")
    print(f"              http://localhost:8000/")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(
        prog="pdf2ebook",
        description="PDF를 고화질 정적 웹 이북(플립북)으로 변환합니다.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    ap.add_argument("pdf", nargs="?", help="입력 PDF 경로")
    ap.add_argument("-o", "--out", required=True, help="출력 폴더")
    ap.add_argument("-t", "--title", help="이북 제목 (미지정 시 PDF 메타데이터/파일명)")

    # 기본값은 SUPPRESS로 둔다. 직접 지정했는지를 구분해야, 좁은 쪽에서만
    # 기본값을 환산하고(resolve_widths) 적어 준 값은 그대로 존중할 수 있다.
    g = ap.add_argument_group("해상도")
    g.add_argument("--mode", choices=tuple(MODES), default="high",
                   help="화질 모드. light=예전 구매 이북과 비슷한 용량(약 1/5), "
                        "medium=deep 단계만 빼서 약 1/3, high=가장 선명. "
                        "아래 폭·품질을 직접 적으면 그 값이 우선")
    g.add_argument("--base-width", type=int, default=argparse.SUPPRESS,
                   help="기본 표시용 가로 픽셀 (기본 1700)")
    g.add_argument("--zoom-width", type=int, default=argparse.SUPPRESS,
                   help="확대용 가로 픽셀 (기본 2600)")
    g.add_argument("--deep-width", type=int, default=argparse.SUPPRESS,
                   help="크게 확대할 때 쓰는 가로 픽셀, 0이면 이 단계를 만들지 않음 (기본 5200)")
    g.add_argument("--thumb-width", type=int, default=argparse.SUPPRESS,
                   help="썸네일 가로 픽셀 (기본 300)")

    g = ap.add_argument_group("이미지")
    g.add_argument("--format", choices=("auto", "png", "jpg", "webp", "jpeg"),
                   default="auto",
                   help="출력 이미지 형식. auto=지면을 몇 장 구워 보고 png/jpg 중 "
                        "고른다(기본), png=무손실이라 글자가 가장 선명, "
                        "jpg=사진 많은 지면에서 작다, "
                        "webp=가장 작지만 서버에 .webp MIME 설정이 필요하다")
    # 같은 숫자라도 JPEG가 WebP보다 눈에 띄게 무디다. 적어 주지 않았을 때만
    # 형식에 맞는 값으로 채운다(아래 build 참고).
    g.add_argument("--quality", type=int, default=None,
                   help="base/zoom 품질 (기본 webp 82 · jpg 88)")
    g.add_argument("--thumb-quality", type=int, default=None,
                   help="썸네일 품질 (기본 webp 72 · jpg 80)")
    g.add_argument("--no-sharpen", action="store_true",
                   help="썸네일 선명도 보정 끄기")

    g = ap.add_argument_group("레이아웃")
    g.add_argument("--split", nargs="?", type=int, const=2, default=None,
                   metavar="N",
                   help="한 장에 여러 쪽이 들어 있는 PDF(리플렛 등)를 세로로 N등분해 "
                        "쪽 단위로 만든다.  값을 생략하면 2등분")
    g.add_argument("--split-spreads", action="store_true",
                   help="두 쪽이 한 장으로 붙은 양면 원고를 한 쪽씩 나눈다. "
                        "낱장으로 들어 있는 표지 등은 자르지 않는다")
    g.add_argument("--split-order", metavar="ORDER",
                   help="--split 이후의 쪽 순서.  reading=자른 그대로(기본), "
                        "saddle=중철 배열 풀기(2등분 전용), 또는 왼쪽 칸부터 차례로 "
                        "그 칸이 몇 쪽인지 나열 (예: \"6,7,8,1,2,3,4,5\")")
    g.add_argument("--back-first", action="store_true",
                   help="PDF 첫 장이 뒤표지일 때, 그 장을 맨 뒤로 보낸다")
    g.add_argument("--no-trim", action="store_true",
                   help="재단여백(TrimBox 바깥 3mm 등)을 떼지 않고 그대로 쓴다")
    g.add_argument("--spread-start", type=int, default=None, choices=(0, 1),
                   help="1이면 1쪽을 표지로 단독 표시, 0이면 처음부터 두 쪽씩 "
                        "(기본: --split --split-order reading 이면 0, 그 외 1)")
    g.add_argument("--view", choices=("flip", "slide"), default=None,
                   help="flip=책장을 넘기는 펼침 보기(기본), slide=PC에서도 한 쪽씩 "
                        "옆으로 밀어 넘기기(가로로 넓은 책). --viewer-only 와 함께 쓰면 "
                        "이미 만든 이북의 보기 방식만 바꾼다")
    g.add_argument("--rtl", action="store_true",
                   help="우철(오른쪽에서 왼쪽으로 넘김)")

    g = ap.add_argument_group("목차")
    g.add_argument("--toc-csv",
                   help="목차를 직접 지정하는 CSV (형식: 쪽번호,제목[,단계])")
    g.add_argument("--toc-text",
                   help="목차를 적은 글자 파일. 한 줄에 '쪽번호 제목', "
                        "숫자로 시작하지 않는 줄은 묶음 이름")
    g.add_argument("--read-toc", nargs="?", const="", default=None, metavar="쪽",
                   help="이북을 만들지 않고 목차 페이지만 읽어 --out 파일에 적는다. "
                        "쪽(예: 4-5)을 생략하면 앞쪽에서 찾는다")
    g.add_argument("--keep-file-bookmarks", action="store_true",
                   help="파일명 형태의 자동 생성 북마크도 목차에 포함")

    g = ap.add_argument_group("꾸미기")
    g.add_argument("--logo", metavar="그림",
                   help="이북을 열 때 잠깐 보여 줄 로고(SVG·PNG·JPG). --viewer-only 와 함께 쓰면 "
                        "이미 만든 이북에 넣고, 빈 값(\"\")이면 뺀다")

    g.add_argument("--hotspots", metavar="파일",
                   help="쪽 위에 넣을 링크·영상 목록(JSON). 형식은 load_hotspots 설명")
    g.add_argument("--page-previews", action="store_true",
                   help="이북을 만들지 않고 쪽 그림만 --out 폴더에 만든다 (제조기 화면용)")

    g = ap.add_argument_group("소리 (보는 사람이 각각 끌 수 있다)")
    g.add_argument("--bgm", metavar="파일", help="배경음악(MP3·M4A·WAV). 되풀이해서 나온다")
    g.add_argument("--flip-sound", action="store_true", help="책장을 넘길 때 종이 소리")
    g.add_argument("--read-aloud", action="store_true",
                   help="읽어주기: 보는 사람 기기의 음성으로 본문을 읽는다")
    g.add_argument("--read-dir", metavar="폴더",
                   help="읽어주기: 쪽마다 녹음한 파일로 읽는다 (파일 이름의 마지막 숫자가 쪽 번호)")

    g = ap.add_argument_group("기타")
    g.add_argument("--zip", action="store_true",
                   help="퍼블리셔에게 넘길 배포용 ZIP(결과물+배포요청서)까지 생성")
    g.add_argument("--deploy-path",
                   help="배포요청서에 채워 넣을 서버 업로드 경로 "
                        "(예: /public_html/ebook/vol1/)")
    g.add_argument("--deploy-url",
                   help="이북이 올라갈 최종 접속 주소. 공유 미리보기 그림 주소와 "
                        "배포요청서에 들어간다 "
                        "(예: https://도메인/ebook/vol1/)")
    g.add_argument("-j", "--jobs", type=int, default=0,
                   help="병렬 프로세스 수 (0=자동)")
    g.add_argument("--clean", action="store_true",
                   help="출력 폴더를 먼저 비우기")
    g.add_argument("--viewer-only", action="store_true",
                   help="페이지 재렌더링 없이 뷰어 파일만 갱신")
    g.add_argument("--lock", action="store_true",
                   help="비밀번호로 잠근다. 비밀번호는 환경변수 EBOOK_PASSWORD로 받고, "
                        "없으면 물어본다 (명령줄에 적으면 다른 프로그램에 보이므로 받지 않는다)")

    args = ap.parse_args()
    import os
    args.password = ""
    env_password = os.environ.pop("EBOOK_PASSWORD", "")
    if args.lock:
        if args.viewer_only:
            ap.error("--lock 은 이북을 새로 만들 때만 쓸 수 있습니다")
        if not env_password:
            import getpass
            env_password = getpass.getpass("이북 비밀번호: ")
        args.password = lockbook.normalize(env_password)
        if len(args.password) < lockbook.MIN_LENGTH:
            ap.error(f"비밀번호는 {lockbook.MIN_LENGTH}자 이상이어야 합니다")
        args.clean = True       # 잠그지 않은 예전 파일이 섞이면 안 된다
    if args.viewer_only and args.hotspots:
        ap.error("링크·영상은 이북을 새로 만들 때만 넣을 수 있습니다")
    if args.viewer_only and (args.bgm or args.flip_sound or args.read_aloud or args.read_dir):
        ap.error("소리는 이북을 새로 만들 때만 넣을 수 있습니다")
    if args.split is not None and args.split < 2:
        ap.error(f"--split 은 2 이상이어야 합니다 (받은 값: {args.split})")
    if args.split_spreads and args.split:
        ap.error("--split-spreads 와 --split 은 함께 쓸 수 없습니다")
    if args.split_order and not args.split:
        ap.error("--split-order 는 --split 과 함께 써야 합니다")
    if args.deploy_url:
        fixed = clean_site_url(args.deploy_url)
        if not fixed:
            ap.error(f"--deploy-url 이 올바른 주소가 아닙니다: {args.deploy_url}")
        args.deploy_url = fixed
    if not args.pdf and not args.viewer_only:
        ap.error("입력 PDF 경로가 필요합니다 "
                 "(뷰어 갱신은 --viewer-only, 제목만 바꾸려면 --viewer-only --title \"새 제목\")")
    return build(args)


if __name__ == "__main__":
    raise SystemExit(main())
