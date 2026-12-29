#!/usr/bin/env python3
"""
make_shelf - 이미 만든 이북들을 표지가 놓인 책장 한 페이지로 묶는다.

    python make_shelf.py 책장.json

책장.json 은 제조기 화면(shelf-gui.ps1)이 적어 준다.

    {"out": "…/bookshelf", "title": "○○소식지", "siteUrl": "", "logo": "",
     "mode": "folder", "zip": true,
     "books": [{"src": "…/vol1", "dir": "", "title": "1월호", "url": ""}, …]}

mode
  folder  이북까지 책장 폴더의 books/ 안에 복사한다. 이 폴더 하나만 올리면 된다.
  link    이북은 이미 서버에 있다. 표지와 주소만 담는다. 이북에 «책장» 버튼이 나오려면 뷰어가
          새것이어야 하므로, 서버의 이북에 덮어쓸 뷰어 파일을 ZIP에 함께 넣는다.

잠긴 이북은 표지도 암호문이라, 책마다 "cover"로 보일지 정한다.
  "show"  비밀번호로 표지 한 장만 풀어 covers/ 에 둔다. 누구나 볼 수 있게 된다.
          비밀번호는 파일에 남지 않도록 환경변수 EBOOK_COVER_PASSWORDS(JSON, 책 순서대로)로 받는다.
  "keep"  전에 풀어 둔 표지를 그대로 쓴다.   그 밖에는 제목과 자물쇠만 보인다.

원본 이북 폴더는 읽기만 한다. 결과 폴더의 shelf.json 은 다음에 책을 더 넣을 때 읽는
기록이다. 서버에 함께 올라가므로 내 PC의 폴더 경로는 적지 않는다.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import re
import shutil
import sys
from html import escape
from pathlib import Path

from PIL import Image

import lockbook
import pdf2ebook as P
import share_image

COVER_W = 640
LOCK = ('<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5" y="11" width="14" height="9" rx="1.5"/>'
        '<path d="M8 11V8a4 4 0 0 1 8 0v3"/></svg>')

CSS = """
:root { --cover: 270px; --board: 12px; --label: 78px; --side: max(20px, calc((100vw - 1160px) / 2)); }
* { box-sizing: border-box; }
body {
  margin: 0; min-height: 100vh; background: #e9edf1; color: #20252c;
  font: 15px/1.45 "Pretendard", "Noto Sans KR", -apple-system, BlinkMacSystemFont, "Segoe UI", "Malgun Gothic", sans-serif;
  letter-spacing: -0.03em; word-break: keep-all;
}
header { display: flex; align-items: center; gap: 20px; padding: 30px var(--side) 26px; }
header img { display: block; max-width: 180px; max-height: 48px; }
h1 { margin: 0; font-size: 26px; line-height: 1.3; }
ul {
  display: grid; grid-template-columns: repeat(auto-fill, minmax(190px, 1fr));
  grid-auto-rows: calc(var(--cover) + var(--board) + var(--label));
  margin: 0; padding: 0 var(--side); list-style: none;
  /* 선반은 책 칸이 아니라 배경에 그린다. 마지막 줄에 책이 모자라도 끝까지 이어진다 */
  background: repeating-linear-gradient(#0000 0 var(--cover),
    #fff var(--cover) calc(var(--cover) + var(--board) - 3px),
    #cbd2da calc(var(--cover) + var(--board) - 3px) calc(var(--cover) + var(--board)),
    #20304022 calc(var(--cover) + var(--board)), #0000 calc(var(--cover) + var(--board) + 16px),
    #0000 calc(var(--cover) + var(--board) + var(--label)));
}
li { min-width: 0; }
a { display: block; height: 100%; color: inherit; text-decoration: none; outline: none; }
.cover { display: flex; align-items: flex-end; justify-content: center; height: var(--cover); padding: 26px 16px 0; }
.cover img, .blank { max-width: 100%; max-height: 100%; box-shadow: 0 2px 4px #2030402e, 5px 0 14px #20304038; transition: transform .2s; }
.blank {
  display: flex; flex-direction: column; justify-content: space-between; height: 100%; aspect-ratio: 1 / 1.41;
  padding: 16px 14px; background: #3b4756; color: #fff; font-weight: 600; overflow: hidden;
}
svg { width: 15px; height: 15px; flex: none; fill: none; stroke: currentColor; stroke-width: 2; }
.blank svg { width: 24px; height: 24px; }
.name { display: flex; justify-content: center; gap: 5px; padding: calc(var(--board) + 13px) 12px 0; text-align: center; font-weight: 600; }
.name span { display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; overflow-wrap: anywhere; }
.name svg { margin-top: 3px; }
a:hover .cover > *, a:focus-visible .cover > * { transform: translateY(-8px); }
a:focus-visible .name span { outline: 2px solid #2f6fe4; outline-offset: 3px; }
@media (max-width: 560px) {
  :root { --cover: 214px; --side: 12px; }
  header { padding: 22px 20px 16px; gap: 14px; }
  header img { max-width: 120px; max-height: 36px; }
  h1 { font-size: 21px; }
  ul { grid-template-columns: 1fr 1fr; }
  .cover { padding: 20px 10px 0; }
}
@media (prefers-reduced-motion: reduce) { .cover > * { transition: none !important; } }
"""

NOTE = """# 이북 책장 배포 요청 — {title}

`{slug}` 폴더 **안의 내용물**을 그대로 올려 주세요. 정적 파일이라 PHP·DB·빌드 과정이 없습니다.

- 올릴 주소: {url}
- 책 {n}권 / 파일 {files}개 / 약 {size}
- 첫 화면은 `index.html` 입니다. 폴더 구조와 파일 이름은 바꾸지 말아 주세요.
- FTP 전송 모드는 **바이너리**로 해 주세요.
- `.htaccess`(아파치)와 `web.config`(윈도우 IIS)는 서버 설정 파일입니다. 둘 다 올리면 맞는 쪽만 읽힙니다.
{more}"""


def read_manifest(folder: Path) -> dict:
    try:
        return json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        sys.exit(f"이북 폴더가 아닙니다: {folder.name}")


def save_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")


def inside(a: Path, b: Path) -> bool:
    return a == b or b in a.parents


def folder_size(folder: Path) -> int:
    return sum(f.stat().st_size for f in folder.rglob("*") if f.is_file())


def pick_dirs(books: list[dict]) -> None:
    """책마다 책장 안에서 쓸 폴더 이름을 정한다. 이미 책장에 있던 책은 그대로 둔다."""
    used = {b["dir"].lower() for b in books if b.get("dir")}
    for b in books:
        if b.get("dir"):
            continue
        base = re.sub(r"[^A-Za-z0-9._-]+", "-", Path(b["src"]).name).strip("-.") or "book"
        name, n = base, 2
        while name.lower() in used:
            name, n = f"{base}-{n}", n + 1
        used.add(name.lower())
        b["dir"] = name


def copy_book(src: Path, dst: Path, site_url: str) -> None:
    """이북을 책장 안으로 복사하고, 뷰어를 새것으로 바꾸면서 «책장으로» 버튼을 켠다."""
    if src != dst:
        P.clean_output(dst)
        shutil.copytree(src, dst, dirs_exist_ok=True)
    data = read_manifest(dst)
    data["shelf"] = "../../index.html"
    # 따로 올리던 때의 주소가 남아 있으면 공유 미리보기가 옛 자리를 가리킨다
    data["siteUrl"] = f"{site_url}books/{dst.name}/" if site_url else ""
    save_json(dst / "manifest.json", data)
    P.copy_viewer(dst, None, None, data["siteUrl"])


def unlock_cover(book: dict, password: str) -> bytes:
    """잠긴 이북의 표지 한 장만 푼다."""
    lock = book["manifest"]["locked"]
    try:
        key = lockbook.derive_key(password, bytes.fromhex(lock["salt"]), int(lock["iterations"]))
        return lockbook.open_file(key, "base/1", book["path"] / "pages" / "base" / "1.js")
    except lockbook.WrongPassword:
        sys.exit(f"표지를 볼 비밀번호가 맞지 않습니다: {book['title']}")
    except (OSError, ValueError, KeyError):
        sys.exit(f"표지 그림을 읽을 수 없습니다: {book['title']}")


def make_cover(book: dict, dst: Path) -> None:
    """표지 그림을 만든다. 보이지 않기로 한 잠긴 이북은 전에 만든 표지도 치운다."""
    if book["locked"] and "opened" not in book:
        if book.get("cover") != "keep":
            dst.unlink(missing_ok=True)
        return
    if not book["path"]:
        return
    src = book["path"]
    img_path = (io.BytesIO(book["opened"]) if book["locked"]
                else src / "pages" / "base" / f"1.{book['manifest'].get('format', 'webp')}")
    try:
        with Image.open(img_path) as im:
            im = im.convert("RGB")
            im.thumbnail((COVER_W, COVER_W * 2), Image.LANCZOS)
            im.save(dst, "JPEG", quality=86, optimize=True)
    except OSError:
        sys.exit(f"표지 그림을 읽을 수 없습니다: {src.name}")


def make_html(title: str, books: list[dict], logo: dict | None, site_url: str, share: bool, linked: bool) -> str:
    t = escape(title, quote=True)
    head = [f"<title>{t}</title>", '<meta name="description" content="이북 책장">',
            '<meta property="og:type" content="website">',
            f'<meta property="og:title" content="{t}">']
    if site_url:
        head.append(f'<meta property="og:url" content="{escape(site_url, quote=True)}">')
    if share:
        head.append(f'<meta property="og:image" content="{escape(site_url or "./", quote=True)}share.jpg">')
        head.append('<meta property="og:image:width" content="1200">')
        head.append('<meta property="og:image:height" content="600">')

    band = mark = ""
    if logo:
        mark = f'<img src="{logo["src"]}" alt="">'
        if logo["bg"].lower() != "#ffffff":     # 흰 로고나 바탕색이 있는 로고는 그 색 띠 위에 둔다
            r, g, b = (int(logo["bg"][i:i + 2], 16) for i in (1, 3, 5))
            fg = "#fff" if r * .3 + g * .59 + b * .11 < 150 else "#20252c"
            band = f' style="background:{logo["bg"]};color:{fg}"'

    rows = []
    for b in books:
        name = escape(b["title"])
        if b["cover"]:
            pic = f'<img src="{b["cover"]}" alt="" loading="lazy">'
        else:
            pic = f'<span class="blank">{name}{LOCK}</span>'
        lock = LOCK if b["locked"] else ""
        label = f' aria-label="{escape(b["title"], quote=True)} (비밀번호 필요)"' if lock else ""
        rows.append(f'<li><a href="{escape(b["href"], quote=True)}"{label}><div class="cover">{pic}</div>'
                    f'<div class="name">{lock}<span>{name}</span></div></a></li>')
    nl = "\n"
    return f"""<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
{nl.join(head)}
<link rel="icon" href="data:,">
<style>{CSS}</style>
</head>
<body>
<header{band}>{mark}<h1>{escape(title)}</h1></header>
<main><ul>
{nl.join(rows)}
</ul></main>
{LINK_JS if linked else ""}</body>
</html>
"""


# 연결한 이북에는 돌아올 주소를 붙여 보낸다 (viewer.js shelfAddress)
LINK_JS = """<script>
document.querySelectorAll("li a").forEach(function (a) {
  var u = new URL(a.href);
  u.searchParams.set("shelf", location.href.split("#")[0]);
  a.href = u.href;
});
</script>
"""

UPDATE_DIR = "이북에 덮어쓸 파일"
UPDATE_NOTE = """
## 이미 올려 둔 이북에 «책장» 버튼 넣기

`{dir}` 폴더 안의 파일을 아래 주소의 이북 폴더에 각각 덮어써 주세요. 책마다 파일 5개입니다.
쪽 그림은 그대로 두면 됩니다. 이 작업을 하지 않아도 책장은 열리지만, 이북에서 책장으로 돌아오는 버튼이 나오지 않습니다.

| 폴더 | 덮어쓸 곳 |
|---|---|
{rows}
"""


def viewer_update(book: dict) -> list[tuple[str, bytes]]:
    """이미 올려 둔 이북에 덮어쓸 새 뷰어 파일들. 원본 이북 폴더는 건드리지 않는다."""
    import tempfile
    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t) / book["dir"]
        tmp.mkdir()
        data = dict(book["manifest"], siteUrl=book["href"])
        data.pop("shelf", None)
        save_json(tmp / "manifest.json", data)
        share = book["path"] / share_image.SHARE_NAME
        if share.exists():              # 있어야 index.html이 이 그림을 가리킨다
            shutil.copy2(share, tmp / share.name)
        P.copy_viewer(tmp, None, None, book["href"])
        return [(f"{UPDATE_DIR}/{book['dir']}/{n}", (tmp / n).read_bytes())
                for n in (*P.VIEWER_FILES, "manifest.js", "manifest.json")]


def make_zip(out: Path, files: list[Path], note: str, extra: list[tuple[str, bytes]]) -> Path:
    import zipfile
    path = out.parent / f"{out.name}.zip"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for f in files:
            # 그림은 이미 압축되어 있어 다시 눌러도 줄지 않고 시간만 걸린다
            how = zipfile.ZIP_STORED if f.suffix in (".png", ".jpg", ".webp") else zipfile.ZIP_DEFLATED
            z.write(f, f"{out.name}/{f.relative_to(out).as_posix()}", how)
        for name, body in extra:
            z.writestr(name, body)
        z.writestr("배포요청서.md", note)
    return path


def main() -> int:
    if len(sys.argv) != 2:
        sys.exit("사용법: python make_shelf.py 책장.json")
    spec = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8-sig"))
    out = Path(spec["out"]).resolve()
    linked = spec.get("mode") == "link"
    books = spec["books"]
    title = spec["title"].strip()
    if not books or not title:
        sys.exit("책장 제목과 책을 넣어 주세요.")
    if out.exists() and any(out.iterdir()) and not (out / "shelf.json").exists():
        sys.exit(f"'{out.name}' 폴더에 책장이 아닌 파일이 들어 있습니다. 다른 폴더 이름을 적어 주세요.")

    site_url = P.clean_site_url(spec.get("siteUrl"))
    old = json.loads((out / "shelf.json").read_text(encoding="utf-8")) if (out / "shelf.json").exists() else {}
    logo = spec.get("logo") or None
    logo = old.get("logo") if logo == "keep" else P.load_logo(logo) if logo else None

    # --- 만들기 전에 모두 확인한다. 도중에 멈추면 반쯤 바뀐 책장이 남는다 ---
    pick_dirs(books)
    need = 0
    passwords = json.loads(os.environ.pop("EBOOK_COVER_PASSWORDS", "") or "[]")
    for i, b in enumerate(books):
        b["title"] = b["title"].strip() or b["dir"]
        src = b["path"] = Path(b["src"]).resolve() if b.get("src") else None
        if src:
            b["manifest"] = read_manifest(src)
            if inside(out, src):
                sys.exit(f"이북 폴더 안에는 책장을 만들 수 없습니다: {src.name}")
            b["locked"] = "locked" in b["manifest"]
            if b["locked"] and b.get("cover") == "show":
                b["opened"] = unlock_cover(b, passwords[i] if i < len(passwords) else "")
        elif not linked:
            sys.exit(f"이북 파일이 없는 책입니다. 빼고 다시 넣어 주세요: {b['title']}")
        if linked:
            b["href"] = P.clean_site_url(b.get("url"))
            if not b["href"]:
                sys.exit(f"이북이 올라가 있는 주소를 적어 주세요: {b['title']}")
        else:
            b["href"] = f"books/{b['dir']}/index.html"
            if src != out / "books" / b["dir"]:
                need += folder_size(src)
            else:
                b["kept"] = True
    out.parent.mkdir(parents=True, exist_ok=True)
    total = 0 if linked else sum(folder_size(b["path"]) for b in books)
    if shutil.disk_usage(out.parent).free < need + total * bool(spec.get("zip")) + (200 << 20):
        sys.exit(f"저장할 자리가 모자랍니다. {P.human(need + total)}쯤 비워 주세요.")

    covers = out / "covers"
    covers.mkdir(parents=True, exist_ok=True)
    for i, b in enumerate(books, 1):
        print(f"책 [{i}/{len(books)}] {b['title']}", flush=True)
        if b["path"] and not linked:
            copy_book(b["path"], out / "books" / b["dir"], site_url)
        pic = covers / f"{b['dir']}.jpg"
        b["locked"] = bool(b.get("locked"))
        # 불러온 책장을 다른 이름으로 만들 때는 앞 책장의 표지를 이어받는다
        was = Path(b["coverFile"]) if b.get("coverFile") else None
        if was and was.exists() and not pic.exists():
            shutil.copy2(was, pic)
        make_cover(b, pic)
        b["cover"] = ""
        if pic.exists():
            b["cover"] = f"covers/{pic.name}?v={hashlib.sha1(pic.read_bytes()).hexdigest()[:8]}"

    # --- 공유 미리보기 그림은 잠기지 않은 첫 책의 표지로 ---
    share = out / share_image.SHARE_NAME
    first = next((b for b in books if b["cover"] and not b["locked"]), None)
    if first and first["path"]:
        fmt = first["manifest"].get("format", "webp")
        for tier in ("zoom", "base"):
            f = first["path"] / "pages" / tier / f"1.{fmt}"
            if f.exists():
                with Image.open(f) as im:
                    share_image.make_share(im, share)
                break
    elif not first:
        share.unlink(missing_ok=True)

    (out / "index.html").write_text(make_html(title, books, logo, site_url, share.exists(), linked), encoding="utf-8")
    save_json(out / "shelf.json", {
        "title": title, "mode": "link" if linked else "folder", "siteUrl": site_url, "logo": logo,
        "books": [{"dir": b["dir"], "title": b["title"], "locked": b["locked"], "cover": bool(b["cover"]),
                   "url": b["href"] if linked else ""} for b in books]})
    for f in P.EXTRA_FILES:
        if (Path(P.__file__).parent / "viewer" / f).exists():
            shutil.copy2(Path(P.__file__).parent / "viewer" / f, out / f)

    # --- 올릴 파일은 이번 목록에 있는 것만 ---
    names = {b["dir"] for b in books}
    files = [f for f in (out / n for n in ("index.html", "shelf.json", share.name, *P.EXTRA_FILES)) if f.exists()]
    files += [f for f in sorted(covers.glob("*.jpg")) if f.stem in names]
    if not linked:
        files += [f for b in books for f in sorted((out / "books" / b["dir"]).rglob("*")) if f.is_file()]
        left = [d.name for d in (out / "books").iterdir() if d.is_dir() and d.name not in names]
        if left:
            print("남은폴더: " + ", ".join(left))
    size = P.human(sum(f.stat().st_size for f in files))

    fresh = [b["dir"] for b in books if not b.get("kept")]
    if spec.get("zip"):
        print("압축", flush=True)
        more = ""
        if old and not linked:
            more = ("- 이미 올려 둔 책장이라면 `index.html`, `shelf.json`, `share.jpg`, `covers`"
                    + "".join(f", `books/{d}`" for d in fresh) + "만 덮어써도 됩니다.\n")
        note = NOTE.format(title=title, slug=out.name, url=site_url or "[ ⚠ 기입 필요 ]",
                           n=len(books), files=len(files), size=size, more=more)
        extra = []
        todo = [b for b in books if linked and b["path"]]
        for b in todo:
            extra += viewer_update(b)
        if todo:
            note += UPDATE_NOTE.format(dir=UPDATE_DIR, rows="\n".join(
                f"| `{b['dir']}` | {b['href']} |" for b in todo))
            print(f"덮어쓸책: {len(todo)}")
        make_zip(out, files, note, extra)
    print(f"완료 {len(books)}권 · {size}")
    return 0


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
    except Exception:
        pass
    raise SystemExit(main())
