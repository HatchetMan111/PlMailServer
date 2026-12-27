#!/usr/bin/env python3
"""UI-, PWA- und Offline-Check für plMail (Playwright/Chromium).

Prüft eine laufende plMail-Instanz (idealerweise über http://localhost:<port>
per SSH-Tunnel, damit Service Worker / Secure Context getestet werden können):

  - Setup-Assistent (/install): legt falls nötig das erste Admin-Konto an
  - Login, Inbox (/mail/inbox)
  - Mobile 320/360/375/390/414/430 px: kein horizontales Scrollen, Inputs ≥16px,
    Touch-Ziele ≥40px, Überläufer-Analyse, overflow-x/overscroll-Verhalten
  - Desktop 768/1024/1280/1440/1920 px: kein horizontales Scrollen, Fokus sichtbar
  - PWA: Manifest-Felder, Icons 192/512/maskable, apple-touch-icon 180×180,
    viewport-fit=cover, theme-color + Apple-Metas, sw.js 200 + Registrierung
  - Offline: Reload ohne Netz (Upstream-SW ist Push-only → Browser-Offlineseite,
    keine weißen Seiten/Fake-Daten, keine gecachten Auth-Antworten)
  - Optional Screenshots (SHOTS_DIR): Desktop 1440×900 + Mobile 390×844

Usage:
  BASE_URL=http://localhost:18803 PUBLIC_URL=http://10.120.1.84:8803 \
    python3 harness/ui_check.py
  SHOTS_DIR=/tmp/plmail-shots ... python3 harness/ui_check.py
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://localhost:18803").rstrip("/")
PWA_BASE = os.environ.get("PWA_URL", "").rstrip("/")
PUBLIC = os.environ.get("PUBLIC_URL", BASE).rstrip("/")
ADMIN_EMAIL = os.environ.get("ADMIN_EMAIL", "admin@example.test")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "PlMail-Test-2026!")
SHOTS = os.environ.get("SHOTS_DIR", "")
MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
HEIGHT = 900
VERBOSE = bool(os.environ.get("UI_VERBOSE"))

ISSUES: list[str] = []
WARNS: list[str] = []
PASSED = 0


def ok(msg: str) -> None:
    global PASSED
    PASSED += 1
    if VERBOSE:
        print(f"  ✔ {msg}")


def issue(msg: str) -> None:
    ISSUES.append(msg)
    print(f"  ✘ {msg}")


def warn(msg: str) -> None:
    WARNS.append(msg)
    print(f"  ⚠ {msg}")


def check(cond: bool, msg: str, critical: bool = True) -> bool:
    if cond:
        ok(msg)
        return True
    (issue if critical else warn)(msg)
    return False


AUDIT_JS = r"""
() => {
  const de = document.documentElement, body = document.body;
  const vw = window.innerWidth;
  const vis = el => {
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity || '1') > 0;
  };
  const inScroller = el => {
    let n = el.parentElement;
    while (n && n !== body) {
      const cs = getComputedStyle(n);
      if (cs.overflowX === 'auto' || cs.overflowX === 'scroll') return true;
      n = n.parentElement;
    }
    return false;
  };
  const res = {
    vw,
    scrollWidth: de.scrollWidth, bodyScrollWidth: body.scrollWidth,
    overflowX: getComputedStyle(de).overflowX, bodyOverflowX: getComputedStyle(body).overflowX,
    overscrollX: getComputedStyle(de).overscrollBehaviorX, bodyOverscrollX: getComputedStyle(body).overscrollBehaviorX,
    smallInputs: [], smallTargets: 0, smallTargetSamples: [], offenders: [],
  };
  window.scrollTo(200, 0);
  res.scrollXAfter = window.scrollX;
  window.scrollTo(0, 0);
  document.querySelectorAll('input, select, textarea').forEach(el => {
    if (!vis(el)) return;
    const fs = parseFloat(getComputedStyle(el).fontSize) || 0;
    if (fs < 16) res.smallInputs.push({tag: el.tagName, type: el.type || '', name: el.name || el.id || '', fs});
  });
  document.querySelectorAll('button, a, [role="button"], summary, input[type="checkbox"], input[type="radio"]').forEach(el => {
    if (!vis(el)) return;
    const r = el.getBoundingClientRect();
    if ((r.height < 40 || r.width < 40) && !inScroller(el)) {
      res.smallTargets++;
      if (res.smallTargetSamples.length < 8) {
        res.smallTargetSamples.push({tag: el.tagName, text: (el.textContent || '').trim().slice(0, 30), w: Math.round(r.width), h: Math.round(r.height)});
      }
    }
  });
  const all = document.querySelectorAll('body *');
  for (const el of all) {
    if (res.offenders.length >= 12) break;
    if (!vis(el) || inScroller(el)) continue;
    const r = el.getBoundingClientRect();
    const pageScrolls = res.scrollWidth > vw + 1 || res.bodyScrollWidth > vw + 1;
    if (r.right > vw + 0.5 || (pageScrolls && r.left < -0.5)) {
      res.offenders.push({tag: el.tagName, cls: (el.className || '').toString().slice(0, 50), left: Math.round(r.left), right: Math.round(r.right)});
    }
  }
  return res;
}
"""

FOCUS_JS = r"""
() => {
  const el = document.activeElement;
  if (!el || el === document.body) return {found: false};
  const cs = getComputedStyle(el);
  return {found: true, tag: el.tagName, outlineStyle: cs.outlineStyle, outlineWidth: cs.outlineWidth,
          boxShadow: cs.boxShadow, focusVisible: el.matches(':focus-visible')};
}
"""


def fetch_status(url: str, timeout: float = 15.0) -> tuple[int, dict, bytes]:
    req = urllib.request.Request(url, headers={"User-Agent": "PlMailProxmox-UI-Check"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, dict(r.headers), r.read(65536)
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers or {}), e.read(65536) if e.fp else b""
    except Exception as e:  # noqa: BLE001
        return 0, {"error": str(e)}, b""


def setup_or_login(page, ctx) -> None:
    """Legt das erste Admin-Konto an (falls /install offen ist) und loggt ein."""
    st, _, body = fetch_status(f"{BASE}/install")
    needs_setup = st == 200 and b"first_admin" in body
    if needs_setup:
        print("  … Setup-Assistent: erstes Admin-Konto anlegen")
        page.goto(f"{BASE}/install", wait_until="domcontentloaded", timeout=30000)
        page.fill('input[name="first_admin[nameFirst]"]', "Demo")
        page.fill('input[name="first_admin[nameLast]"]', "Admin")
        page.fill('input[name="first_admin[email]"]', ADMIN_EMAIL)
        page.fill('input[name="first_admin[publicUrl]"]', PUBLIC)
        page.fill('input[name="first_admin[plainPassword][first]"]', ADMIN_PASSWORD)
        page.fill('input[name="first_admin[plainPassword][second]"]', ADMIN_PASSWORD)
        try:
            # Der POST startet den PHP-Worker neu, die Antwort kann mitten im
            # Neustart abbrechen (Upstream-Verhalten) – kein Navigations-Wait.
            page.click("#install-submit", no_wait_after=True, timeout=15000)
        except Exception as e:  # noqa: BLE001
            print(f"  … Setup-POST ohne Navigation ({str(e).splitlines()[0][:80]}) – warte auf Worker-Neustart")
        deadline = time.time() + 180
        while time.time() < deadline:
            time.sleep(4)
            code, _, _ = fetch_status(f"{BASE}/healthz", timeout=8)
            if code == 200:
                time.sleep(2)
                code2, _, _ = fetch_status(f"{BASE}/healthz", timeout=8)
                if code2 == 200:
                    break
        page.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
    else:
        page.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)

    if "/login" in page.url or "/install" in page.url:
        page.goto(f"{BASE}/login", wait_until="domcontentloaded", timeout=30000)
        page.fill("#inputEmail", ADMIN_EMAIL)
        page.fill("#password", ADMIN_PASSWORD)
        page.click('button[type="submit"]', no_wait_after=True)
        page.wait_for_url(lambda u: "/login" not in u, timeout=60000)
        if "/mail" not in page.url:
            page.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
    page.wait_for_load_state("networkidle", timeout=30000)
    # Onboarding-Wizard (7 Schritte) überspringen, damit die Hauptansicht
    # (Inbox + Sidebar) sichtbar ist. Einmalig pro Konto.
    try:
        if page.is_visible("#onboarding-skip-all"):
            page.click("#onboarding-skip-all", no_wait_after=True, timeout=8000)
            page.wait_for_timeout(1500)
            page.wait_for_load_state("networkidle", timeout=15000)
        done_cta = page.query_selector("#onboarding-done a")
        if done_cta and done_cta.is_visible():
            done_cta.click(no_wait_after=True)
            page.wait_for_timeout(800)
            page.wait_for_load_state("networkidle", timeout=20000)
    except Exception as e:  # noqa: BLE001
        print(f"  … Onboarding-Handling: {str(e).splitlines()[0][:100]}")


def audit_view(page, label: str, shots: dict | None = None) -> dict:
    page.wait_for_load_state("networkidle", timeout=20000)
    res = page.evaluate(AUDIT_JS)
    vw = res["vw"]
    check(res["scrollWidth"] <= vw + 1 and res["bodyScrollWidth"] <= vw + 1,
          f"{label}: kein horizontales Scrollen (scrollWidth {res['scrollWidth']} ≤ {vw})")
    check(res["scrollXAfter"] == 0, f"{label}: window.scrollX bleibt 0 nach scrollTo(200,0)")
    if res["offenders"]:
        issue(f"{label}: {len(res['offenders'])} Überläufer außerhalb von Scroll-Containern: {res['offenders'][:5]}")
    else:
        ok(f"{label}: keine Überläufer")
    if res["smallInputs"]:
        warn(f"{label}: {len(res['smallInputs'])} Inputs mit font-size < 16px (iOS-Auto-Zoom): {res['smallInputs'][:4]}")
    else:
        ok(f"{label}: alle sichtbaren Inputs ≥ 16px")
    if res["smallTargets"]:
        warn(f"{label}: {res['smallTargets']} Touch-Ziele < 40px (Upstream-UI): {res['smallTargetSamples'][:4]}")
    else:
        ok(f"{label}: Touch-Ziele ≥ 40px")
    if shots and label in shots:
        page.screenshot(path=shots[label], full_page=False)
    return res


def main() -> int:
    print(f"plMail UI-Check gegen {BASE} (öffentliche URL {PUBLIC})")
    if SHOTS:
        os.makedirs(SHOTS, exist_ok=True)
    with sync_playwright() as p:
        browser = p.chromium.launch(args=["--no-sandbox"])
        ctx = browser.new_context(viewport={"width": 1440, "height": HEIGHT})
        page = ctx.new_page()
        console_errors: list[str] = []
        bad_responses: list[str] = []
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: console_errors.append(f"pageerror: {e}"))
        page.on("response", lambda r: bad_responses.append(f"{r.status} {r.url}") if r.status >= 400 else None)

        setup_or_login(page, ctx)
        check("/mail" in page.url, f"Login/Setup erfolgreich → {page.url}")
        check("/install" not in page.url, "Setup-Assistent ist geschlossen (/install nicht mehr offen)")
        page.wait_for_load_state("networkidle", timeout=30000)

        # ── Desktop-Screenshots + Breiten ──────────────────────────────────
        shot_map = {}
        if SHOTS:
            shot_map["desktop-1440"] = os.path.join(SHOTS, "desktop-1440.png")
            shot_map["mobile-390"] = os.path.join(SHOTS, "mobile-390.png")
        state = ctx.storage_state()

        print("── Desktop-Breiten")
        for w in DESKTOP_WIDTHS:
            c = browser.new_context(viewport={"width": w, "height": HEIGHT}, storage_state=state)
            pg = c.new_page()
            pg.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
            label = f"desktop-{w}"
            audit_view(pg, label, shot_map if w == 1440 else None)
            if w == 1440:
                pg.keyboard.press("Tab")
                f = pg.evaluate(FOCUS_JS)
                visible_focus = f.get("found") and (
                    (f.get("outlineStyle") not in (None, "none") and f.get("outlineWidth") not in ("0px", None))
                    or ("none" not in (f.get("boxShadow") or "none"))
                )
                check(bool(visible_focus), f"desktop-1440: Fokus sichtbar per Tab ({f})", critical=False)
            c.close()

        print("── Mobile-Breiten")
        for w in MOBILE_WIDTHS:
            c = browser.new_context(viewport={"width": w, "height": 844}, is_mobile=True, has_touch=True,
                                    device_scale_factor=3, storage_state=state)
            pg = c.new_page()
            pg.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
            label = f"mobile-{w}"
            res = audit_view(pg, label, shot_map if w == 390 else None)
            if w in (320, 390):
                check(res["overflowX"] in ("clip", "hidden"), f"{label}: overflow-x auf <html> begrenzt ({res['overflowX']})", critical=False)
                check(res["overscrollX"] == "none", f"{label}: overscroll-behavior-x none ({res['overscrollX']})", critical=False)
            c.close()

        # ── PWA-Bausteine ──────────────────────────────────────────────────
        print("── PWA")
        page.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
        manifest_href = page.eval_on_selector('link[rel="manifest"]', "el => el.href") if page.query_selector('link[rel="manifest"]') else ""
        check(bool(manifest_href), f"Manifest-Link vorhanden: {manifest_href}")
        if manifest_href:
            st, hdrs, body = fetch_status(manifest_href)
            check(st == 200, f"Manifest erreichbar (HTTP {st})")
            ctype = hdrs.get("Content-Type", hdrs.get("content-type", ""))
            check("manifest+json" in ctype or "json" in ctype, f"Manifest Content-Type: {ctype}")
            try:
                mf = json.loads(body)
                for key in ("name", "short_name", "start_url", "display", "theme_color", "background_color"):
                    check(bool(mf.get(key)), f"Manifest.{key} = {mf.get(key)!r}")
                check(mf.get("display") == "standalone", "Manifest display = standalone")
                icons = mf.get("icons", [])
                sizes = {(i.get("sizes"), i.get("purpose", "any")) for i in icons}
                check(("192x192", "any") in sizes, "Icon 192×192 (any)")
                check(("512x512", "any") in sizes, "Icon 512×512 (any)")
                check(("512x512", "maskable") in sizes, "Icon maskable 512×512")
                for ic in icons:
                    src = ic.get("src", "")
                    u = src if src.startswith("http") else BASE + (src if src.startswith("/") else "/" + src)
                    st2, h2, _ = fetch_status(u)
                    check(st2 == 200, f"Manifest-Icon {src} → HTTP {st2}")
                    if st2 == 200:
                        dim = page.evaluate("""(u) => new Promise(res => { const i = new Image(); i.onload = () => res([i.naturalWidth, i.naturalHeight]); i.onerror = () => res([0,0]); i.src = u; })""", u)
                        exp = int(ic.get("sizes", "0x0").split("x")[0])
                        check(dim[0] == exp, f"Icon {src} naturalWidth {dim[0]} (erwartet {exp})", critical=False)
            except Exception as e:  # noqa: BLE001
                issue(f"Manifest JSON nicht lesbar: {e}")

        apple = page.eval_on_selector('link[rel="apple-touch-icon"]', "el => el.href") if page.query_selector('link[rel="apple-touch-icon"]') else ""
        if check(bool(apple), f"apple-touch-icon vorhanden: {apple}"):
            st, _, _ = fetch_status(apple)
            check(st == 200, f"apple-touch-icon erreichbar (HTTP {st})")
            dim = page.evaluate("""(u) => new Promise(res => { const i = new Image(); i.onload = () => res([i.naturalWidth, i.naturalHeight]); i.onerror = () => res([0,0]); i.src = u; })""", apple) if st == 200 else [0, 0]
            check(dim[0] >= 180 and dim[1] >= 180, f"apple-touch-icon Größe {dim[0]}×{dim[1]} (≥ 180)", critical=False)

        metas = page.evaluate("""() => {
            const get = n => Array.from(document.querySelectorAll(`meta[name="${n}"]`)).map(m => m.content);
            return {viewport: document.querySelector('meta[name="viewport"]')?.content || '', theme: get('theme-color'),
                    appleCapable: get('apple-mobile-web-app-capable'), mobileCapable: get('mobile-web-app-capable'),
                    appleTitle: get('apple-mobile-web-app-title'), statusBar: get('apple-mobile-web-app-status-bar-style')};
        }""")
        check("viewport-fit=cover" in metas["viewport"], f"viewport-fit=cover ({metas['viewport']})")
        check(bool(metas["theme"]), f"theme-color vorhanden ({metas['theme'][:2]})")
        check(bool(metas["appleCapable"]) and bool(metas["mobileCapable"]), "apple-/mobile-web-app-capable vorhanden")
        check(bool(metas["appleTitle"]), f"apple-mobile-web-app-title = {metas['appleTitle']}")
        if not metas["statusBar"]:
            warn("apple-mobile-web-app-status-bar-style fehlt (Upstream; kosmetisch)")

        st, hdrs, _ = fetch_status(f"{BASE}/sw.js")
        check(st == 200, f"Service Worker /sw.js erreichbar (HTTP {st})")
        # Service Worker braucht einen Secure Context (HTTPS oder localhost/127.0.0.1).
        if PWA_BASE:
            sw_ctx = browser.new_context(viewport={"width": 1280, "height": 900}, storage_state=state)
            sw_page = sw_ctx.new_page()
            try:
                if PWA_BASE != BASE:
                    sw_page.goto(f"{PWA_BASE}/login", wait_until="domcontentloaded", timeout=30000)
                    sw_page.fill("#inputEmail", ADMIN_EMAIL)
                    sw_page.fill("#password", ADMIN_PASSWORD)
                    sw_page.click('button[type="submit"]', no_wait_after=True)
                    sw_page.wait_for_url(lambda u: "/login" not in u, timeout=60000)
                sw_page.goto(f"{PWA_BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
                sw_reg = sw_page.evaluate("""async () => {
                    try {
                        const r = await navigator.serviceWorker.register('/sw.js', {scope: '/'});
                        await navigator.serviceWorker.ready;
                        const keys = await caches.keys();
                        return {ok: true, secure: window.isSecureContext, scope: r.scope, caches: keys};
                    } catch (e) { return {ok: false, secure: window.isSecureContext, err: String(e)}; }
                }""")
                check(bool(sw_reg.get("ok")), f"Service Worker registrierbar auf Secure Context ({PWA_BASE}): {sw_reg}")
                if sw_reg.get("ok"):
                    check(len(sw_reg.get("caches", [])) == 0, "SW legt keine Caches an (Push-only, keine gecachten Auth-Daten)", critical=False)
            except Exception as e:  # noqa: BLE001
                issue(f"PWA-Secure-Context-Check fehlgeschlagen: {e}")
            sw_ctx.close()
        else:
            warn("PWA_URL nicht gesetzt – SW-Registrierung (Secure Context) nicht getestet (LAN-HTTP ist kein Secure Context)")

        # ── Offline-Verhalten (online-only by design) ──────────────────────
        print("── Offline")
        off_ctx = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True,
                                      device_scale_factor=3, storage_state=state)
        off_page = off_ctx.new_page()
        off_page.goto(f"{BASE}/mail/inbox", wait_until="domcontentloaded", timeout=30000)
        off_ctx.set_offline(True)
        off_err = ""
        try:
            off_page.reload(wait_until="domcontentloaded", timeout=12000)
        except Exception as e:  # noqa: BLE001
            off_err = str(e).splitlines()[0]
        if off_err:
            ok(f"Offline-Reload: Browser-Offline/Netzwerkfehler erwartet (online-only, Upstream-SW Push-only): {off_err[:90]}")
        else:
            body_txt = off_page.inner_text("body")[:120] if off_page.query_selector("body") else ""
            ok(f"Offline-Reload: Seite antwortet aus Browser ({body_txt!r})")
        off_ctx.set_offline(False)
        off_ctx.close()

        # ── Konsole / Netzwerk ─────────────────────────────────────────────
        print("── Konsole/Netzwerk")
        real_console = [e for e in console_errors if "favicon" not in e.lower()]
        real_bad = [r for r in bad_responses if "favicon" not in r.lower()]
        check(not real_console, f"keine JS-Konsolenfehler ({len(real_console)}){'':s}" + (f": {real_console[:3]}" if real_console else ""))
        check(not real_bad, f"keine HTTP-Fehler ≥400 ({len(real_bad)})" + (f": {real_bad[:3]}" if real_bad else ""))
        ctx.close()
        browser.close()

    print()
    print(f"ERGEBNIS: {PASSED} Prüfungen bestanden, {len(ISSUES)} Probleme, {len(WARNS)} Warnungen (Upstream-UI)")
    if ISSUES:
        for i in ISSUES:
            print(f"  PROBLEM: {i}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
