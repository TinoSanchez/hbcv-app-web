"""Récupère scores, calendrier et classements du HBCV sur ffhandball.fr
et les écrit dans data/live.json (lu par l'app au démarrage).

Lancé par .github/workflows/ffhb.yml. Pages publiques uniquement :
  .../poule-XXXX/journee-N/   et   .../poule-XXXX/classements/
"""
import json, re, sys, time, datetime, pathlib
from playwright.sync_api import sync_playwright

BASE = "https://www.ffhandball.fr/competitions/saison-2026-2027-22/"
POOLS = {
    "sm":     "departemental/1ere-division-territoriale-16-masculin-32910/poule-194044/",
    "sf":     "departemental/1ere-division-territoriale-16-feminine-32914/poule-194081/",
    "loisir": "departemental/championnat-loisir-33467/poule-197947/",
    "u18n2":  "departemental/u18f-territorial-niveau-2-33067/poule-199713/",
    "u18n1":  "regional/territorial-u18-feminin-niveau-1-26-27-32366/poule-190464/",
    "u15m":   "departemental/u15m-territorial-niveau-2-33068/poule-199724/",
    "u15f":   "departemental/u15f-territorial-niveau-2-33069/poule-200306/",
    "u13m":   "departemental/u13m-territorial-niveau-2-33070/poule-199726/",
}
US = re.compile(r"VOUVR", re.I)
MOIS = {m: i + 1 for i, m in enumerate(
    ["janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août",
     "septembre", "octobre", "novembre", "décembre"])}

JS_MATCHES = """() => [...document.querySelectorAll('a[class*="rencontre"]')].map(a => ({
  href: a.href,
  leaf: [...a.querySelectorAll('*')].filter(x => !x.children.length)
          .map(x => x.textContent.trim()).filter(Boolean),
  imgs: [...a.querySelectorAll('img')].map(i => (i.getAttribute('data-src') || i.getAttribute('src') || '').split('/').pop().replace(/\\.(webp|png|jpe?g)$/i, ''))
}))"""

JS_TABLE = """() => { const t = document.querySelector('table'); if (!t) return [];
  return [...t.querySelectorAll('tr')].slice(1).map(r => ({
    cells: [...r.children].map(c => c.textContent.trim()),
    img: ((r.querySelector('img') || {}).getAttribute ? r.querySelector('img').getAttribute('src') : '') || ''
  })); }"""


def parse_date(txt):
    m = re.search(r"(\d{1,2})\s+([a-zéû]+)\s+(\d{4})(?:\s+à\s+(\d{1,2})H(\d{2}))?", txt, re.I)
    if not m or m.group(2).lower() not in MOIS:
        return None
    d, mo, y = int(m.group(1)), MOIS[m.group(2).lower()], int(m.group(3))
    hh, mm = (int(m.group(4)), int(m.group(5))) if m.group(4) else (0, 0)
    return f"{y:04d}-{mo:02d}-{d:02d}T{hh:02d}:{mm:02d}" + ("" if m.group(4) else "D")


def num(x):
    try:
        return int(str(x).replace("−", "-").replace("+", ""))
    except ValueError:
        return None


def read_rencontre(r):
    """leaf = [date?, home, gh, ga, away, 'Voir détail du match']"""
    leaf = [x for x in r["leaf"] if x != "Voir détail du match"]
    date = None
    if leaf and parse_date(leaf[0]):
        date = parse_date(leaf.pop(0))
    elif leaf and not US.search(leaf[0]) and re.search(r"\d{4}|date|report", leaf[0], re.I) and len(leaf) >= 5:
        leaf.pop(0)
    if len(leaf) < 4:
        return None
    home, away = leaf[0], leaf[-1]
    mid = leaf[1:-1]
    gh = num(mid[0]) if mid else None
    ga = num(mid[1]) if len(mid) > 1 else None
    if (gh is None) != (ga is None) and any(re.search(r"\d", x) for x in mid[:2]):
        # victoire ou défaite par pénalité : la FFHB n'affiche qu'un score
        gh, ga = gh or 0, ga or 0
    imgs = [i for i in r["imgs"] if i]
    return {"date": date, "home": home, "away": away, "gh": gh, "ga": ga,
            "lh": imgs[0] if len(imgs) > 0 and "generic" not in imgs[0] else "",
            "la": imgs[1] if len(imgs) > 1 and "generic" not in imgs[1] else "",
            "id": (re.search(r"rencontre-(\d+)", r["href"]) or [None, None])[1]}


