// HBCV · tâche de fond Android (Capacitor Background Runner)
// Tourne environ toutes les 15 min, même app fermée :
//  - score final d'une équipe suivie  -> notification
//  - nouvelle actu publiée par le staff -> notification
//  - rappels J-1 18:00 et 2 h avant chaque match des équipes suivies
var LIVE = 'https://tinosanchez.github.io/hbcv-app-web/data/live.json';
var NEWS = 'https://vcwrkbkywakxrlvbjxrd.supabase.co/rest/v1/news?select=id,kicker,title,body&order=id.desc&limit=5';
var KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZjd3JrYmt5d2FreHJsdmJqeHJkIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTY5NzU3NDksImV4cCI6MjExMjU1MTc0OX0.zUjHZtjTRxwzWZjbvd3as2CZiBCxAcwnNaYBpvmbzTs';
var LABEL = { sm: 'Seniors M', sf: 'Seniors F', loisir: 'Loisir', u18n2: 'U18 F N2', u18n1: 'U18 F N1', u15m: 'U15 M', u15f: 'U15 F', u13m: 'U13 M' };

function kvGet(k, d) {
  try {
    var v = CapacitorKV.get(k);
    var s = v && typeof v === 'object' ? v.value : v;
    return s ? JSON.parse(s) : d;
  } catch (e) { return d; }
}
function kvSet(k, v) { try { CapacitorKV.set(k, JSON.stringify(v)); } catch (e) {} }

