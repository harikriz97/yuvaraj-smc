// SMC Desk phone relay. The laptop pushes a read-only snapshot (needs SECRET_), the installed phone app
// reads it (needs VIEW_). Both keys live in Secret.js, which is never committed. Nothing here can trade.
const CHUNK = 90000;               // CacheService holds at most 100 KB per value
const TTL = 21600;                 // 6 h (cache maximum); the laptop refreshes every 15 s

function out_(o) { return ContentService.createTextOutput(JSON.stringify(o)).setMimeType(ContentService.MimeType.JSON); }
function ok_(k, want) { return typeof want === 'string' && want.length >= 24 && k === want; }

// two blobs: 's' = dashboard snapshot (small, every 10 s), 'c' = chart candles (big, every 60 s)
function save_(text, p) {
  p = p || 's';
  const c = CacheService.getScriptCache(), parts = {}, n = Math.ceil(text.length / CHUNK);
  for (let i = 0; i < n; i++) parts[p + i] = text.slice(i * CHUNK, (i + 1) * CHUNK);
  parts[p === 's' ? 'n' : p + 'n'] = String(n);
  c.putAll(parts, TTL);
}

function load_(p) {
  p = p || 's';
  const c = CacheService.getScriptCache(), n = Number(c.get(p === 's' ? 'n' : p + 'n') || 0);
  if (!n) return null;
  const keys = []; for (let i = 0; i < n; i++) keys.push(p + i);
  const got = c.getAll(keys); let t = '';
  for (const k of keys) { if (got[k] === undefined || got[k] === null) return null; t += got[k]; }
  return t;
}

function doPost(e) {
  let b; try { b = JSON.parse(e.postData.contents); } catch (x) { return out_({ok: false, error: 'bad data'}); }
  if (b.view !== undefined && (b.sub || b.unsub)) {               // phone app: turn notifications on / off
    if (!ok_(b.view, VIEW_)) return out_({ok: false, error: 'key'});
    return out_(subs_(function (m) {
      if (b.unsub) { delete m[String(b.unsub)]; return; }
      const ep = b.sub && b.sub.endpoint;
      if (typeof ep !== 'string' || ep.indexOf('https://') !== 0 || JSON.stringify(b.sub).length > 1500) throw new Error('bad sub');
      m[ep] = {endpoint: ep, keys: b.sub.keys, at: Date.now()};
      const eps = Object.keys(m).sort(function (a, c) { return m[c].at - m[a].at; });
      eps.slice(MAX_SUBS).forEach(function (k) { delete m[k]; });     // keep the newest devices only
    }));
  }
  if (b.view !== undefined) {                                     // phone app: read only
    if (!ok_(b.view, VIEW_)) return out_({ok: false, error: 'key'});
    const t = load_(b.part === 'c' ? 'c' : 's');
    return t ? ContentService.createTextOutput('{"ok":true,"' + (b.part === 'c' ? 'candles' : 'snap') + '":' + t + '}').setMimeType(ContentService.MimeType.JSON)
             : out_({ok: false, error: 'empty'});
  }
  if (!ok_(b.secret, SECRET_)) return out_({ok: false, error: 'secret'});
  if (b.subs) return out_({ok: true, subs: Object.values(subsMap_())});          // laptop: who gets pushes
  if (b.drop) return out_(subs_(function (m) { b.drop.forEach(function (k) { delete m[k]; }); }));
  if (!b.snap && !b.candles) return out_({ok: false, error: 'no snap'});
  const lock = LockService.getScriptLock(); if (!lock.tryLock(15000)) return out_({ok: false, error: 'busy'});
  try { if (b.snap) save_(JSON.stringify(b.snap), 's'); else save_(JSON.stringify(b.candles), 'c'); return out_({ok: true}); }
  catch (x) { return out_({ok: false, error: String(x).slice(0, 80)}); }
  finally { lock.releaseLock(); }
}

// push subscriptions (endpoint -> {endpoint, keys}) in script properties
const MAX_SUBS = 10;
function subsMap_() { try { return JSON.parse(PropertiesService.getScriptProperties().getProperty('subs') || '{}'); } catch (x) { return {}; } }
function subs_(change) {
  const lock = LockService.getScriptLock(); if (!lock.tryLock(15000)) return {ok: false, error: 'busy'};
  try { const m = subsMap_(); change(m); PropertiesService.getScriptProperties().setProperty('subs', JSON.stringify(m)); return {ok: true}; }
  catch (x) { return {ok: false, error: String(x.message || x).slice(0, 80)}; }
  finally { lock.releaseLock(); }
}

function doGet() { return ContentService.createTextOutput('SMC Desk relay'); }