def scrape_pool(page, key, path):
    url = BASE + path
    matches = []
    seen = set()
    empty = 0
    for j in range(1, 31):
        try:
            resp = page.goto(f"{url}journee-{j}/", wait_until="domcontentloaded", timeout=45000)
        except Exception as e:  # noqa: BLE001
            print(key, j, "erreur", e, file=sys.stderr)
            empty += 1
            if empty >= 2:
                break
            continue
        if resp is not None and resp.status == 404:
            break
        try:
            page.wait_for_selector('a[class*="rencontre"]', timeout=12000)
        except Exception:  # noqa: BLE001
            empty += 1
            if empty >= 2:
                break
            continue
        empty = 0
        time.sleep(1.2)
        rows = [read_rencontre(r) for r in page.evaluate(JS_MATCHES)]
        for r in rows:
            if not r or r["id"] in seen:
                continue
            seen.add(r["id"])
            home_us, away_us = bool(US.search(r["home"])), bool(US.search(r["away"]))
            if not (home_us or away_us):
                continue
            us_home = home_us
            gf, ga = (r["gh"], r["ga"]) if us_home else (r["ga"], r["gh"])
            matches.append({"j": j, "dt": r["date"], "home": 1 if us_home else 0,
                            "opp": r["away"] if us_home else r["home"],
                            "lg": r["la"] if us_home else r["lh"],
                            "gf": gf, "ga": ga, "id": r["id"]})
    # classement
    table = []
    try:
        page.goto(url + "classements/", wait_until="domcontentloaded", timeout=45000)
        page.wait_for_selector("table tr td", timeout=15000)
        time.sleep(0.6)
        for r in page.evaluate(JS_TABLE):
            c = r["cells"]
            if len(c) < 10:
                continue
            table.append({"pos": num(c[0]), "name": c[1], "pts": num(c[2]), "j": num(c[3]),
                          "g": num(c[4]), "n": num(c[5]), "p": num(c[6]),
                          "bp": num(c[7]), "bc": num(c[8]), "diff": num(c[9]),
                          "lg": "" if "generic" in r["img"] else re.sub(r"\.(webp|png|jpe?g)$", "", r["img"].split("/")[-1])})
    except Exception as e:  # noqa: BLE001
        print(key, "classement indisponible", e, file=sys.stderr)
    return {"matches": matches, "table": table}


JS_SALLE = """() => { const t = (document.querySelector('main') || document.body).innerText.split('\\n').map(x => x.trim()).filter(Boolean);
  const i = t.findIndex(x => x === 'SALLE'); if (i < 0) return null;
  const out = []; for (let k = i + 1; k < t.length && out.length < 4; k++) { if (/^J'autorise|^AFFICHER|^ACTUALIT/i.test(t[k])) break; out.push(t[k]); }
  return out; }"""


def titre(x):
    x = x.lower()
    return re.sub(r"(^|[\s\-'/])([a-zà-ÿ])", lambda m: m.group(1) + m.group(2).upper(), x)


def geocode(page, q, cache):
    if q in cache:
        return cache[q]
    try:
        r = page.request.get("https://api-adresse.data.gouv.fr/search/", params={"q": q, "limit": "1"}, timeout=20000)
        f = r.json().get("features") or []
        if f:
            lng, lat = f[0]["geometry"]["coordinates"]
            cache[q] = [round(lat, 5), round(lng, 5), f[0]["properties"].get("city", "")]
            return cache[q]
    except Exception as e:  # noqa: BLE001
        print("géocodage", q, e, file=sys.stderr)
    cache[q] = None
    return None


def venues(page, teams, old, base_urls):
    """Salle et coordonnées des matchs à venir, relues au plus une fois par jour."""
    oldv = old.get("venues", {})
    geo = old.get("geo", {})
    today = datetime.date.today().isoformat()
    now = datetime.datetime.now()
    newv = {}
    for key, t in teams.items():
        for m in t["matches"]:
            if m.get("gf") is not None or not m.get("id"):
                continue
            if m.get("dt"):
                try:
                    d = datetime.datetime.fromisoformat(m["dt"].rstrip("D"))
                    if d < now - datetime.timedelta(days=1) or d > now + datetime.timedelta(days=75):
                        continue
                except ValueError:
                    pass
            mid = m["id"]
            v = oldv.get(mid)
            if not v or v.get("day") != today:
                try:
                    page.goto(base_urls[key] + f"rencontre-{mid}/", wait_until="domcontentloaded", timeout=45000)
                    page.wait_for_function("() => /SALLE|ARBITRES|FEUILLE/.test(document.body.innerText)", timeout=15000)
                    lines = page.evaluate(JS_SALLE)
                except Exception as e:  # noqa: BLE001
                    print("salle", mid, e, file=sys.stderr)
                    lines = None
                if lines:
                    name = titre(lines[0])
                    addr = ", ".join(titre(x) for x in lines[1:])
                    g = geocode(page, " ".join(lines[1:]) or lines[0], geo)
                    v = {"name": name, "addr": addr, "lat": g[0] if g else None, "lng": g[1] if g else None,
                         "city": g[2] if g else "", "day": today}
                elif v:
                    v = dict(v)
            if v:
                newv[mid] = v
                m["venue"] = {k: v[k] for k in ("name", "addr", "lat", "lng", "city")}
    return newv, geo


