/* ==========================================================================
   pdf2ebook viewer — 의존성 없는 고정 레이아웃 플립북
   ========================================================================== */
(() => {
"use strict";

const $  = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

const app      = $("#app");
const stage    = $("#stage");
const viewport = $("#viewport");
const book     = $("#book");
const slotL    = $("#slot-left");
const slotR    = $("#slot-right");
const slider   = $("#slider");
const pageInput = $("#pageinput");

const FLIP_MS = parseFloat(getComputedStyle(document.documentElement)
                  .getPropertyValue("--flip-ms")) || 620;
const MAX_SCALE = 5;

let M = null;              // manifest
let searchData = null;     // search.json (지연 로딩)
let spreads = [];          // [[leftPage|null, rightPage|null], ...]
let cur = 0;               // 현재 스프레드 index
let onePage = false;       // 한 쪽 보기
let onePageForced = null;  // 사용자가 직접 토글했으면 true/false
let animating = false;
let sliding = false;       // 하단 슬라이더를 끄는 중
let pageW = 0, pageH = 0;

let scale = 1, panX = 0, panY = 0;
let slideX = 0;            // 슬라이드로 넘기는 동안 책이 옆으로 밀려난 거리
// 지금 레이아웃에 실제로 반영되어 있는 배율. scale이 여기까지 따라오면
// transform은 등배(scale 1)가 되고, 그때 브라우저가 원본 이미지로부터
// 새로 그리기 때문에 글자가 선명해진다. commitZoom() 참고.
let rasterScale = 1;

/* ---------------------------------------------------------------- 이미지 */

const imgCache = new Map();

// 잠긴 이북은 비밀번호를 바꿔 다시 올려도 그림 주소가 같다. 브라우저에 1년 저장된
// 옛 암호문을 새 열쇠로 풀려다 실패하지 않도록, 만들 때마다 바뀌는 값을 붙인다.
// 잠기지 않은 이북도 같다. 고친 원고로 다시 올려도 주소가 그대로면 방문자는 1년 동안
// 옛 그림을 본다. 쪽마다 그림 내용에서 뽑은 값(pdf2ebook.py stamp_versions)을 붙여,
// 바뀐 쪽만 새로 받게 한다. 값이 없는 예전 이북은 전과 똑같이 동작한다.
const pageURL = (tier, p) => {
  if (lockKey) return `./pages/${tier}/${p}.js?v=${lockRev}`;
  const v = M.pages && M.pages[p - 1] && M.pages[p - 1].v;
  return `./pages/${tier}/${p}.${M.format}` + (v ? "?v=" + v : "");
};

/* 잠긴 이북 — 그림이 암호문이라 주소를 <img>에 바로 넣을 수 없다. 받아서 푼 뒤
   메모리 주소(blob:)로 보여 준다. 파일을 더블클릭해 열었을 때(file://)는 fetch가
   막히므로 암호문을 .js에 담아 <script>로 읽는다(lockbook.py seal_file). 잠기지 않은 이북은 예전과 똑같이 동작한다. */
let lockKey = null, lockRev = "";
const blobs = new Map();         // "tier/쪽" → blob 주소 (오래된 것이 앞)
const BLOB_MAX = 60;             // 썸네일을 뺀 보관 한도. 넘으면 오래된 쪽부터 놓아준다

async function unseal(name, buf) {
  const b = new Uint8Array(buf);
  return crypto.subtle.decrypt(
    { name: "AES-GCM", iv: b.subarray(0, 12), additionalData: new TextEncoder().encode(name) },
    lockKey, b.subarray(12));
}

const fromB64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const unsealJSON = async (name, s) =>
  JSON.parse(new TextDecoder().decode(await unseal(name, fromB64(s))));

const sealed = new Map();        // 방금 읽은 암호문. 풀면 바로 버린다
window.EBOOK_PAGE = (key, text) => sealed.set(key, text);

const loadSealed = (key, url) => new Promise((ok, fail) => {
  const s = document.createElement("script");
  s.src = url;
  s.onload = () => {
    const text = sealed.get(key);
    sealed.delete(key);
    s.remove();
    text ? ok(fromB64(text)) : fail(new Error(key));
  };
  s.onerror = () => { s.remove(); fail(new Error(key)); };
  document.head.appendChild(s);
});

async function openPage(tier, p) {
  const key = tier + "/" + p;
  const data = await loadSealed(key, pageURL(tier, p));
  const type = "image/" + (M.format === "jpg" ? "jpeg" : M.format);
  const url = URL.createObjectURL(new Blob([await unseal(key, data)], { type }));
  blobs.set(key, url);
  const big = [...blobs.keys()].filter((k) => !k.startsWith("thumb/"));
  for (const k of big.slice(0, Math.max(0, big.length - BLOB_MAX))) {
    URL.revokeObjectURL(blobs.get(k));
    blobs.delete(k);
    imgCache.delete(k);
  }
  return url;
}

/** <img>에 쪽 그림을 넣는다. 잠긴 이북이고 아직 안 풀렸으면 풀리는 대로 넣는다. */
function showImg(img, tier, p) {
  if (!lockKey) {
    const url = pageURL(tier, p);
    if (img.getAttribute("src") !== url) img.src = url;
    return;
  }
  const key = tier + "/" + p;
  img.dataset.key = key;
  const url = blobs.get(key);
  if (url) {
    blobs.delete(key); blobs.set(key, url);      // 방금 쓴 것은 맨 뒤로
    if (img.getAttribute("src") !== url) img.src = url;
    return;
  }
  img.removeAttribute("src");
  preload(tier, p).then(() => {
    if (img.dataset.key === key && blobs.has(key)) img.src = blobs.get(key);
  });
}

function preload(tier, p) {
  if (!p) return Promise.resolve(null);
  const key = tier + "/" + p;
  let entry = imgCache.get(key);
  if (!entry) {
    const load = (url) => new Promise((res) => {
      const im = new Image();
      im.decoding = "async";
      im.onload = () => res(im);
      im.onerror = () => res(null);
      im.src = url;
    });
    entry = !lockKey ? load(pageURL(tier, p))
      : openPage(tier, p).then(load).catch(() => { imgCache.delete(key); return null; });
    imgCache.set(key, entry);
  }
  return entry;
}

function preloadAround(idx) {
  for (const d of [1, -1, 2, -2, 3]) {
    const s = spreads[idx + d];
    if (s) { preload("base", s[0]); preload("base", s[1]); }
  }
}

/* ------------------------------------------------------------ 스프레드 모델 */

function buildSpreads() {
  const n = M.pageCount;
  spreads = [];
  if (onePage) {
    for (let p = 1; p <= n; p++) spreads.push([null, p]);
    return;
  }
  let p = 1;
  if (M.spreadStart === 1) { spreads.push([null, 1]); p = 2; }
  for (; p <= n; p += 2) spreads.push([p, p + 1 <= n ? p + 1 : null]);
}

const spreadOfPage = (p) =>
  Math.max(0, spreads.findIndex((s) => s[0] === p || s[1] === p));

const firstPageOf = (s) => s[0] ?? s[1];

/* ------------------------------------------------------------------ 레이아웃 */

// 가로로 넓은 책(--view slide)은 두 쪽을 펼치면 너무 작아진다. 화면 크기와
// 상관없이 늘 한 쪽씩, 책장 넘김 대신 옆으로 미는 슬라이드로 보여 준다.
const slideView = () => M.view === "slide";

function decideOnePage() {
  if (slideView()) return true;
  if (onePageForced !== null) return onePageForced;
  const r = viewport.clientWidth / Math.max(1, viewport.clientHeight);
  // 세로로 긴 화면(모바일 세로)에서는 두 쪽 펼침이 너무 작아진다
  return r < 1.05 || viewport.clientWidth < 700;
}

function layout(keepPage) {
  const want = decideOnePage();
  const modeChanged = want !== onePage;
  if (modeChanged) {
    const page = keepPage ?? firstPageOf(spreads[cur] || [null, 1]);
    onePage = want;
    buildSpreads();
    cur = spreadOfPage(page);
  }
  app.classList.toggle("single-page", onePage);
  app.classList.toggle("slide-view", slideView());
  book.classList.toggle("one-up", onePage);

  const padX = viewport.clientWidth < 700 ? 12 : 56;
  const padY = 22;
  const availW = Math.max(120, viewport.clientWidth  - padX * 2);
  const availH = Math.max(120, viewport.clientHeight - padY * 2);
  const aspect = M.aspect;                    // 높이 / 너비
  const slots  = onePage ? 1 : 2;

  pageW = Math.floor(Math.min(availW / slots, availH / aspect));
  pageH = Math.round(pageW * aspect);

  sizeBook();
  applyTransform(true);
  if (modeChanged) render(true);
  return modeChanged;
}

/* 레이아웃에 실제로 잡혀 있는 한 쪽 크기 (확대분이 반영된 값) */
const laidW = () => Math.round(pageW * rasterScale);
const laidH = () => Math.round(pageH * rasterScale);

function sizeBook() {
  const w = laidW(), h = laidH();
  book.style.width  = w * (onePage ? 1 : 2) + "px";
  book.style.height = h + "px";
  slotL.style.width = slotR.style.width = w + "px";
}

/** 스프레드가 한쪽만 채워졌을 때 책을 화면 중앙으로 옮기는 보정값 */
function centerOffset(idx = cur) {
  const s = spreads[idx];
  if (!s) return 0;
  if (onePage) return 0;          // 책 자체가 한 쪽 너비라 보정이 필요 없다
  if (s[0] == null && s[1] != null) return -laidW() / 2;
  if (s[1] == null && s[0] != null) return  laidW() / 2;
  return 0;
}

function applyTransform(instant, idx = cur) {
  // 레이아웃이 아직 따라오지 못한 만큼만 transform으로 메운다. 확대가 멎으면
  // commitZoom()이 이 값을 1로 되돌리고, 그 순간부터 등배로 그려진다.
  const k = scale / rasterScale;
  // 책은 기기 픽셀 경계에 딱 맞춰 놓는다. translate(-50%)로 가운데 정렬하면
  // 책이나 화면 크기가 홀수일 때 0.5px 어긋나고, will-change 레이어는 그걸
  // 통째로 반 칸씩 섞어 그려서 100%에서도 글자가 20%쯤 흐려진다(실측).
  const dpr = window.devicePixelRatio || 1;
  const snap = (v) => Math.round(v * dpr) / dpr;
  const bw = laidW() * (onePage ? 1 : 2), bh = laidH();
  const tx = snap((viewport.clientWidth  - bw) / 2 + panX + slideX + centerOffset(idx) * k);
  const ty = snap((viewport.clientHeight - bh) / 2 + panY);
  book.classList.toggle("no-anim", !!instant);
  book.style.transform = `translate(${tx}px, ${ty}px) scale(${k})`;
  if (instant) book.offsetHeight;   // 리플로우로 transition 건너뛰기
}

/* -------------------------------------------------------------- 슬롯 렌더 */

// 표시는 늘 base로 시작한다. 더 높은 단계가 필요하면 swapTier()가 다 받은 뒤
// 조용히 갈아끼운다. 처음부터 deep을 걸면 1MB를 받는 동안 흰 칸이 남는다.
function setSlot(slot, p, tier) {
  tier = tier || "base";
  const img = slot.querySelector("img");
  const linklayer = slot.querySelector(".linklayer");
  slot.querySelector(".hl").innerHTML = "";
  linklayer.innerHTML = "";

  if (!p) {
    slot.classList.add("empty");
    img.removeAttribute("src");
    delete img.dataset.key;
    slot.dataset.page = "";
    return;
  }
  slot.classList.remove("empty");
  slot.dataset.page = String(p);
  showImg(img, tier, p);

  for (const l of (M.links[p - 1] || [])) {
    const a = document.createElement("a");
    const [x0, y0, x1, y1] = l.box;
    a.style.cssText =
      `left:${x0 * 100}%;top:${y0 * 100}%;width:${(x1 - x0) * 100}%;height:${(y1 - y0) * 100}%`;
    if (l.video) {
      a.className = "video";
      a.href = "#";
      a.setAttribute("aria-label", "영상 재생");
      a.innerHTML = '<svg viewBox="0 0 24 24"><path d="M8 5l11 7-11 7z"/></svg>';
      if (l.video.poster) showPoster(a, l.video.poster);
      a.onclick = (e) => { e.preventDefault(); openVideo(l.video, a); };
    } else if (l.uri) { a.href = l.uri; a.target = "_blank"; a.rel = "noopener noreferrer"; }
    else { a.href = "#p=" + l.page; a.onclick = (e) => { e.preventDefault(); goToPage(l.page); }; }
    linklayer.appendChild(a);
  }
  markMemo(slot);
  if (readMark && readMark.p === p) markReading(p, readMark.boxes);      // 메모를 열어 책을 다시 그려도 남긴다
}

function render(instant) {
  const s = spreads[cur];
  if (!s) return;
  setSlot(slotL, s[0]);
  setSlot(slotR, s[1]);
  applyTransform(instant);
  swapTier();          // 큰 화면·고밀도 화면에서는 base만으로 부족하다
  syncUI();
  preloadAround(cur);
}

/* ---------------------------------------------------------------- 페이지 넘김 */

function makeFlipper(dir, frontPage, backPage) {
  const fl = document.createElement("div");
  fl.className = "flipper " + dir;
  fl.style.width = laidW() + "px";
  for (const [cls, p] of [["front", frontPage], ["back", backPage]]) {
    const face = document.createElement("div");
    face.className = "face " + cls + (p ? "" : " empty");
    const im = document.createElement("img");
    if (p) showImg(im, "base", p);
    face.appendChild(im);
    fl.appendChild(face);
  }
  return fl;
}

/** 다음(이전) 쪽을 화면 바로 바깥에 붙여 두고 책을 통째로 옆으로 민다. */
async function slideToPage(p, forward) {
  await preload("base", p);
  const dist = Math.ceil((viewport.clientWidth + laidW()) / 2);
  const card = document.createElement("div");
  card.className = "slide-page";
  card.style.width = laidW() + "px";
  card.style.left = (forward ? dist : -dist) + "px";
  const im = document.createElement("img");
  showImg(im, "base", p);
  card.appendChild(im);
  book.appendChild(card);
  book.getBoundingClientRect();                 // 리플로우

  slideX = forward ? -dist : dist;
  applyTransform(false);
  await wait(FLIP_MS);

  // 화면 밖에 있는 원래 자리에 그림을 다 그려 둔 뒤 제자리로 되돌려야 깜빡이지 않는다
  setSlot(slotR, p, "base");
  await Promise.race([slotR.querySelector("img").decode().catch(() => {}), wait(300)]);
  slideX = 0;
  applyTransform(true);
  card.remove();
}

async function goToSpread(idx) {
  idx = clamp(idx, 0, spreads.length - 1);
  if (animating || idx === cur) return;

  resetZoom(true);

  // 멀리 건너뛸 때는 넘김 애니메이션 없이 바로 표시한다
  if (Math.abs(idx - cur) > 1) {
    cur = idx;
    render(true);
    pushHash();
    return;
  }

  const forward = idx > cur;
  const from = spreads[cur], to = spreads[idx];
  animating = true;
  setNavDisabled(true);
  if (!slideView()) book.classList.add("flipping");   // 넘기는 동안만 3D 공간을 연다

  playFlip();
  if (slideView()) {
    await slideToPage(to[1], forward);
    cur = idx;
  } else if (onePage) {
    // 한 쪽 보기에서는 페이지가 늘 오른쪽 슬롯 하나에만 있다.
    //  · 앞으로 : 현재 장이 왼쪽으로 넘어가며 다음 장이 드러난다
    //  · 뒤로   : 이전 장이 왼쪽에서 되돌아와 현재 장을 덮는다
    const curPage = from[1] ?? from[0];
    const tgtPage = to[1] ?? to[0];
    await Promise.all([preload("base", curPage), preload("base", tgtPage)]);

    const fl = makeFlipper("to-left",
                           forward ? curPage : tgtPage,
                           forward ? tgtPage : curPage);
    if (forward) setSlot(slotR, tgtPage, "base");   // 넘어간 뒤 드러날 면
    book.appendChild(fl);

    if (!forward) {
      // 되돌아오는 장은 왼쪽에 펼쳐진 상태에서 시작한다
      fl.classList.add("no-anim");
      fl.style.transform = "rotateY(-180deg)";
      fl.getBoundingClientRect();
      fl.classList.remove("no-anim");
    }
    fl.getBoundingClientRect();
    if (forward) fl.classList.add("turning");
    fl.style.transform = forward ? "rotateY(-180deg)" : "rotateY(0deg)";

    await wait(FLIP_MS);

    cur = idx;
    if (!forward) setSlot(slotR, tgtPage, "base");
    fl.remove();
  } else {
    const frontPage = forward ? from[1] : from[0];
    const backPage  = forward ? (to[0] ?? to[1]) : (to[1] ?? to[0]);

    // 넘어갈 면과 그 뒷면을 미리 받아 두어야 넘김 중 흰 화면이 안 뜬다
    await Promise.all([preload("base", frontPage), preload("base", backPage)]);

    // 넘김이 시작되기 전에 반대쪽 슬롯을 목적지 내용으로 바꿔 둔다
    if (forward) setSlot(slotR, to[1], "base");
    else         setSlot(slotL, to[0], "base");

    const fl = makeFlipper(forward ? "to-left" : "to-right", frontPage, backPage);
    book.appendChild(fl);
    fl.getBoundingClientRect();                 // 리플로우
    applyTransform(false, idx);                 // 중앙 보정도 같이 애니메이션
    fl.classList.add("turning");
    fl.style.transform = `rotateY(${forward ? -180 : 180}deg)`;

    await wait(FLIP_MS);

    cur = idx;
    if (forward) setSlot(slotL, to[0], "base");
    else         setSlot(slotR, to[1], "base");
    fl.remove();
  }

  book.classList.remove("flipping");
  animating = false;
  swapTier();
  syncUI();
  preloadAround(cur);
  pushHash();

  // 넘기는 동안 슬라이더로 다른 쪽을 골랐으면 이제 그리로 간다
  if (pendingJump !== null) { const j = pendingJump; pendingJump = null; jumpToSpread(j); }
}

/** 넘김 애니메이션 없이 곧바로 그 스프레드를 보여 준다(하단 슬라이더용).
 *
 *  슬라이더를 끌면 input 이벤트가 연달아 오는데, 바로 옆 쪽이면 goToSpread가
 *  넘김 애니메이션을 시작하고 그동안(0.6초) 들어온 이동은 전부 버려졌다.
 *  그래서 손을 놓은 자리와 실제 쪽이 어긋나고 버벅여 보였다. 슬라이더는
 *  애니메이션 없이 바로 옮기고, 넘기는 중이면 끝난 뒤 마지막 자리로 간다.
 */
let pendingJump = null;
function jumpToSpread(idx) {
  idx = clamp(idx, 0, spreads.length - 1);
  if (animating) { pendingJump = idx; return; }
  if (idx === cur) { syncUI(); return; }
  resetZoom(true);
  cur = idx;
  render(true);
  pushHash();
}

const next = () => goToSpread(cur + 1);
const prev = () => goToSpread(cur - 1);

function goToPage(p) {
  p = clamp(parseInt(p, 10) || 1, 1, M.pageCount);
  goToSpread(spreadOfPage(p));
}

/* ------------------------------------------------------------------- 확대 */

function setZoom(next, originX, originY) {
  const prevScale = scale;
  scale = clamp(next, 1, MAX_SCALE);

  if (scale === 1) { panX = panY = 0; }
  else if (originX != null) {
    // 커서 아래 지점이 제자리에 머물도록 팬을 보정
    const r = book.getBoundingClientRect();
    const cx = r.left + r.width / 2, cy = r.top + r.height / 2;
    const k = scale / prevScale;
    panX = (panX + (cx - originX)) * k - (cx - originX);
    panY = (panY + (cy - originY)) * k - (cy - originY);
  }
  clampPan();
  app.classList.toggle("zoomed", scale > 1);
  applyTransform(true);
  // 100%로 돌아올 때는 곧바로 되돌린다. 페이지 넘김이 이 상태를 전제로 한다.
  commitZoom(scale === 1);
  swapTier();
  syncUI();
}

/** 확대분을 레이아웃 크기로 확정한다.
 *
 *  transform: scale()로 키운 그림은 브라우저가 확대 전에 떠 둔 래스터를 늘린
 *  것이라 글자가 뭉갠다. 요소 크기 자체를 키우면 원본 이미지에서 다시 그리므로
 *  같은 이미지로도 확연히 선명해진다. 다만 휠·핀치처럼 배율이 연달아 바뀌는
 *  동안 매번 다시 그리면 버벅이므로, 손이 멎은 뒤에 한 번만 확정한다.
 */
let commitTimer = 0;

function commitZoom(instant) {
  clearTimeout(commitTimer);
  const run = () => {
    if (rasterScale === scale) return;
    rasterScale = scale;
    sizeBook();
    applyTransform(true);   // k가 1이 되면서 등배 렌더로 바뀐다
  };
  if (instant) run();
  else commitTimer = setTimeout(run, 130);
}

/** 확대 상태에서 끌 수 있는 범위.
 *
 *  화면 밖으로 넘친 만큼만 허용하면, 배율이 낮을 때 넘친 양이 0이라 드래그가
 *  한 픽셀도 안 먹는다(1440px 창에서 120%면 책이 1399px라 좌우로 넘치는 게
 *  없다). 손 모양 커서까지 떠 있으니 고장으로 보인다. 그래서 넘친 양에 더해
 *  화면의 35%만큼 여유를 준다. 이만큼은 항상 끌리고, 책이 화면 밖으로 완전히
 *  빠져나가지도 않는다.
 */
function clampPan() {
  const slackX = viewport.clientWidth  * 0.35;
  const slackY = viewport.clientHeight * 0.35;
  const overX = (pageW * (onePage ? 1 : 2) * scale - viewport.clientWidth) / 2;
  const overY = (pageH * scale - viewport.clientHeight) / 2;
  const maxX = Math.max(0, overX) + slackX;
  const maxY = Math.max(0, overY) + slackY;
  panX = clamp(panX, -maxX, maxX);
  panY = clamp(panY, -maxY, maxY);
}

const TIER_ORDER = ["thumb", "base", "zoom", "deep"];
const tierRank = (t) => TIER_ORDER.indexOf(t);
const shownTierOf = (img) => {
  const src = img.getAttribute("src") || "";
  return src.startsWith("blob:") ? img.dataset.key.split("/")[0]
                                 : src.match(/pages\/(\w+)\//)?.[1];
};

/** 이 기기에서 감당할 수 있는 최고 단계.
 *
 *  deep(5200px)은 한 장을 펼치는 데만 메모리를 140MB 가까이 쓴다. 데스크톱은
 *  괜찮지만 메모리가 빠듯한 기기에서는 이미지가 아예 안 뜨고 흰 화면이 남는다.
 *  그런 기기는 zoom(2600px)에서 멈춘다.
 */
function tierCap() {
  const mem = navigator.deviceMemory || 8;      // 미지원 브라우저는 넉넉하다고 본다
  const small = Math.min(screen.width, screen.height) < 700;
  return (mem <= 4 || small) ? "zoom" : "deep";
}

/** 지금 화면에 필요한 실제 픽셀 수를 계산해 가장 알맞은 단계를 고른다.
 *
 *  단순히 배율만 보면 안 된다. 휴대폰은 화면 밀도(DPR)가 2~3이라 CSS 기준
 *  350px짜리 페이지도 실제로는 1000픽셀 넘게 필요하다. 이 계산이 빠지면
 *  폰에서 확대했을 때 흐릿해 보인다.
 *
 *  그리고 확대 상태에서는 '필요한 만큼'으로 딱 맞추면 안 된다. 원본이 표시
 *  크기와 비슷해지는 순간 WebP 압축 흔적이 그대로 드러난다. 1.5배를 확보한다.
 */
function bestTier() {
  const headroom = scale > 1 ? 1.5 : 1;
  const need = pageW * scale * (window.devicePixelRatio || 1) * headroom;
  const cap = tierRank(tierCap());
  const names = ["base", "zoom", "deep"].filter((t) => M.tiers[t] && tierRank(t) <= cap);
  for (const t of names) if (M.tiers[t].width >= need) return t;
  return names[names.length - 1];
}

/** 확대 상태에 맞춰 고해상도 이미지로 갈아끼운다.
 *
 *  목표가 deep이면 중간 단계인 zoom도 함께 걸어 둔다. deep 한 장은 1MB에
 *  가까워서, 먼저 도착하는 zoom으로 갈아끼워 두면 기다리는 동안 흐릿한
 *  base를 보고 있지 않아도 된다.
 */
function swapTier() {
  const tier = bestTier();
  const heavy = tier === "deep";

  for (const slot of [slotL, slotR]) {
    const p = parseInt(slot.dataset.page, 10);
    if (!p) continue;

    // 가장 무거운 단계는 지금 화면에 실제로 걸쳐 있는 쪽만 받는다.
    // (펼침 상태에서 한쪽만 들여다볼 때 반대쪽까지 1MB를 받을 이유가 없다)
    let want = tier;
    if (heavy) {
      const r = slot.getBoundingClientRect();
      const visible = r.right > 0 && r.left < window.innerWidth &&
                      r.bottom > 0 && r.top < window.innerHeight;
      if (!visible) want = "zoom" in M.tiers ? "zoom" : "base";
    }

    const img = slot.querySelector("img");
    const from = tierRank(shownTierOf(img)) + 1;   // 없으면 0 → thumb부터
    const steps = TIER_ORDER.slice(Math.max(from, tierRank("base")), tierRank(want) + 1)
                            .filter((t) => M.tiers[t]);

    for (const step of steps) {
      // 새 이미지를 다 받은 뒤 바꿔야 중간에 깜빡이지 않는다
      preload(step, p).then((ok) => {
        if (!ok || parseInt(slot.dataset.page, 10) !== p) return;
        // 먼저 요청한 낮은 단계가 늦게 도착해 더 선명한 걸 밀어내면 안 된다
        if (tierRank(shownTierOf(img)) >= tierRank(step)) return;
        showImg(img, step, p);
      });
    }
  }
}

const resetZoom = (instant) => { if (scale !== 1) setZoom(1); };

/* -------------------------------------------------------------------- 알림 */

/** 눌러도 화면이 크게 바뀌지 않는 조작(북마크·자동 넘김)의 결과를 짧게 알린다. */
let toastTimer = 0;
function toast(msg) {
  const el = $("#toast");
  if (!el) return;                 // index.html이 옛 버전인 경우
  el.textContent = msg;
  el.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove("show"), 1700);
}

/* ---------------------------------------------------------------- 자동 넘김 */

const PLAY_MS = 5000;
const ICON_PLAY  = "M8 5l11 7-11 7z";
const ICON_PAUSE = "M9 5v14M15 5v14";
let playTimer = 0;

/** 자동 넘김을 켜고 끈다. 마지막 쪽에 닿으면 스스로 멈춘다. */
function setPlaying(on) {
  if (on && reading) setReading(false);
  clearInterval(playTimer);
  playTimer = 0;
  if (on && spreads.length > 1) {
    playTimer = setInterval(() => {
      if (cur >= spreads.length - 1) {
        setPlaying(false);
        toast("마지막 쪽입니다");
        return;
      }
      goToSpread(cur + 1);
    }, PLAY_MS);
  }
  app.classList.toggle("playing", !!playTimer);
  const b = $("#btn-play");
  b.setAttribute("aria-pressed", String(!!playTimer));
  b.title = playTimer ? "자동 넘김 정지 (S)" : "자동 넘김 (S)";
  b.setAttribute("aria-label", playTimer ? "자동 넘김 정지" : "자동 넘김");
  // 아이콘을 CSS로 감추지 않고 직접 바꾼다. 스타일이 하나라도 어긋나면
  // 재생과 정지가 동시에 보여 지금 어느 상태인지 알 수 없게 된다.
  b.querySelector("path").setAttribute("d", playTimer ? ICON_PAUSE : ICON_PLAY);
}

function togglePlay() {
  setPlaying(!playTimer);
  toast(playTimer ? `자동 넘김 시작 · ${PLAY_MS / 1000}초 간격` : "자동 넘김 정지");
}
// 사용자가 직접 넘기거나 확대하면 자동 넘김은 비켜 준다
const stopPlaying = () => { if (playTimer) setPlaying(false); };

/* -------------------------------------------------------------------- 소리 */

/* 배경음악 · 넘김 소리 · 읽어주기. 이북에 넣은 것만 메뉴에 나오고 따로따로 끌 수 있다.
   어떤 소리를 넣었는지는 manifest의 sound에 있다(pdf2ebook.py add_sound).

   브라우저는 사람이 화면을 누르기 전에는 소리를 막는다. 그래서 배경음악은 책을 처음
   누르거나 넘길 때 시작된다. */
const SOUND_KEY = "pdf2ebook:sound:" + location.pathname;
const AUDIO_TYPE = { mp3: "audio/mpeg", m4a: "audio/mp4", wav: "audio/wav" };
const SILENT = "data:audio/wav;base64,UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAEAfAAABAAgAZGF0YQIAAACAgA==";
const ICON_SOUND = "M4 9.5v5h3.5L12 18.5v-13L7.5 9.5zM15.5 9.2a4 4 0 0 1 0 5.6M18 6.6a7.6 7.6 0 0 1 0 10.8";
const ICON_MUTE  = "M4 9.5v5h3.5L12 18.5v-13L7.5 9.5zM16 9.5l5 5M21 9.5l-5 5";

let videoBox = null;             // 열려 있는 영상 창
let sound = null;                // 보는 사람이 고른 상태 {bgm, flip, vol}. 소리가 없는 이북이면 null
let bgm = null;                  // 배경음악 <audio>
let actx = null;                 // 넘김 소리
let reading = false;
let readMark = null;             // 지금 표시해 둔 줄
let held = false;                // 읽는 중에 메모·영상 등을 열어 잠시 멈춘 상태
let readPage = 0;                // 지금 읽는 쪽. 쪽을 넘기는 사이에는 0
let readChunk = 0;               // 음성으로 읽을 때 몇 번째 토막인지
let readRun = 0;                 // 새로 읽기 시작할 때마다 1씩 늘려 앞의 것을 멈춘다
let readAudio = null, readBlob = "", utter = null;
let endVoice = () => {};         // 기다리고 있는 «다 읽었음»을 끝낸다

const shownPages = () => (spreads[cur] || []).filter(Boolean).sort((a, b) => a - b);

async function soundURL(key, info) {
  if (!lockKey) return `./${key}.${info.ext}?v=${info.v}`;
  const data = await unseal(key, await loadSealed(key, `./${key}.js?v=${lockRev}`));
  return URL.createObjectURL(new Blob([data], { type: AUDIO_TYPE[info.ext] }));
}

/* 배경음악 */
const bgmVolume = () => sound.vol * (reading && !held ? 0.3 : 1);     // 읽는 동안은 작게

async function playBgm() {
  const want = () => bgm && sound.bgm && !document.hidden && !videoBox;
  if (!want()) return;
  try {
    if (!bgm.dataset.ready) {
      bgm.dataset.ready = "1";
      bgm.src = await soundURL("sound/bgm", M.sound.bgm);
    }
    bgm.volume = bgmVolume();
    if (want()) await bgm.play();
  } catch {}                     // 아직 화면을 누르지 않았다. 누르면 다시 부른다
}

/* 넘김 소리 — 종이가 스치는 소리를 그 자리에서 만든다. 소리 파일이 없으니 저작권도 없다. */
function flipNoise(ctx, at) {
  const len = 0.52, n = Math.floor(ctx.sampleRate * len);
  const buf = ctx.createBuffer(1, n, ctx.sampleRate);
  const d = buf.getChannelData(0);
  let grain = 1;
  for (let i = 0; i < n; i++) {
    if (i % 90 === 0) grain = 0.45 + Math.random() * 0.55;   // 결이 있어야 바람 소리로 안 들린다
    d[i] = (Math.random() * 2 - 1) * grain;
  }
  const src = ctx.createBufferSource();
  src.buffer = buf;
  const band = ctx.createBiquadFilter();
  band.type = "bandpass";
  band.Q.value = 0.7;
  band.frequency.setValueAtTime(900, at);
  band.frequency.exponentialRampToValueAtTime(3400, at + 0.2);
  band.frequency.exponentialRampToValueAtTime(1300, at + len);
  const g = ctx.createGain();
  g.gain.setValueAtTime(0.0001, at);
  g.gain.exponentialRampToValueAtTime(0.32, at + 0.13);
  g.gain.exponentialRampToValueAtTime(0.12, at + 0.3);
  g.gain.exponentialRampToValueAtTime(0.0001, at + len);
  src.connect(band).connect(g).connect(ctx.destination);
  src.start(at);
}

function playFlip() {
  if (!sound || !sound.flip || !M.sound.flip) return;
  try {
    actx = actx || new (window.AudioContext || window.webkitAudioContext)();
    const asked = performance.now();
    actx.resume().then(() => {
      // 소리가 막혀 있다가 한참 뒤에 풀리면 지나간 넘김 소리가 난데없이 난다
      if (performance.now() - asked < 300) flipNoise(actx, actx.currentTime + 0.02);
    }).catch(() => {});
  } catch {}
}

/* 읽어주기 */

/** 지금 나는 목소리를 끊는다. */
function hush() {
  if (window.speechSynthesis) speechSynthesis.cancel();
  if (readAudio) readAudio.pause();
  markReading();
  endVoice();
}

/** 녹음 파일로 읽는다. 이 쪽의 녹음이 없으면 false. */
async function playRecording(p, alive) {
  const info = M.sound.read.pages[p];
  if (!info) return false;
  const url = await soundURL("sound/read/" + p, info);
  if (!alive()) return false;
  if (readBlob) URL.revokeObjectURL(readBlob);
  readBlob = lockKey ? url : "";
  const done = new Promise((r) => {
    endVoice = () => r(true);
    readAudio.onended = () => r(true);
    readAudio.onerror = () => r(false);
  });
  readAudio.src = url;
  if (!held) readAudio.play().catch(() => {});       // 멈춘 사이에 받아졌으면 이어 읽을 때 튼다
  return done;
}

/* 읽을 차례와 쉼 — PDF에는 "여기까지가 한 항목"이라는 표시가 없어 글자가 놓인 자리로 가른다.
 *
 *   낱말 → 조각(한 줄에서 넓게 벌어지지 않은 만큼) → 줄(왼쪽 이름 + 오른쪽 값) → 묶음(항목 하나)
 *
 * 묶음 사이는 길게, 줄 사이는 짧게 쉰다. 단이 나뉜 쪽은 왼쪽 단을 다 읽고 오른쪽 단으로 간다. */
const PAUSE = { sentence: 250, line: 450, item: 1300 };

const joinBox = (a, b) => [Math.min(a[0], b[0]), Math.min(a[1], b[1]), Math.max(a[2], b[2]), Math.max(a[3], b[3])];

/** 쪽의 낱말을 묶음으로 나눈다. 묶음 = { box, lines: [{ text, boxes }] } */
function readingBlocks(p) {
  const words = ((searchData && searchData[p - 1]) || { words: [] }).words;
  const ratio = M.aspect || 1.414;                // 세로 길이를 가로 길이 단위로 바꾼다
  const segs = [];
  let seg = null;
  for (const [x0, y0, x1, y1, raw] of words) {
    const w = raw.replace(/[\s\u0000-\u001f]+/g, "");   // «가  격»처럼 벌려 쓴 낱말은 붙인다
    if (!w || y1 <= y0) continue;
    const h = y1 - y0;
    const same = seg && Math.min(y1, seg.box[3]) - Math.max(y0, seg.box[1]) > Math.min(h, seg.h) * .5;
    const gap = seg && x0 - seg.box[2];
    if (same && gap > -h * ratio && gap < h * ratio * .9) {
      seg.words.push(w);
      seg.box = joinBox(seg.box, [x0, y0, x1, y1]);
    } else {
      seg = { words: [w], box: [x0, y0, x1, y1], h, first: x1 - x0 };
      segs.push(seg);
    }
  }
  segs.forEach((s) => {
    const apart = s.words.length > 1 && (s.words.every((w) => /^\d$/.test(w))
      || (s.words.length < 5 && s.words.every((w) => /^[가-힣]$/.test(w))));
    s.text = s.words.join(apart ? "" : " ");
  });
  const body = segs.filter((s, n) => {
    if (s.text === String(p) && (s.box[1] > .9 || s.box[3] < .1)) return false;      // 지면에 찍힌 쪽 번호
    // 그림자 효과로 같은 글자를 겹쳐 찍어 둔 것은 한 번만 읽는다
    return !segs.slice(0, n).some((o) => o.text === s.text
      && Math.abs(o.box[0] - s.box[0]) < .02 && Math.abs(o.box[1] - s.box[1]) < s.h * .6);
  });

  const blocks = [];
  let block = null, prev = null;
  body.forEach((s, n) => {
    const pb = prev && prev.box, low = prev && Math.min(prev.h, s.h);
    const beside = prev && Math.min(pb[3], s.box[3]) - Math.max(pb[1], s.box[1]) > low * .5
      && s.box[0] >= pb[2] && s.box[0] - pb[2] < .2;
    const drop = prev && s.box[1] - pb[1];
    const nextSeg = body[n + 1];                  // 번호만 있는 줄 아래 제목이 오면 새 항목이다
    const numbered = /^\d{1,2}$/.test(s.text) && nextSeg
      && Math.abs(nextSeg.box[0] - s.box[0]) < .01 && nextSeg.box[1] > s.box[1] + s.h * .5;
    const under = prev && !numbered && drop > 0 && drop < Math.max(prev.h, s.h) * 2.4
      && s.box[0] < block.box[2] && s.box[2] > block.box[0];
    const line = { text: s.text, boxes: [s.box] };

    if (beside) {                                 // 이름 옆의 값: «가격, 10,000원»
      const last = block.lines[block.lines.length - 1];
      last.text += (/[,.:·]$/.test(last.text) ? " " : ", ") + s.text;
      last.boxes.push(s.box);
    } else if (under) {
      // 줄이 꽉 차서 넘어온 것이면 앞줄에 잇는다. 그 단에서 가장 긴 줄을 단의 너비로 본다
      const mates = body.slice(Math.max(0, n - 12), n + 12)
        .filter((o) => Math.abs(o.box[0] - pb[0]) < .01 && Math.abs(o.h - prev.h) < prev.h * .2);
      const right = Math.max(...mates.map((o) => o.box[2]));
      const full = pb[2] + s.first + low * ratio * .3 >= right - .002
        && pb[2] - pb[0] > prev.h * ratio * 8;
      const centered = Math.abs((pb[0] + pb[2]) - (s.box[0] + s.box[2])) < .02;
      const wraps = Math.abs(prev.h - s.h) < low * .2 && !/[.!?。…]$/.test(prev.text)
        && drop < s.h * 1.95 && full && (centered || (s.box[0] - pb[0] < .01 && pb[0] - s.box[0] < s.h * ratio * 2.2));
      if (wraps) {
        const last = block.lines[block.lines.length - 1];
        last.text += " " + s.text;
        last.boxes.push(s.box);
      } else block.lines.push(line);
    } else {
      block = { box: s.box, lines: [line] };
      blocks.push(block);
    }
    block.box = joinBox(block.box, s.box);
    prev = s;
  });
  return columnOrder(blocks);
}

/** 묶음을 사람이 읽는 차례로 늘어놓는다. PDF에 담긴 차례는 만든 순서라 뒤 항목이 앞설 수 있다. */
function columnOrder(blocks) {
  if (blocks.length < 2) return blocks;
  const split = (list, lo, hi, gap) => {          // 한 방향으로 빈틈이 있는 곳마다 자른다
    const out = [];
    let end = -9;
    for (const b of [...list].sort((a, c) => a.box[lo] - c.box[lo])) {
      if (b.box[lo] > end + gap) out.push([]);
      out[out.length - 1].push(b);
      end = Math.max(end, b.box[hi]);
    }
    return out;
  };
  const rows = split(blocks, 1, 3, -.002);
  const out = [];
  for (let i = 0; i < rows.length;) {
    let j = rows.length, cols = null;
    for (; j > i; j--) {                          // 단이 이어지는 데까지 한꺼번에 본다
      cols = split(rows.slice(i, j).flat(), 0, 2, .012);
      if (cols.length > 1) break;
    }
    if (j > i) { for (const c of cols) out.push(...columnOrder(c)); i = j; }
    else out.push(...rows[i++]);
  }
  return out;
}

/** 읽을 토막들 [{ text, pause(읽은 뒤 쉬는 시간), boxes }]. 길면 크롬이 도중에 멈추므로 짧게 자른다. */
function speechParts(p) {
  const out = [];
  for (const { lines } of readingBlocks(p)) {
    const own = [];
    lines.forEach((line, n) => {
      let t = line.text.replace(/(\d[a-zA-Z가-힣]*)\s*[×✕]\s*(?=\d+[가-힣])/g, "$1 ")       // 100g×3팩 → 100g 3팩
        .replace(/\s*[×✕]\s*(?=\d)/g, " 곱하기 ");
      if (/^\d{1,2}$/.test(t) && +t && lines.length > n + 1) t = +t + "번";          // 항목 앞의 번호
      for (const s of t.match(/.+?(?:[.!?…]+(?=\s|$)|。|$)/g) || []) {
        let rest = s.trim();
        while (rest.length > 140) {
          const at = rest.lastIndexOf(" ", 140);
          own.push({ text: rest.slice(0, at > 40 ? at : 140), pause: 0, boxes: line.boxes });
          rest = rest.slice(at > 40 ? at : 140).trim();
        }
        if (/[\p{L}\p{N}]/u.test(rest)) own.push({ text: rest, pause: PAUSE.sentence, boxes: line.boxes });
      }
      if (own.length) own[own.length - 1].pause = PAUSE.line;
    });
    if (own.length) own[own.length - 1].pause = PAUSE.item;
    out.push(...own);
  }
  return out;
}

/** 지금 읽는 줄에 표시를 한다. */
function markReading(p, boxes) {
  readMark = boxes ? { p, boxes } : null;
  document.querySelectorAll(".hl .say").forEach((e) => e.remove());
  const slot = boxes && [slotL, slotR].find((s) => +s.dataset.page === p);
  if (!slot) return;
  for (const [x0, y0, x1, y1] of boxes) {
    const i = document.createElement("i");
    i.className = "say";
    i.style.cssText = `left:${x0 * 100}%;top:${y0 * 100}%;width:${(x1 - x0) * 100}%;height:${(y1 - y0) * 100}%`;
    slot.querySelector(".hl").appendChild(i);
  }
}

/** 글에 맞는 음성을 고른다. 없으면 null.
 *
 *  브라우저 음성 가운데는 글을 음성 회사 서버로 보내 읽는 것이 있다(localService가 false).
 *  잠긴 이북의 본문이 밖으로 나가면 안 되므로, 그때는 기기 안에서 읽는 음성만 쓴다. */
async function pickVoice(text) {
  const synth = window.speechSynthesis;
  if (!synth) return null;
  for (let i = 0; i < 15 && !synth.getVoices().length; i++) await wait(100);
  const lang = /[가-힣]/.test(text) ? "ko" : /[ぁ-んァ-ン]/.test(text) ? "ja" : /[一-龥]/.test(text) ? "zh" : "en";
  const good = (v) => /natural|premium|enhanced/i.test(v.name) ? 2 : /google/i.test(v.name) ? 1 : 0;
  const found = synth.getVoices()
    .filter((v) => v.lang.toLowerCase().startsWith(lang) && (!lockKey || v.localService))
    .sort((a, b) => good(b) - good(a));
  return found[0] || null;
}

/** 한 토막을 읽는다. 음성이 실제로 나오기 시작했으면 true. */
const speak = (text, voice) => new Promise((r) => {
  utter = new SpeechSynthesisUtterance(text);      // 밖에 붙들어 두지 않으면 도중에 사라진다
  utter.voice = voice;
  utter.lang = voice.lang;
  let began = false;
  utter.onstart = () => { began = true; };
  const t = setTimeout(() => { speechSynthesis.cancel(); r(began); }, 8000 + text.length * 400);
  endVoice = utter.onend = utter.onerror = () => { clearTimeout(t); r(began); };
  speechSynthesis.speak(utter);
});

/** 기기 음성으로 읽는다. 이 쪽에 글자가 없으면 false. */
async function speakPage(p, from, alive) {
  await loadSearch();
  const parts = speechParts(p);
  if (!parts.length || !alive()) return false;
  const voice = await pickVoice(parts.map((s) => s.text).join(" "));
  if (!alive()) return false;
  if (!voice) {
    setReading(false);
    toast("이 기기에는 읽어 줄 음성이 없습니다");
    return false;
  }
  for (readChunk = from; readChunk < parts.length; readChunk++) {
    const part = parts[readChunk];
    markReading(p, part.boxes);
    const began = await speak(part.text, voice);
    if (!alive()) return true;
    if (!began) {                          // 그냥 두면 소리 없이 책장만 넘어간다
      setReading(false);
      toast("음성이 나오지 않아 멈췄습니다");
      return false;
    }
    if (readChunk < parts.length - 1) await wait(part.pause);
    if (!alive()) return true;
  }
  markReading();
  return true;
}

/** 그 쪽을 읽고, 다 읽으면 다음 쪽으로 간다. 펼친 쪽을 다 읽으면 책장을 넘긴다. */
async function readFrom(p, from = 0) {
  const run = ++readRun;
  const alive = () => reading && run === readRun;
  hush();
  readPage = p;
  readChunk = from;
  const spoke = await (M.sound.read.pages ? playRecording(p, alive) : speakPage(p, from, alive)).catch(() => false);
  if (!alive()) return;
  await wait(spoke ? 1300 : 3000);          // 읽을 것이 없는 쪽은 그림을 볼 시간을 준다
  while (alive() && (animating || held)) await wait(150);
  if (!alive()) return;
  const shown = shownPages();
  const nextPage = shown[shown.indexOf(p) + 1];
  if (nextPage) { readFrom(nextPage); return; }
  if (cur >= spreads.length - 1) {
    setReading(false);
    toast("끝까지 읽었습니다");
    return;
  }
  readPage = 0;
  next();                                  // 넘어가면 followReading이 이어서 읽는다
}

/** 쪽이 바뀌면(직접 넘겼든 저절로 넘어갔든) 보이는 쪽부터 읽는다. */
let followTimer = 0;
function followReading() {
  if (!reading || held || animating || shownPages().includes(readPage)) return;
  readRun++;
  hush();
  readPage = shownPages()[0];
  clearTimeout(followTimer);
  followTimer = setTimeout(() => { if (reading) readFrom(shownPages()[0]); }, 250);
}

/** 메모·영상 등을 여는 동안 잠시 멈춘다. 읽던 줄의 표시는 남겨 둔다. */
function holdReading(tell) {
  if (!reading || held) return;
  held = true;
  clearTimeout(followTimer);
  if (M.sound.read.pages) readAudio.pause();
  else {                                   // 음성의 일시정지는 기기마다 달라, 끊고 그 줄부터 다시 읽는다
    readRun++;
    speechSynthesis.cancel();
    endVoice();
  }
  if (bgm) bgm.volume = bgmVolume();
  if (tell) toast("읽어주기를 잠시 멈췄습니다 · 닫으면 이어 읽습니다");
}

/** 열어 둔 것이 모두 닫혔으면 멈춘 곳부터 이어 읽는다. 그사이 쪽을 옮겼으면 그 쪽부터 읽는다. */
function resumeReading() {
  if (!reading || !held || document.hidden || videoBox || $(".panel.open")) return;
  if (animating) { setTimeout(resumeReading, 150); return; }
  held = false;
  if (bgm) bgm.volume = bgmVolume();
  const here = shownPages().includes(readPage);
  if (!here) readFrom(shownPages()[0]);
  else if (!M.sound.read.pages) readFrom(readPage, readChunk);
  else if (readAudio.src && !readAudio.ended) readAudio.play().catch(() => {});
}

function setReading(on) {
  if (on === reading) return;
  reading = on;
  held = false;
  readRun++;
  clearTimeout(followTimer);
  hush();
  if (on) {
    stopPlaying();
    // 휴대폰은 누른 그 순간에 소리를 내야 허락한다. 본문을 받는 동안 허락이 사라지지 않게 한다
    if (M.sound.read.pages) {
      readAudio = readAudio || new Audio();
      readAudio.src = SILENT;
      readAudio.play().catch(() => {});
    } else if (window.speechSynthesis) {
      speechSynthesis.speak(new SpeechSynthesisUtterance(""));
    }
    readFrom(shownPages()[0]);
  }
  if (bgm) bgm.volume = bgmVolume();
  syncSound();
}

/* 메뉴 */
function syncSound() {
  if (!sound) return;
  const state = { bgm: sound.bgm, flip: sound.flip, read: reading };
  $$("#sound-menu [role=switch]").forEach((b) => b.setAttribute("aria-checked", String(state[b.dataset.sound])));
  const vol = $("#sound-vol");
  if (vol) vol.disabled = !sound.bgm;
  const any = (M.sound.bgm && sound.bgm) || (M.sound.flip && sound.flip) || reading;
  const b = $("#btn-sound");
  b.classList.toggle("on", reading);
  b.querySelector("path").setAttribute("d", any || M.sound.read ? ICON_SOUND : ICON_MUTE);
}

function saveSound() {
  try { localStorage.setItem(SOUND_KEY, JSON.stringify(sound)); } catch {}
}

function toggleSound(kind) {
  if (kind === "read") { setReading(!reading); return; }
  sound[kind] = !sound[kind];
  saveSound();
  if (kind === "bgm") sound.bgm ? playBgm() : bgm.pause();
  if (kind === "flip") playFlip();         // 켜면 어떤 소리인지 바로 들려준다
  syncSound();
}

function openSoundMenu(open) {
  const menu = $("#sound-menu");
  if (!menu || !sound) return;
  menu.hidden = !open;
  $("#btn-sound").setAttribute("aria-expanded", String(open));
}

function setupSound() {
  const has = M.sound, box = $("#sound");
  if (!has || !box) return;
  sound = { bgm: true, flip: true, vol: 0.5 };
  try { Object.assign(sound, JSON.parse(localStorage.getItem(SOUND_KEY) || "{}")); } catch {}

  const row = (kind, name) => `<button role="switch" data-sound="${kind}"><span>${name}</span><i></i></button>`;
  $("#sound-menu").innerHTML =
    (has.read ? row("read", "읽어주기") + `<p>보이는 쪽부터 읽고 저절로 넘어갑니다</p>` : "") +
    (has.bgm ? row("bgm", "배경음악") +
      `<input type="range" id="sound-vol" min="0.05" max="1" step="0.05" aria-label="배경음악 크기">` : "") +
    (has.flip ? row("flip", "넘김 소리") : "");
  $$("#sound-menu [role=switch]").forEach((b) => b.onclick = () => toggleSound(b.dataset.sound));

  if (has.bgm) {
    bgm = new Audio();
    bgm.loop = true;
    const vol = $("#sound-vol");
    vol.value = String(sound.vol);
    vol.oninput = () => { sound.vol = +vol.value; bgm.volume = bgmVolume(); saveSound(); };
    // 아이폰은 웹에서 소리 크기를 못 바꾼다. 움직여도 그대로인 막대는 보이지 않게 한다
    bgm.volume = 0.5;
    if (bgm.volume !== 0.5) vol.remove();
    playBgm();
    for (const ev of ["pointerup", "click", "keydown"])
      addEventListener(ev, () => { if (bgm.paused) playBgm(); }, true);
  }

  $("#btn-sound").onclick = () => openSoundMenu($("#sound-menu").hidden);
  addEventListener("pointerdown", (e) => { if (!e.target.closest("#sound")) openSoundMenu(false); }, true);

  // 다른 탭을 보는 동안은 조용히 있다가, 돌아오면 이어서 낸다
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) {
      if (bgm) bgm.pause();
      holdReading();
    } else {
      playBgm();
      resumeReading();
    }
  });
  addEventListener("pagehide", hush);
  box.hidden = false;
  app.classList.add("has-sound");
  syncSound();
}