function pretty(n) {
  return String(n || '').toLowerCase()
    .replace(/(^|[\s\-\/'])([a-zà-ÿ])/g, function (m, a, b) { return a + b.toUpperCase(); })
    .replace(/\bHandball\b/g, 'HB').replace(/\bUnion Sportive\b/g, 'US');
}
function hhmm(d) { return (d.getHours() < 10 ? '0' : '') + d.getHours() + ':' + (d.getMinutes() < 10 ? '0' : '') + d.getMinutes(); }

var nid = kvGet('nid', 1000);
function notify(title, body, at) {
  nid = nid >= 2000000000 ? 1000 : nid + 1;
  var n = { id: nid, title: title, body: body, autoCancel: true, smallIcon: 'ic_stat_hbcv' };
  if (at) n.scheduleAt = at;
  CapacitorNotifications.schedule([n]);
  kvSet('nid', nid);
}

async function check() {
  var cfg = kvGet('cfg', null) || { follow: ['sm', 'sf', 'u13m'], scores: true, reminders: true, news: true };
  var follow = cfg.follow && cfg.follow.length ? cfg.follow : Object.keys(LABEL);

  // Scores et rappels
  try {
    var d = await (await fetch(LIVE + '?t=' + Date.now())).json();
    var seen = kvGet('seen', null), first = seen === null; seen = seen || {};
    var sched = kvGet('sched', {}), now = Date.now();
    follow.forEach(function (k) {
      var t = d.teams && d.teams[k]; if (!t) return;
      t.matches.forEach(function (m) {
        var id = k + ':' + m.j, opp = pretty(m.opp);
        if (m.gf != null && m.ga != null) {
          if (!seen[id]) {
            seen[id] = 1;
            if (!first && cfg.scores !== false) {
              var res = m.gf > m.ga ? 'Victoire' : m.gf < m.ga ? 'Défaite' : 'Match nul';
              notify(res + ' · ' + LABEL[k], m.home ? 'HBCV ' + m.gf + ' – ' + m.ga + ' ' + opp : opp + ' ' + m.ga + ' – ' + m.gf + ' HBCV');
            }
          }
        } else if (m.dt && m.dt.slice(-1) !== 'D' && cfg.reminders !== false) {
          var t0 = new Date(m.dt), ts = t0.getTime();
          if (ts > now && ts - now < 9 * 864e5) {
            var who = m.home ? 'HBCV – ' + opp : opp + ' – HBCV';
            var eve = new Date(t0.getFullYear(), t0.getMonth(), t0.getDate() - 1, 18, 0, 0);
            var k1 = id + '@' + m.dt + ':j1', k2 = id + '@' + m.dt + ':h2';
            if (!sched[k1] && eve.getTime() > now) { notify('Demain · ' + LABEL[k], who + ' à ' + hhmm(t0) + (m.home ? ' à Élie Amiand' : ''), eve); sched[k1] = ts; }
            var h2 = new Date(ts - 2 * 36e5);
            if (!sched[k2] && h2.getTime() > now) { notify('Coup d\'envoi à ' + hhmm(t0), LABEL[k] + ' · ' + who + '. Ouvre l\'app pour l\'itinéraire.', h2); sched[k2] = ts; }
          }
        }
      });
    });
    Object.keys(sched).forEach(function (x) { if (sched[x] < now - 864e5) delete sched[x]; });
    kvSet('seen', seen); kvSet('sched', sched);
  } catch (e) { console.log('live ' + e); }

  var H = { apikey: KEY, Authorization: 'Bearer ' + KEY };
  var SB = 'https://vcwrkbkywakxrlvbjxrd.supabase.co/rest/v1/';
  // Alertes du staff (changement d'horaire ou de salle) pour les équipes suivies
  try {
    var al = await (await fetch(SB + 'alerts?select=id,teams,title,body&order=id.desc&limit=10', { headers: H })).json();
    var lastA = kvGet('alert', null);
    if (Array.isArray(al)) {
      if (lastA !== null) {
        al.filter(function (a) { return a.id > lastA && (a.teams || []).some(function (t) { return follow.indexOf(t) >= 0; }); })
          .reverse().forEach(function (a) { notify('Changement · ' + a.title, String(a.body || '').slice(0, 160)); });
      }
      kvSet('alert', Math.max.apply(null, al.map(function (a) { return a.id; }).concat([lastA || 0])));
    }
  } catch (e) { console.log('alerts ' + e); }

  // Score en direct : mi-temps et score final des équipes suivies
  if (cfg.scores !== false) {
    try {
      var ls = await (await fetch(SB + 'live_scores?select=match_key,team,opp,our_goals,opp_goals,period,updated_at', { headers: H })).json();
      var seenL = kvGet('live', {});
      if (Array.isArray(ls)) ls.forEach(function (r) {
        if (follow.indexOf(r.team) < 0) return;
        if (Date.now() - new Date(r.updated_at).getTime() > 6 * 36e5) return;
        var k = r.match_key, s0 = seenL[k] || '';
        var sc = 'HBCV ' + r.our_goals + ' – ' + r.opp_goals + ' ' + pretty(r.opp);
        if ((r.period === 'mi-temps' || r.period === '2e') && s0.indexOf('mt') < 0) { notify('Mi-temps · ' + LABEL[r.team], sc); seenL[k] = s0 + 'mt'; }
        if (r.period === 'fin' && s0.indexOf('fin') < 0) {
          var res = r.our_goals > r.opp_goals ? 'Victoire' : r.our_goals < r.opp_goals ? 'Défaite' : 'Match nul';
          notify(res + ' · ' + LABEL[r.team], sc + ' (score saisi au gymnase)'); seenL[k] = (seenL[k] || '') + 'fin';
        }
      });
      kvSet('live', seenL);
    } catch (e) { console.log('live ' + e); }
  }

  // Actus du club
  if (cfg.news !== false) {
    try {
      var list = await (await fetch(NEWS, { headers: { apikey: KEY, Authorization: 'Bearer ' + KEY } })).json();
      var last = kvGet('news', null);
      if (Array.isArray(list) && list.length) {
        if (last !== null) {
          list.filter(function (n) { return n.id > last; }).reverse().slice(-3).forEach(function (n) {
            notify((n.kicker || 'Club') + ' · ' + n.title, String(n.body || '').slice(0, 140));
          });
        }
        kvSet('news', Math.max.apply(null, list.map(function (n) { return n.id; }).concat([last || 0])));
      } else if (last === null) kvSet('news', 0);
    } catch (e) { console.log('news ' + e); }
  }
}

addEventListener('check', async function (resolve, reject) {
  try { await check(); resolve(); } catch (e) { reject(e); }
});

// L'app envoie les équipes suivies et les réglages de notifications
addEventListener('config', async function (resolve, reject, args) {
  try {
    if (args && args.follow) kvSet('cfg', { follow: args.follow, scores: args.scores !== false, reminders: args.reminders !== false, news: args.news !== false });
    await check();
    resolve({ ok: true });
  } catch (e) { reject(e); }
});