# Feuilles de match : liste des joueurs et buts de chaque rencontre jouée (page publique de la rencontre)
JS_JOUEURS = r"""() => {
  const t = (document.querySelector('main') || document.body).innerText.split('\n').map(x => x.trim()).filter(Boolean);
  const i = t.findIndex(x => /^LISTE DES JOUEURS$/i.test(x));
  if (i < 0) return null;
  const teams = []; let cur = null;
  for (let k = i + 1; k < t.length; k++) {
    const x = t[k];
    if (/^(TÉLÉCHARGER|FEUILLE DE MATCH|LES ARBITRES|SALLE)$/i.test(x)) break;
    if (/^N°/.test(x)) continue;
    const m = x.match(/^(\d{1,3})?\s*\t?\s*(.+?)\s*\t\s*(\d{1,2})$/) || x.match(/^(\d{1,3})\s+(.+?)\s+(\d{1,2})$/);
    if (m && cur) { cur.p.push([m[1] ? +m[1] : null, m[2].replace(/\s+/g, ' '), +m[3]]); continue; }
    cur = { team: x, p: [] }; teams.push(cur);
  }
  return teams;
}"""


def sheets(page, teams, old, base_urls, limit=25):
    olds = old.get("sheets", {})
    news, n = {}, 0
    for key, t in teams.items():
        for m in t["matches"]:
            mid = m.get("id")
            if not mid or m.get("gf") is None:
                continue
            if mid in olds:
                news[mid] = olds[mid]
                continue
            if n >= limit:
                continue
            n += 1
            try:
                page.goto(base_urls[key] + f"rencontre-{mid}/", wait_until="domcontentloaded", timeout=45000)
                page.wait_for_function("() => /LISTE DES JOUEURS|SALLE/.test(document.body.innerText)", timeout=15000)
                lst = page.evaluate(JS_JOUEURS)
            except Exception as e:  # noqa: BLE001
                print("feuille", mid, e, file=sys.stderr)
                continue
            us = next((x for x in (lst or []) if re.search(r"VOUVR", x["team"], re.I)), None)
            if us and us["p"]:
                news[mid] = {"team": key, "j": m.get("j"), "dt": m.get("dt"), "p": us["p"]}
    return news


def main(out):
    out = pathlib.Path(out)
    old = json.loads(out.read_text()) if out.exists() else {"teams": {}}
    teams = {}
    with sync_playwright() as p:
        browser = p.chromium.launch()
        page = browser.new_page(locale="fr-FR", user_agent="Mozilla/5.0 (HBCV app; resultats du club; +https://tinosanchez.github.io/hbcv-app-web/)")
        page.route(re.compile(r"\.(woff2?)(\?|$)|googletagmanager|google-analytics|privacy-center|acsbapp|acswapp"), lambda r: r.abort())
        for key, path in POOLS.items():
            try:
                res = scrape_pool(page, key, path)
            except Exception as e:  # noqa: BLE001
                print(key, "échec", e, file=sys.stderr)
                res = {"matches": [], "table": []}
            # si la FFHB ne répond pas, on garde la dernière version connue
            if not res["matches"] and key in old.get("teams", {}):
                res = old["teams"][key]
            teams[key] = res
            print(key, len(res["matches"]), "matchs,", len(res["table"]), "équipes")
        vmap, geo = venues(page, teams, old, {k: BASE + p for k, p in POOLS.items()})
        print(len(vmap), "salles")
        shs = sheets(page, teams, old, {k: BASE + p for k, p in POOLS.items()})
        print(len(shs), "feuilles de match")
        browser.close()
    if not any(t["matches"] for t in teams.values()):
        print("Aucune donnée, fichier inchangé")
        return
    if old.get("teams") == teams and old.get("venues", {}).keys() == vmap.keys() and old.get("sheets", {}).keys() == shs.keys():
        print("Rien de nouveau")
        return
    data = {"updated": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "teams": teams,
            "venues": vmap, "geo": geo, "sheets": shs}
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")))
    print("Écrit", out)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "data/live.json")