/* -------------------------------------------------------------------- 영상 */

const posters = new Map();         // 잠긴 이북에서 풀어 둔 썸네일

/** 영상 자리에 썸네일을 깐다. 자리와 비율이 다르면 잘리지 않게 안쪽에 맞춘다. */
async function showPoster(a, { file, v }) {
  const key = "media/" + file;
  const img = new Image();
  img.alt = "";
  a.prepend(img);
  if (!lockKey) { img.src = `./${key}.jpg?v=${v}`; return; }
  if (!posters.has(key)) {
    posters.set(key, loadSealed(key, `./${key}.js?v=${lockRev}`).then((s) => unseal(key, s))
      .then((d) => URL.createObjectURL(new Blob([d], { type: "image/jpeg" }))));
  }
  try { img.src = await posters.get(key); } catch { posters.delete(key); img.remove(); }
}

/** 쪽 위에 넣은 영상을 책 앞에 띄워 튼다. 유튜브는 누르기 전에는 아무것도 불러오지 않는다. */
async function openVideo(v, from) {
  if (videoBox) return;
  stopPlaying();
  holdReading();
  const box = videoBox = document.createElement("div");
  if (bgm) bgm.pause();
  box.id = "video";
  box.setAttribute("role", "dialog");
  box.setAttribute("aria-label", "영상");
  box.innerHTML = `<div class="frame"><p>불러오는 중…</p></div><div class="foot"><button>닫기 ✕</button></div>`;
  const frame = $(".frame", box);
  if (v.tall) box.classList.add("tall");
  let blob = "";

  const close = () => {
    removeEventListener("keydown", onKey, true);
    box.remove();                          // 화면에서 빼면 재생도 멈춘다
    if (blob) URL.revokeObjectURL(blob);
    videoBox = null;
    playBgm();
    resumeReading();
    if (from && from.isConnected) from.focus({ preventScroll: true });
  };
  const onKey = (e) => {
    if (e.key === "Escape") { e.preventDefault(); e.stopImmediatePropagation(); close(); }
  };
  addEventListener("keydown", onKey, true);
  box.onclick = (e) => { if (e.target === box) close(); };
  $("button", box).onclick = close;
  document.body.appendChild(box);
  $("button", box).focus();

  if (v.yt) {
    const at = v.at ? "&start=" + v.at : "";
    const f = document.createElement("iframe");
    f.src = `https://www.youtube-nocookie.com/embed/${v.yt}?autoplay=1&rel=0&playsinline=1${at}`;
    f.allow = "autoplay; encrypted-media; picture-in-picture; fullscreen";
    f.allowFullscreen = true;
    f.referrerPolicy = "strict-origin-when-cross-origin";      // 없으면 유튜브가 재생을 거절한다
    f.title = "영상";
    frame.appendChild(f);
    // 주인이 다른 사이트에서 트는 것을 막아 둔 영상도 있다
    const a = document.createElement("a");
    a.href = `https://youtu.be/${v.yt}` + (v.at ? "?t=" + v.at : "");
    a.target = "_blank";
    a.rel = "noopener noreferrer";
    a.textContent = "유튜브에서 보기";
    $(".foot", box).prepend(a);
    return;
  }
  const el = document.createElement("video");
  el.controls = el.autoplay = el.playsInline = true;
  const failed = () => { frame.innerHTML = "<p>영상을 불러오지 못했습니다.</p>"; };
  el.onerror = failed;
  try {
    const key = "media/" + v.file;
    if (!lockKey) el.src = `./${key}.mp4?v=${v.v}`;
    else {
      const data = await unseal(key, await loadSealed(key, `./${key}.js?v=${lockRev}`));
      if (videoBox !== box) return;        // 받는 사이에 닫았다
      el.src = blob = URL.createObjectURL(new Blob([data], { type: "video/mp4" }));
    }
    frame.appendChild(el);
  } catch { failed(); }
}

