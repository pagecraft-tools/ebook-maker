"""공유 미리보기 그림(share.jpg)을 표지에서 만든다.

카카오톡·페이스북 미리보기는 가로로 넓다(2:1). 세로 표지를 그대로 걸면 기계적으로
한가운데가 잘려 제목이 날아가므로, 제목이나 메인 그림이 있는 자리를 찾아 그곳이
가운데 오도록 미리 잘라 둔다. 여백을 덧대지 않고 늘 표지 안에서만 자른다.

설치 PC에는 Pillow만 있으므로 numpy 같은 것은 쓰지 않는다.
"""
from __future__ import annotations

from PIL import Image, ImageChops, ImageFilter

SHARE_NAME = "share.jpg"
SHARE_SIZE = (1200, 600)

MAP_W = 160             # 눈에 띄는 곳을 찾을 때 쓰는 축소 폭
MIN_ZOOM = 0.62         # 제목이 작아도 표지 폭의 이만큼은 남긴다 (너무 당기면 흐려진다)


def _saliency(img: Image.Image) -> list[list[int]]:
    """주변과 색이 다른 정도를 칸마다 매긴다. 고르게 깔린 바탕 무늬는 0이 된다."""
    h = max(1, round(img.height * MAP_W / img.width))
    small = img.convert("RGB").resize((MAP_W, h), Image.LANCZOS)
    diff = ImageChops.difference(small.filter(ImageFilter.GaussianBlur(0.8)),
                                 small.filter(ImageFilter.GaussianBlur(MAP_W / 10)))
    r, g, b = diff.split()
    top = ImageChops.lighter(ImageChops.lighter(r, g), b)
    data = top.tobytes()
    ordered = sorted(data)
    # 표지의 절반을 넘게 덮은 무늬는 바탕이다. 그 세기의 두 배까지는 없는 셈 친다.
    floor = ordered[len(ordered) // 2] * 2
    # 새까만 글자 하나가 전체를 좌우하지 않도록 위쪽도 자른다
    cap = max(floor + 1, min(floor + 60, ordered[int(len(ordered) * 0.995)]))
    return [[max(0, min(v, cap) - floor) for v in data[y * MAP_W:(y + 1) * MAP_W]]
            for y in range(h)]


def _span(profile: list[float], lo: int, hi: int) -> tuple[int, int]:
    """lo~hi 안에서 내용이 있는 처음과 끝. 합의 양 끝 2%는 티끌로 보고 버린다."""
    total = sum(profile[lo:hi])
    if total <= 0:
        return lo, hi
    acc, a, b = 0.0, lo, hi
    for i in range(lo, hi):
        acc += profile[i]
        if acc <= total * 0.02:
            a = i + 1
        if acc >= total * 0.98:
            b = i + 1
            break
    return a, max(b, a + 1)


def find_crop(img: Image.Image) -> tuple[int, int, int, int]:
    """제목·메인 그림이 가운데 오는 2:1 영역 (원본 픽셀)."""
    ratio = SHARE_SIZE[0] / SHARE_SIZE[1]
    sal = _saliency(img)
    h = len(sal)
    rows = [float(sum(r)) for r in sal]
    win = min(h, round(MAP_W / ratio))

    # 가운데 있을수록 높게 쳐 준다. 제목이 창 끝에 걸친 자리보다 한복판에 온 자리가 이긴다.
    weight = [1 - 0.8 * abs(2 * (i + 0.5) / win - 1) ** 2 for i in range(win)]
    peak = max(rows) or 1.0

    def score(y: int) -> float:
        inside = sum(w * v for w, v in zip(weight, rows[y:y + win]))
        # 같은 값이면 제목이 있는 위쪽을 고르고, 맨 아래 로고·발행처 쪽은 피한다
        return inside * (1 - 0.25 * y / max(1, h - win)) + peak * 1e-6 * (h - y)

    y = max(range(h - win + 1), key=score)

    # 고른 자리 안에서 내용의 테두리를 다시 재, 그 한가운데로 맞추고 조금 당긴다
    # (또렷한 것만 센다. 옅게 남은 바탕 무늬까지 세면 테두리가 표지 전체로 번진다)
    strong = max(max(r) for r in sal[y:y + win]) * 0.22
    solid = [[v if v >= strong else 0 for v in r] for r in sal]
    top, bottom = _span([float(sum(r)) for r in solid], y, y + win)
    cols = [float(sum(solid[j][x] for j in range(top, bottom))) for x in range(MAP_W)]
    left, right = _span(cols, 0, MAP_W)
    w = max((right - left) * 1.35, (bottom - top) * 1.35 * ratio, MAP_W * MIN_ZOOM)
    w = min(w, MAP_W, h * ratio)
    cx, cy = (left + right) / 2, (top + bottom) / 2

    k = img.width / MAP_W
    cw = min(img.width, round(w * k))
    ch = min(img.height, round(cw / ratio))
    x0 = min(max(0, round(cx * k - cw / 2)), img.width - cw)
    y0 = min(max(0, round(cy * k - ch / 2)), img.height - ch)
    return x0, y0, x0 + cw, y0 + ch


def make_share(img: Image.Image, dst) -> None:
    img = img.convert("RGB")
    img.crop(find_crop(img)).resize(SHARE_SIZE, Image.LANCZOS).save(
        dst, "JPEG", quality=88, optimize=True, progressive=True)