/* ------------------------------------------------------------------ 북마크 */

// 같은 서버에 이북이 여러 개 올라가므로 폴더 경로까지 키에 넣어 서로 섞이지 않게 한다
const BM_KEY = "pdf2ebook:bm:" + location.pathname;
let bookmarks = [];

function loadBookmarks() {
  try {
    const raw = JSON.parse(localStorage.getItem(BM_KEY) || "[]");
    bookmarks = [...new Set(raw.filter((n) => Number.isInteger(n) && n >= 1 && n <= M.pageCount))]
                  .sort((a, b) => a - b);
  } catch { bookmarks = []; }
}

function saveBookmarks() {
  // 시크릿 모드나 저장 공간이 꽉 찬 경우에도 화면 동작은 막지 않는다
  try { localStorage.setItem(BM_KEY, JSON.stringify(bookmarks)); } catch {}
}

/** 지금 펼쳐진 쪽 중 북마크에 담긴 쪽 (없으면 null) */
function bookmarkedHere() {
  const s = spreads[cur] || [];
  return [s[0], s[1]].find((p) => p && bookmarks.includes(p)) ?? null;
}

function toggleBookmark() {
  const here = bookmarkedHere();
  let msg;
  if (here) {
    bookmarks = bookmarks.filter((p) => p !== here);
    msg = `${here}쪽 북마크를 해제했습니다`;
  } else {
    const p = firstPageOf(spreads[cur] || [null, 1]) || 1;
    bookmarks = [...bookmarks, p].sort((a, b) => a - b);
    msg = `${p}쪽을 북마크에 담았습니다 · 목차에서 확인`;
  }
  saveBookmarks();
  buildBookmarks();
  syncUI();
  toast(msg);
}

function removeBookmark(p) {
  bookmarks = bookmarks.filter((x) => x !== p);
  saveBookmarks();
  buildBookmarks();
  syncUI();
  toast(`${p}쪽 북마크를 해제했습니다`);
}

function buildBookmarks() {
  const list = $("#bm-list");
  list.innerHTML = "";
  if (!bookmarks.length) {
    const li = document.createElement("li");
    li.className = "empty";
    li.textContent = "아직 없습니다. 위쪽 리본 버튼으로 지금 보는 쪽을 담아 두세요.";
    list.appendChild(li);
    return;
  }
  for (const p of bookmarks) {
    const li = document.createElement("li");
    const go = document.createElement("button");
    go.className = "go";
    go.textContent = p + "쪽";
    go.onclick = () => { goToPage(p); if (innerWidth < 820) closePanels(); };
    const del = document.createElement("button");
    del.className = "del";
    del.textContent = "✕";
    del.title = p + "쪽 북마크 삭제";
    del.setAttribute("aria-label", p + "쪽 북마크 삭제");
    del.onclick = () => removeBookmark(p);
    li.append(go, del);
    list.appendChild(li);
  }
}

/* ------------------------------------------------------------------ 쪽 메모 */

// 북마크처럼 이 브라우저에만 남는다. { "쪽": "글" }
const MEMO_KEY = "pdf2ebook:memo:" + location.pathname;
let memos = {};
let memoPage = 0;          // 메모 칸이 가리키는 쪽
let memoWarned = false;

function loadMemos() {
  try {
    const raw = JSON.parse(localStorage.getItem(MEMO_KEY) || "{}");
    memos = Object.fromEntries(Object.entries(raw)
      .filter(([p, t]) => +p >= 1 && typeof t === "string" && t.trim()));
  } catch {}                // 저장소를 못 읽으면 화면에 있던 메모를 그대로 둔다
}

function setMemo(p, text) {
  loadMemos();              // 다른 탭에서 적은 메모를 덮어쓰지 않도록 다시 읽고 고친다
  if (text.trim()) memos[p] = text;
  else delete memos[p];
  try { localStorage.setItem(MEMO_KEY, JSON.stringify(memos)); }
  catch {
    if (!memoWarned) toast("이 브라우저에서는 메모가 저장되지 않습니다");
    memoWarned = true;
  }
  buildMemos();
  markMemo(slotL);
  markMemo(slotR);
  syncMemo();
}

/** 메모가 있는 쪽 모서리에 표시를 붙인다. 누르면 그 메모가 열린다. */
function markMemo(slot) {
  slot.querySelector(".memo-mark")?.remove();
  const p = +slot.dataset.page;
  if (!p || !memos[p]) return;
  const b = document.createElement("button");
  b.className = "memo-mark";
  b.title = b.ariaLabel = p + "쪽 메모 보기";
  b.onclick = () => { memoPage = p; togglePanel("memo", true); };
  slot.querySelector(".linklayer").appendChild(b);
}

/** 메모 칸과 버튼을 지금 펼쳐진 쪽에 맞춘다. */
function syncMemo() {
  const shown = (spreads[cur] || []).filter(Boolean);
  $("#btn-memo").classList.toggle("on", shown.some((p) => memos[p]));
  if (!$("#panel-memo").classList.contains("open")) return;
  if (!shown.includes(memoPage)) memoPage = shown[0] || 1;
  const tabs = $("#memo-pages");
  tabs.innerHTML = "";
  for (const p of shown) {
    const b = document.createElement("button");
    b.textContent = p + "쪽";
    b.setAttribute("aria-pressed", String(p === memoPage));
    b.onclick = () => { memoPage = p; syncMemo(); $("#memo-text").focus(); };
    tabs.appendChild(b);
  }
  const t = $("#memo-text");
  t.setAttribute("aria-label", memoPage + "쪽 메모");
  const text = memos[memoPage] || "";
  if (t.value !== text && (text || t.value.trim() || document.activeElement !== t)) t.value = text;
}

function buildMemos() {
  const list = $("#memo-list");
  list.innerHTML = "";
  const pages = Object.keys(memos).map(Number)
    .filter((p) => p <= M.pageCount).sort((a, b) => a - b);
  if (!pages.length) {
    const li = document.createElement("li");
    li.className = "empty";
    li.textContent = "아직 없습니다.";
    list.appendChild(li);
    return;
  }
  for (const p of pages) {
    const li = document.createElement("li");
    const go = document.createElement("button");
    go.className = "go";
    const no = document.createElement("b"), text = document.createElement("span");
    no.textContent = p + "쪽";
    text.textContent = memos[p];
    go.append(no, text);
    go.onclick = () => { memoPage = p; goToPage(p); syncMemo(); if (innerWidth < 820) closePanels(); };
    const del = document.createElement("button");
    del.className = "del";
    del.textContent = "✕";
    del.title = p + "쪽 메모 삭제";
    del.setAttribute("aria-label", p + "쪽 메모 삭제");
    del.onclick = () => { if (confirm(p + "쪽 메모를 지울까요?")) setMemo(p, ""); };
    li.append(go, del);
    list.appendChild(li);
  }
}

/* ------------------------------------------------------------ 쪽 링크 공유 */

/** p쪽이 바로 열리는 주소. 만들 수 없으면 null.
 *  내 PC에서 더블클릭해 연 file:// 주소는 남이 못 여니 «올릴 주소»로 대신한다. */
function pageLink(p) {
  const base = /^https?:$/.test(location.protocol)
    ? location.href
    : (window.EBOOK_MANIFEST || M).siteUrl || M.siteUrl;
  return base ? base.split("#")[0] + "#p=" + p : null;
}

async function copyText(text) {
  try { await navigator.clipboard.writeText(text); return true; } catch {}
  // http:// 주소에서는 위 기능이 막혀 있어 예전 방식으로 한 번 더 해 본다
  const back = document.activeElement;
  const t = document.createElement("textarea");
  t.value = text;
  t.readOnly = true;
  t.style.cssText = "position:fixed;top:0;left:0;opacity:0;font-size:16px";
  document.body.appendChild(t);
  t.select();
  let ok = false;
  try { ok = document.execCommand("copy"); } catch {}
  t.remove();
  back?.focus?.({ preventScroll: true });
  return ok;
}

/** 휴대폰·태블릿은 기기의 공유 창(카카오톡·문자 등)을 띄우고, PC는 주소를 복사한다. */
async function sharePage(p) {
  closeShareMenu();
  const url = pageLink(p);
  if (!url) { toast("서버에 올린 뒤에 공유할 수 있습니다"); return; }
  if (navigator.share && matchMedia("(pointer: coarse)").matches) {
    try { await navigator.share({ title: `${M.title} ${p}쪽`, url }); return; }
    catch (err) { if (err.name === "AbortError") return; }   // 사용자가 공유 창을 닫음
  }
  if (await copyText(url)) toast(`${p}쪽 링크를 복사했습니다`);
  else window.prompt("아래 주소를 복사해 주세요", url);
}

const closeShareMenu = () => {
  $("#share-menu").hidden = true;
  $("#btn-share").setAttribute("aria-expanded", "false");
};

/** 한 쪽만 보이면 바로 공유하고, 두 쪽이 펼쳐져 있으면 어느 쪽인지 고르게 한다. */
function onShare() {
  const menu = $("#share-menu");
  if (!menu.hidden) { closeShareMenu(); return; }
  stopPlaying();                       // 고르는 사이에 쪽이 넘어가지 않게
  const pages = (spreads[cur] || []).filter(Boolean);
  if (pages.length < 2) { sharePage(pages[0] || 1); return; }
  menu.innerHTML = "";
  for (const p of pages) {
    const b = document.createElement("button");
    b.textContent = `${p}쪽 링크 공유`;
    b.onclick = () => sharePage(p);
    menu.appendChild(b);
  }
  menu.hidden = false;
  $("#btn-share").setAttribute("aria-expanded", "true");
  menu.firstChild.focus();
}

/* -------------------------------------------------------------------- 인쇄 */

/** 지금 펼쳐진 쪽을 인쇄한다.
 *
 *  zoom(2600px)이면 A4 폭 기준 300 DPI가 넘어 인쇄용으로 충분하다. deep(5200px)은
 *  그 두 배지만 종이에서는 차이가 없고, 한 장 펼치는 데만 메모리를 140MB 가까이
 *  써서 약한 기기에서는 인쇄가 통째로 실패한다.
 */
async function printSpread() {
  const s = spreads[cur];
  if (!s) return;
  const pages = [s[0], s[1]].filter(Boolean);
  const tier = ["zoom", "deep", "base"].find((t) => M.tiers[t]) || "base";

  toast(pages.length > 1 ? `${pages.join("–")}쪽 인쇄 준비 중…` : `${pages[0]}쪽 인쇄 준비 중…`);

  const area = $("#printarea");
  area.innerHTML = "";
  for (const p of pages) {
    const im = document.createElement("img");
    showImg(im, tier, p);
    im.alt = p + "쪽";
    area.appendChild(im);
  }

  // 다 받기 전에 인쇄 대화상자를 띄우면 빈 종이가 나온다.
  // (requestAnimationFrame은 탭이 뒤에 있을 때 아예 돌지 않아 여기서는 못 쓴다)
  await Promise.all(pages.map((p) => preload(tier, p)));
  if (lockKey) await Promise.all($$("img", area).map((im) => im.decode().catch(() => {})));
  await new Promise((r) => setTimeout(r, 60));
  print();
}

/* --------------------------------------------------------------- UI 동기화 */

function setNavDisabled(force) {
  $("#btn-prev").disabled = force || cur === 0;
  $("#btn-next").disabled = force || cur === spreads.length - 1;
}

function syncUI() {
  closeShareMenu();      // 쪽이 바뀌면 메뉴에 적힌 쪽 번호가 맞지 않는다
  const s = spreads[cur] || [null, 1];
  const shown = [s[0], s[1]].filter(Boolean);
  pageInput.value = shown.join("–");
  // 끄는 중에 값을 덮어쓰면 두 쪽 보기에서 손잡이가 짝수 쪽으로 튕겨 버벅인다
  if (!sliding) slider.value = String(firstPageOf(s) || 1);
  $("#zoom-level").textContent = Math.round(scale * 100) + "%";
  setNavDisabled(false);
  const marked = bookmarkedHere() != null;
  const bm = $("#btn-bookmark");
  bm.classList.toggle("on", marked);
  bm.setAttribute("aria-pressed", String(marked));
  bm.title = marked ? "북마크 해제 (B)" : "북마크 (B)";
  // 색만 CSS에 맡기지 않고 리본 채움도 직접 준다 (스타일이 안 실려도 상태가 보이도록)
  bm.querySelector("path").setAttribute("fill", marked ? "currentColor" : "none");
  syncMemo();
  followReading();
  $$("#thumb-grid .thumb").forEach((t) => {
    t.classList.toggle("current", shown.includes(+t.dataset.page));
  });
}

function pushHash() {
  const p = firstPageOf(spreads[cur] || [null, 1]) || 1;
  history.replaceState(null, "", "#p=" + p);
}

/* ---------------------------------------------------------------- 패널 */

function togglePanel(name, force) {
  const panel = $("#panel-" + name);
  if (!panel) return;
  const willOpen = force ?? !panel.classList.contains("open");

  $$(".panel").forEach((p) => {
    if (p !== panel) { p.classList.remove("open"); p.hidden = true; }
  });
  $$(".tool[data-panel]").forEach((b) =>
    b.setAttribute("aria-expanded", String(b.dataset.panel === name && willOpen)));

  // 메모는 지면을 보면서 적으므로, 넓은 화면에서는 책을 가리지 않고 옆으로 비킨다
  app.classList.toggle("memo-open", name === "memo" && willOpen);

  if (willOpen) {
    panel.hidden = false;
    panel.getBoundingClientRect();
    panel.classList.add("open");
    app.classList.add("panel-open");
    holdReading(true);
    if (name === "thumbs") buildThumbs();
    if (name === "memo") {
      stopPlaying();
      syncMemo();
      // 휴대폰에서는 자판이 바로 올라와 목록을 가리므로, 칸을 눌렀을 때만 뜨게 둔다
      if (!matchMedia("(pointer: coarse)").matches) setTimeout(() => $("#memo-text").focus(), 260);
    }
    if (name === "search") { loadSearch(); setTimeout(() => $("#search-input").focus(), 260); }
  } else {
    panel.classList.remove("open");
    app.classList.remove("panel-open");
    resumeReading();
    setTimeout(() => { if (!panel.classList.contains("open")) panel.hidden = true; }, 280);
  }
}

const closePanels = () => $$(".panel.open").forEach((p) => togglePanel(p.id.slice(6), false));

/* 썸네일 */
let thumbsBuilt = false;
function buildThumbs() {
  if (thumbsBuilt) return;
  thumbsBuilt = true;
  const grid = $("#thumb-grid");
  const frag = document.createDocumentFragment();
  // 잠긴 이북은 loading="lazy"를 쓸 수 없어, 화면에 가까워진 것만 직접 푼다
  const near = lockKey && new IntersectionObserver((es) => {
    for (const e of es) if (e.isIntersecting) {
      near.unobserve(e.target);
      showImg(e.target, "thumb", +e.target.parentNode.dataset.page);
    }
  }, { rootMargin: "300px" });
  for (let p = 1; p <= M.pageCount; p++) {
    const b = document.createElement("button");
    b.className = "thumb";
    b.dataset.page = String(p);
    b.innerHTML = near ? `<img alt="${p}쪽"><span>${p}</span>`
      : `<img loading="lazy" alt="${p}쪽" src="${pageURL("thumb", p)}"><span>${p}</span>`;
    if (near) near.observe(b.firstChild);
    b.onclick = () => { goToPage(p); if (innerWidth < 820) closePanels(); };
    frag.appendChild(b);
  }
  grid.appendChild(frag);
  syncUI();
}

/* 목차 */
function buildTOC() {
  const list = $("#toc-list");
  if (!M.toc.length) {
    list.innerHTML =
      `<p class="hint" style="color:var(--fg-dim);padding:8px 4px;font-size:12.5px">
         이 PDF에는 목차 정보가 없습니다. 왼쪽 위 <b>쪽 미리보기</b>를 이용하세요.
       </p>`;
    return;
  }
  for (const it of M.toc) {
    const li = document.createElement("li");
    const b = document.createElement("button");
    b.className = "lv" + Math.min(3, it.level);
    b.innerHTML = `<span class="t"></span><span class="p">${it.page}</span>`;
    b.querySelector(".t").textContent = it.title;
    b.onclick = () => { goToPage(it.page); if (innerWidth < 820) closePanels(); };
    li.appendChild(b);
    list.appendChild(li);
  }
}

/* ------------------------------------------------------------------- 검색 */

let searchLoading = null;
function loadSearch() {
  if (searchData || searchLoading) return searchLoading;
  // search.js를 <script>로 읽는다(file://·json 차단 서버 대응). 없으면 search.json.
  const viaScript = new Promise((ok, fail) => {
    if (window.EBOOK_SEARCH) return ok(window.EBOOK_SEARCH);
    const s = document.createElement("script");
    const v = lockKey ? lockRev : M.searchRev;
    s.src = "./search.js" + (v ? "?v=" + v : "");
    s.onload = () => window.EBOOK_SEARCH ? ok(window.EBOOK_SEARCH) : fail();
    s.onerror = fail;
    document.head.appendChild(s);
  });
  searchLoading = viaScript
    .catch(() => fetch("./search.json" + (M.searchRev ? "?v=" + M.searchRev : "")).then((r) => r.json()))
    .then((d) => lockKey ? unsealJSON("search", d.data) : d)
    .then((d) => { searchData = d; if ($("#search-input").value) runSearch(); })
    .catch(() => { $("#search-results").innerHTML =
      `<p class="hint">검색 데이터를 불러오지 못했습니다.</p>`; });
  return searchLoading;
}

const esc = (s) => s.replace(/[&<>"]/g, (c) =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

function runSearch() {
  const box = $("#search-results");
  const q = $("#search-input").value.trim();
  if (!q) { box.innerHTML = `<p class="hint">검색어를 입력하세요.</p>`; return; }
  if (!searchData) { box.innerHTML = `<p class="hint">준비 중…</p>`; return; }

  const needle = q.toLowerCase();
  const frag = document.createDocumentFragment();
  let hits = 0;

  searchData.forEach((pg, i) => {
    const lower = pg.text.toLowerCase();
    let at = lower.indexOf(needle);
    if (at < 0) return;
    hits++;
    const start = Math.max(0, at - 34);
    const snip = pg.text.slice(start, at + needle.length + 60);
    const rel = at - start;
    const html = (start ? "…" : "") + esc(snip.slice(0, rel)) +
      "<mark>" + esc(snip.slice(rel, rel + q.length)) + "</mark>" +
      esc(snip.slice(rel + q.length)) + "…";
    const btn = document.createElement("button");
    btn.className = "result";
    btn.innerHTML = `<b>${i + 1}쪽</b> · ${html}`;
    btn.onclick = () => {
      goToPage(i + 1);
      setTimeout(() => highlight(i + 1, q), Math.abs(spreadOfPage(i + 1) - cur) > 1 ? 60 : FLIP_MS + 40);
      if (innerWidth < 820) closePanels();
    };
    frag.appendChild(btn);
  });

  box.innerHTML = "";
  if (!hits) { box.innerHTML = `<p class="hint">'${esc(q)}' 검색 결과가 없습니다.</p>`; return; }
  const head = document.createElement("p");
  head.className = "hint";
  head.textContent = `${hits}개 쪽에서 발견`;
  box.append(head, frag);
}

function highlight(page, q) {
  if (!searchData) return;
  const slot = [slotL, slotR].find((s) => +s.dataset.page === page);
  if (!slot) return;
  const layer = slot.querySelector(".hl");
  layer.innerHTML = "";
  const needle = q.toLowerCase();
  for (const [x0, y0, x1, y1, w] of searchData[page - 1].words) {
    if (!w.toLowerCase().includes(needle)) continue;
    const i = document.createElement("i");
    i.style.cssText =
      `left:${x0 * 100}%;top:${y0 * 100}%;width:${(x1 - x0) * 100}%;height:${(y1 - y0) * 100}%`;
    layer.appendChild(i);
  }
  setTimeout(() => { layer.innerHTML = ""; }, 4200);
}

/* ------------------------------------------------------------ 입력 처리 */

function bindEvents() {
  $("#btn-next").onclick = () => { stopPlaying(); next(); };
  $("#btn-prev").onclick = () => { stopPlaying(); prev(); };
  $("#btn-first").onclick = () => { stopPlaying(); goToSpread(0); };
  $("#btn-last").onclick  = () => { stopPlaying(); goToSpread(spreads.length - 1); };

  $("#btn-zoom-in").onclick  = () => { stopPlaying(); setZoom(scale * 1.5); };
  $("#btn-zoom-out").onclick = () => setZoom(scale / 1.5);

  $("#btn-play").onclick = togglePlay;
  $("#btn-bookmark").onclick = toggleBookmark;
  $("#memo-text").oninput = (e) => setMemo(memoPage, e.target.value);
  $("#btn-share").onclick = onShare;
  addEventListener("pointerdown", (e) => {
    if (!e.target.closest(".share")) closeShareMenu();
  }, true);
  $("#btn-print").onclick = printSpread;
  // 인쇄가 끝나면 큰 이미지를 붙들고 있을 이유가 없다
  addEventListener("afterprint", () => { $("#printarea").innerHTML = ""; });

  $("#btn-spread").onclick = () => {
    if (slideView()) return;
    onePageForced = !decideOnePage();
    layout();
    render(true);
  };

  $("#btn-full").onclick = () => {
    if (document.fullscreenElement) document.exitFullscreen();
    else document.documentElement.requestFullscreen?.();
  };

  $$(".tool[data-panel]").forEach((b) => b.onclick = () => togglePanel(b.dataset.panel));
  $$(".panel .close").forEach((b) => b.onclick = () => closePanels());
  $("#scrim").onclick = closePanels;

  // 끄는 동안: 쪽 번호는 바로 보여 주고, 화면은 잠깐 멎을 때마다 애니메이션 없이 옮긴다
  let slideTimer = 0;
  const slideTo = () => jumpToSpread(spreadOfPage(clamp(+slider.value, 1, M.pageCount)));
  slider.oninput = () => {
    stopPlaying();
    sliding = true;
    const s = spreads[spreadOfPage(clamp(+slider.value, 1, M.pageCount))] || [];
    pageInput.value = [s[0], s[1]].filter(Boolean).join("–");
    clearTimeout(slideTimer);
    slideTimer = setTimeout(slideTo, 40);
  };
  slider.onchange = () => {
    clearTimeout(slideTimer);
    sliding = false;
    slideTo();
  };
  slider.addEventListener("pointerup", () => { sliding = false; });
  slider.addEventListener("blur", () => { sliding = false; syncUI(); });

  $("#zoom-level").onclick = () => setZoom(1);
  pageInput.onchange = () => { stopPlaying(); goToPage(pageInput.value.split(/[–-]/)[0]); };
  pageInput.onfocus = () => pageInput.select();

  let searchTimer;
  $("#search-input").oninput = () => {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(runSearch, 180);
  };

  // 키보드
  addEventListener("keydown", (e) => {
    if (videoBox) return;                  // 영상을 보는 동안 책장이 넘어가지 않게 한다
    const typing = /^(INPUT|TEXTAREA)$/.test(e.target.tagName);
    if (typing) {
      if (e.key === "Escape") { e.target.blur(); closePanels(); }
      return;
    }
    if (e.key === "Escape" && !$("#share-menu").hidden) {
      closeShareMenu();
      $("#btn-share").focus();
      return;
    }
    if (e.key === "Escape" && sound && !$("#sound-menu").hidden) {
      openSoundMenu(false);
      $("#btn-sound").focus();
      return;
    }
    if (/^(BUTTON)$/.test(e.target.tagName) && e.key === " " && e.target.closest("#sound")) return;
    // Ctrl+L(주소창)·Cmd+L은 브라우저에 맡긴다
    if (/^[lLㅣ]$/.test(e.key) && !e.ctrlKey && !e.metaKey && !e.altKey) { onShare(); return; }
    switch (e.key) {
      case "ArrowRight": case "PageDown": case " ": e.preventDefault(); stopPlaying(); next(); break;
      case "ArrowLeft":  case "PageUp":            e.preventDefault(); stopPlaying(); prev(); break;
      case "Home": stopPlaying(); goToSpread(0); break;
      case "End":  stopPlaying(); goToSpread(spreads.length - 1); break;
      case "Escape": scale > 1 ? setZoom(1) : (playTimer ? setPlaying(false) : closePanels()); break;
      case "+": case "=": setZoom(scale * 1.5); break;
      case "-": setZoom(scale / 1.5); break;
      case "0": setZoom(1); break;
      case "t": case "T": case "ㅅ": togglePanel("thumbs"); break;
      case "c": case "C": case "ㅊ": togglePanel("toc"); break;
      case "f": case "F": case "ㄹ": e.preventDefault(); togglePanel("search"); break;
      case "d": case "D": case "ㅇ": $("#btn-spread").click(); break;
      case "s": case "S": case "ㄴ": togglePlay(); break;
      case "b": case "B": case "ㅠ": toggleBookmark(); break;
      case "m": case "M": case "ㅡ": e.preventDefault(); togglePanel("memo"); break;
      case "a": case "A": case "ㅁ": if (sound) openSoundMenu($("#sound-menu").hidden); break;
      case "p": case "P": case "ㅔ": e.preventDefault(); printSpread(); break;
    }
  });

  // 휠: 확대 중이면 이동, 아니면 쪽 넘김 / Ctrl+휠은 항상 확대
  let wheelLock = 0;
  stage.addEventListener("wheel", (e) => {
    if (e.ctrlKey) {
      e.preventDefault();
      setZoom(scale * (e.deltaY < 0 ? 1.12 : 1 / 1.12), e.clientX, e.clientY);
      return;
    }
    if (scale > 1) {
      e.preventDefault();
      panX -= e.deltaX; panY -= e.deltaY;
      clampPan(); applyTransform(true);
      return;
    }
    const now = Date.now();
    if (now < wheelLock || Math.abs(e.deltaY) < 8) return;
    wheelLock = now + FLIP_MS;
    stopPlaying();
    e.deltaY > 0 ? next() : prev();
  }, { passive: false });

  // 포인터: 드래그 이동 / 스와이프 / 핀치
  const pts = new Map();
  let start = null, pinchStart = null;

  // 더블클릭(확대)이나 마우스 끌기로 글자 선택이 생기면, 다음 드래그를 브라우저가
  // '선택 영역 끌어 놓기'로 가로챈다(dragstart → pointercancel). 그러면 확대 후
  // 드래그가 한두 번 움찔하고 멈춘다. 책 위에서는 선택·기본 끌기를 막는다.
  stage.addEventListener("dragstart", (e) => e.preventDefault());
  stage.addEventListener("selectstart", (e) => {
    if (!e.target.closest || !e.target.closest("input, textarea")) e.preventDefault();
  });

  stage.addEventListener("pointerdown", (e) => {
    if (e.target.closest("a, button, input")) return;
    const sel = window.getSelection && getSelection();
    if (sel && sel.rangeCount) sel.removeAllRanges();
    pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
    stage.setPointerCapture(e.pointerId);
    if (pts.size === 2) {
      const [a, b] = [...pts.values()];
      pinchStart = { d: Math.hypot(a.x - b.x, a.y - b.y), s: scale };
    } else {
      start = { x: e.clientX, y: e.clientY, panX, panY, t: Date.now(), moved: false };
      if (scale > 1) stage.classList.add("grabbing");
    }
  });

  stage.addEventListener("pointermove", (e) => {
    if (!pts.has(e.pointerId)) return;
    pts.set(e.pointerId, { x: e.clientX, y: e.clientY });

    if (pts.size === 2 && pinchStart) {
      const [a, b] = [...pts.values()];
      const d = Math.hypot(a.x - b.x, a.y - b.y);
      setZoom(pinchStart.s * (d / pinchStart.d), (a.x + b.x) / 2, (a.y + b.y) / 2);
      return;
    }
    if (!start) return;
    const dx = e.clientX - start.x, dy = e.clientY - start.y;
    if (Math.hypot(dx, dy) > 6) start.moved = true;
    if (scale > 1) {
      panX = start.panX + dx; panY = start.panY + dy;
      clampPan(); applyTransform(true);
    }
  });

  const endPointer = (e) => {
    if (!pts.has(e.pointerId)) return;
    pts.delete(e.pointerId);
    stage.classList.remove("grabbing");
    if (pts.size < 2) pinchStart = null;
    if (!start) return;

    const dx = e.clientX - start.x, dy = e.clientY - start.y;
    const quick = Date.now() - start.t < 600;
    if (scale === 1 && Math.abs(dx) > 55 && Math.abs(dx) > Math.abs(dy) * 1.4 && quick) {
      stopPlaying();
      dx < 0 ? next() : prev();
    } else if (!start.moved && scale === 1) {
      // 여백을 탭하면 페이지 넘김 (본문 위 탭은 무시)
      const r = book.getBoundingClientRect();
      if (e.clientX < r.left) { stopPlaying(); prev(); }
      else if (e.clientX > r.right) { stopPlaying(); next(); }
    }
    start = null;
  };
  stage.addEventListener("pointerup", endPointer);
  stage.addEventListener("pointercancel", endPointer);

  stage.addEventListener("dblclick", (e) => {
    e.preventDefault();
    setZoom(scale > 1 ? 1 : 2.4, e.clientX, e.clientY);
  });

  stage.addEventListener("contextmenu", (e) => {
    if (e.target.tagName === "IMG") e.preventDefault();
  });

  addEventListener("hashchange", () => {
    const m = location.hash.match(/p=(\d+)/);
    if (m) {
      const target = spreadOfPage(clamp(+m[1], 1, M.pageCount));
      if (target !== cur) goToSpread(target);
    }
  });

  // 창 크기 변경뿐 아니라 무대 자체의 크기 변화(모바일 주소창 접힘, 분할 화면,
  // 전체화면 전환)에도 반응해야 하므로 ResizeObserver를 기준으로 삼는다.
  let rt, lastW = 0, lastH = 0;
  const relayout = () => {
    const w = viewport.clientWidth, h = viewport.clientHeight;
    if (!w || !h || (w === lastW && h === lastH)) return;
    lastW = w; lastH = h;
    // 크기 재계산은 손이 멎은 뒤에 하되, 가운데 자리는 바로 따라가게 한다
    if (!animating) applyTransform(true);
    clearTimeout(rt);
    rt = setTimeout(() => { layout(); render(true); }, 100);
  };
  new ResizeObserver(relayout).observe(viewport);
  addEventListener("resize", relayout);
  addEventListener("orientationchange", () => setTimeout(relayout, 250));
}

/* -------------------------------------------------------------------- 시작 */

/** 비밀번호 창을 띄우고, 맞게 입력하면 풀린 manifest를 돌려준다.
 *
 *  비밀번호가 맞는지 따로 견줄 값은 어디에도 두지 않는다. 틀린 열쇠로는 풀기 자체가
 *  실패하므로 그것으로 판정한다. 새로고침하면 다시 묻는다(이 PC에 남기지 않는다).
 */
function askPassword(pub) {
  const box = document.createElement("form");
  box.id = "lock";
  box.innerHTML =
    `<h2></h2><p>비밀번호를 입력하면 열립니다.</p>
     <input type="password" aria-label="비밀번호" autocomplete="off" required>
     <button>열기</button><p class="msg" role="alert"></p>`;
  box.querySelector("h2").textContent = pub.title;
  const input = $("input", box), btn = $("button", box), msg = $(".msg", box);
  $("#loader").hidden = true;
  document.body.appendChild(box);

  const why =
    !(window.crypto && crypto.subtle)
      ? "이 주소에서는 열 수 없습니다. https:// 로 시작하는 주소로 접속해 주세요."
    : "";
  if (why) { input.disabled = btn.disabled = true; msg.textContent = why; }
  else input.focus();

  return new Promise((done) => {
    box.onsubmit = async (e) => {
      e.preventDefault();
      if (btn.disabled) return;
      btn.disabled = true;
      msg.textContent = "확인 중…";
      try {
        const L = pub.locked;
        const salt = Uint8Array.from(L.salt.match(/../g), (h) => parseInt(h, 16));
        // 앞뒤 공백·한글 표기 통일은 lockbook.py의 normalize와 똑같아야 한다
        const pw = new TextEncoder().encode(input.value.normalize("NFC").trim());
        const base = await crypto.subtle.importKey("raw", pw, "PBKDF2", false, ["deriveKey"]);
        lockKey = await crypto.subtle.deriveKey(
          { name: "PBKDF2", hash: "SHA-256", salt, iterations: L.iterations },
          base, { name: "AES-GCM", length: 256 }, false, ["decrypt"]);
        const m = await unsealJSON("manifest", L.data);
        lockRev = L.salt.slice(0, 8);
        m.title = pub.title;               // 제목만 바꾸면 겉의 제목만 바뀐다
        m.view = pub.view;                 // 보기 방식도 겉에 적힌 것을 따른다
        box.remove();
        $("#loader").hidden = false;
        done(m);
      } catch (err) {
        lockKey = null;
        btn.disabled = false;
        msg.textContent = "비밀번호가 맞지 않습니다.";
        input.select();
      }
    };
  });
}

/** 돌아갈 책장 주소. 책장에서 연 것이 아니면 "".
 *
 *  책장 폴더에 함께 담긴 이북은 manifest에 적혀 있다(inside). 따로 올려 둔 이북은 책장이
 *  주소 끝에 ?shelf=… 를 붙여 연다. 아무 주소나 넣어 남을 속이는 데 쓰지 못하게, 같은
 *  사이트이거나 방금 떠나온 사이트일 때만 믿는다. 읽은 뒤에는 주소창에서 지운다. */
function shelfAddress(inside) {
  if (inside) return inside;
  const key = "pdf2ebook:shelf:" + location.pathname;
  const here = new URL(location.href);
  const given = here.searchParams.get("shelf");
  let ok = "";
  if (given) {
    try {
      const u = new URL(given);
      const from = document.referrer ? new URL(document.referrer).origin : "";
      if (/^https?:$/.test(u.protocol) && (u.origin === location.origin || u.origin === from)) ok = u.href;
    } catch {}
    here.searchParams.delete("shelf");
    history.replaceState(null, "", here.pathname + here.search + here.hash);
  }
  try {
    if (ok) sessionStorage.setItem(key, ok);         // 새로고침해도 버튼이 남게
    else ok = sessionStorage.getItem(key) || "";
  } catch {}
  return ok;
}

/** 이북을 열 때 고객사 로고를 잠깐 보여 준다. 누르거나 아무 키나 치면 바로 넘어간다.
 *  새로고침할 때마다 나오면 성가시므로 탭 하나에서 한 번만 보여 준다. */
async function showIntro(logo) {
  if (!logo) return;
  const key = "pdf2ebook:intro:" + location.pathname;
  try {
    if (sessionStorage.getItem(key) === logo.v) return;
    sessionStorage.setItem(key, logo.v);
  } catch {}

  const box = document.createElement("div");
  box.id = "intro";
  box.style.background = logo.bg;
  const img = new Image();
  img.alt = "";
  img.src = logo.src;
  box.appendChild(img);
  document.body.appendChild(box);

  let onKey;
  const skip = new Promise((done) => {
    box.onclick = done;
    onKey = (e) => {
      if (e.ctrlKey || e.metaKey || e.altKey) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      done();
    };
    addEventListener("keydown", onKey, true);
  });
  const play = async () => {
    // 로고를 못 받아도 책은 열려야 한다
    const ok = await Promise.race([img.decode().then(() => true, () => false), wait(3000)]);
    if (!ok) return;
    box.classList.add("show");
    await wait(1700);
  };
  await Promise.race([skip, play()]);
  removeEventListener("keydown", onKey, true);
  box.classList.add("out");
  await wait(350);
  box.remove();
}

async function init() {
  // manifest.js(<script>로 읽힘)가 있으면 그것을 쓴다. file://로 더블클릭해 열 때와
  // .json을 막거나 모르는 서버에서도 열리게 하려는 것. 없으면 예전처럼 json을 읽는다.
  try {
    M = window.EBOOK_MANIFEST ||
        await fetch("./manifest.json").then((r) => r.json());
  } catch (err) {
    $("#loader").innerHTML =
      "<span>이북 정보(manifest.js)를 불러오지 못했습니다.<br>" +
      "폴더 안의 파일이 모두 함께 있는지 확인해 주세요.</span>";
    return;
  }

  document.title = M.title;
  const shelf = shelfAddress(M.shelf);      // 책장에 담길 때 잠긴 이북이라도 겉에만 적힌다
  if (M.locked) M = await askPassword(M);
  showIntro(M.logo);        // 기다리지 않는다. 로고가 보이는 동안 뒤에서 책을 준비한다
  $("#title").textContent = M.title;
  if (shelf) {
    $("#btn-shelf").href = shelf;
    $("#btn-shelf").hidden = false;
    app.classList.add("in-shelf");
  }
  $("#pagetotal").textContent = M.pageCount + "쪽";
  slider.max = String(M.pageCount);

  // index.html·viewer.js만 올리고 viewer.css를 빠뜨리면 아이콘이 겹쳐 보이고
  // 인쇄 레이아웃이 통째로 어긋난다. 조용히 깨지므로 시작할 때 짚어 준다.
  const probe = $("#toast");
  if (!probe || getComputedStyle(probe).position !== "absolute") {
    console.warn("[pdf2ebook] index.html·viewer.js·viewer.css의 버전이 서로 맞지 않습니다. " +
                 "세 파일을 항상 함께 올려 주세요.");
  }

  onePage = decideOnePage();
  buildSpreads();
  buildTOC();
  loadBookmarks();
  buildBookmarks();
  loadMemos();
  buildMemos();

  const m = location.hash.match(/p=(\d+)/);
  cur = m ? spreadOfPage(clamp(+m[1], 1, M.pageCount)) : 0;

  layout();
  render(true);
  bindEvents();
  setupSound();

  // 첫 화면 이미지가 실제로 그려진 뒤에 로더를 걷는다
  const s = spreads[cur];
  await Promise.all([preload("base", s[0]), preload("base", s[1])]);
  app.classList.remove("loading");
  render(true);
}

init();
})();
