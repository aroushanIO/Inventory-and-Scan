/* Café · shared code for the customer site (/), staff app (/staff/) and admin panel (/admin/).
   Everything goes to Supabase through three database functions (see supabase/02_inventory.sql):
     cafe_public  customers, no key       cafe_api  staff and admin, needs a key       cafe_stock  GET link for teammates
   The Supabase URL and publishable key below are safe to be public: on their own they can only call those functions. */
window.CAFE = (function(){
'use strict';
var CONFIG = Object.assign({
  SUPABASE_URL: 'https://dnvfeihwxhxcoroicblr.supabase.co',
  PUBLISHABLE_KEY: 'sb_publishable_7GFBgbOec5crx3J1f0uvvQ_mBNnsdzo'
}, window.CAFE_CONFIG || {});

/* ---------- talking to Supabase ---------- */
function rpc(fn, payload){
  return fetch(CONFIG.SUPABASE_URL.replace(/\/$/, '') + '/rest/v1/rpc/' + fn, {
    method: 'POST',
    headers: { 'apikey': CONFIG.PUBLISHABLE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ payload: payload })
  }).then(function(r){
    return r.json().catch(function(){ return null; }).then(function(j){
      if (!r.ok) throw new Error((j && (j.message || j.error)) || ('Server error ' + r.status));
      return j;
    });
  });
}
// A key kept in this browser. A setup link (…#key=ck_…) saves it once and is cleared from the address bar.
function keyStore(name){
  var store = {
    get: function(){ try{ return localStorage.getItem(name) || ''; }catch(e){ return ''; } },
    set: function(k){ try{ localStorage.setItem(name, k); }catch(e){} },
    clear: function(){ try{ localStorage.removeItem(name); }catch(e){} }
  };
  var h = new URLSearchParams((location.hash || '').replace(/^#/, ''));
  if (h.get('key')){
    store.set(h.get('key'));
    try{ history.replaceState(null, '', location.pathname + location.search); }catch(e){ location.hash = ''; }
  }
  return store;
}
function api(getKey){
  return function(action, data){
    if (!getKey()) return Promise.reject(new Error('This device isn’t connected yet'));
    return rpc('cafe_api', Object.assign({ action: action, key: getKey() }, data || {}));
  };
}

/* ---------- small helpers ---------- */
var $ = function(id){ return document.getElementById(id); };
function el(tag, cls, text){ var e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; }
function uuid(p){ return (p || 'w') + '-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10); }
var toastT;
function toast(msg){ var t = $('toast'); if (!t) return; t.textContent = msg; t.hidden = false; clearTimeout(toastT); toastT = setTimeout(function(){ t.hidden = true; }, 2800); }
function ymd(d){ var p = function(x){ return String(x).padStart(2,'0'); }; return d.getFullYear()+'-'+p(d.getMonth()+1)+'-'+p(d.getDate()); }
function timeOf(iso){ return iso ? new Date(iso).toLocaleTimeString([], { hour:'numeric', minute:'2-digit' }) : ''; }
function dayTime(iso){ return iso ? new Date(iso).toLocaleString([], { month:'short', day:'numeric', hour:'numeric', minute:'2-digit' }) : ''; }
function num(n, dp){ if (n === null || n === undefined || n === '') return ''; var f = Math.pow(10, dp === undefined ? 2 : dp); return String(Math.round(Number(n) * f) / f); }
function loading(text){ var d = el('div','loading'); d.appendChild(el('div','spin')); d.appendChild(document.createTextNode(text || 'Loading…')); return d; }

var ICONS = [[/rtd|soda|bottle|can/i,'🥤'],[/drink|coffee|tea|beverage/i,'☕'],[/sweet|dessert|pastr|cake/i,'🥐'],[/savou?ry|empanada/i,'🥟'],
  [/breakfast/i,'🍳'],[/sandwich/i,'🥪'],[/bread|bake/i,'🍞'],[/salad/i,'🥗'],[/juice|smoothie/i,'🧃']];
function catIcon(c){ for (var i = 0; i < ICONS.length; i++) if (ICONS[i][0].test(c)) return ICONS[i][1]; return '🍽️'; }
function iconFor(cat, item){
  item = item || '';
  if (/water/i.test(item)) return '💧';
  if (/juice/i.test(item)) return '🧃';
  if (/tea\b/i.test(item)) return '🍵';
  if (/iced/i.test(item)) return '🧊';
  if (/croissant/i.test(item)) return '🥐';
  if (/cinnamon/i.test(item)) return '🌀';
  if (/arepa|bono|almojabana/i.test(item)) return '🫓';
  return catIcon(cat + ' ' + item);
}

/* receipt-parser:start (plain functions, no page access) */
var RC_SKIP = /\b(sub ?total|total|tax|vat|gst|tip|gratuity|change|cash|card|visa|master ?card|amex|debit|credit|balance|amount|paid|payment|tender|thank|thanks|welcome|server|cashier|table|guest|date|time|tel|phone|www|http|address|street|st\.|ave|suite|invoice|receipt|order ?#|ticket|check ?#|trans|auth|approval|ref|discount|coupon|refund|void|signature|copy)\b/i;
var RC_STOP = { and:1, the:1, x:1, qty:1, ea:1, each:1, pc:1, pcs:1, w:1, with:1, of:1, a:1, an:1, s:1 };
function rcNorm(t){
  return String(t || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase()
    .replace(/&/g, ' and ').replace(/[^a-z0-9]+/g, ' ').trim();
}
function rcTokens(t){ return rcNorm(t).split(' ').filter(function(w){ return w && !RC_STOP[w] && !/^\d+$/.test(w); }); }
function rcLev(a, b){
  if (a === b) return 0;
  var m = a.length, n = b.length, prev = [], cur = [], i, j;
  for (j = 0; j <= n; j++) prev[j] = j;
  for (i = 1; i <= m; i++){
    cur = [i];
    for (j = 1; j <= n; j++) cur[j] = Math.min(prev[j] + 1, cur[j-1] + 1, prev[j-1] + (a[i-1] === b[j-1] ? 0 : 1));
    prev = cur;
  }
  return prev[n];
}
function rcSame(a, b){
  if (a === b) return true;
  var s = a.length <= b.length ? a : b, l = a.length <= b.length ? b : a;
  if (s.length >= 3 && l.indexOf(s) === 0) return true;           // abbreviation: emp → empanada
  if (s.length < 4) return false;
  return 1 - rcLev(a, b) / l.length >= 0.75;                       // OCR typos: latle → latte
}
// Pull a quantity off the line and return the rest. Prices are removed first so 4.50 is never read as 4.
function rcQty(line){
  var t = ' ' + line.replace(/[$€£]?\s?\d+[.,]\d{2}\b/g, ' ').replace(/\s+/g, ' ') + ' ', q = null, m;
  if ((m = t.match(/^\s*(\d{1,3})\s*(?:[x×*@]\s*|\s)(?=\S*[a-z])/i))) { q = +m[1]; t = t.slice(m[0].length); }
  else if ((m = t.match(/(?:^|\s)(?:qty|quantity)[:\s]*(\d{1,3})\b/i))) { q = +m[1]; t = t.replace(m[0], ' '); }
  else if ((m = t.match(/\s[x×*]\s?(\d{1,3})\b/i)) || (m = t.match(/\s(\d{1,3})\s?[x×]\s/i))) { q = +m[1]; t = t.replace(m[0], ' '); }
  else if ((m = t.match(/\s(\d{1,2})\s*$/))) { q = +m[1]; t = t.slice(0, m.index); }
  if (!q || q < 1 || q > 99) q = 1;
  return { qty: q, rest: t.trim() };
}
function rcScore(lineToks, itemToks){
  if (!lineToks.length || !itemToks.length) return 0;
  var hitItem = itemToks.filter(function(it){ return lineToks.some(function(lt){ return rcSame(lt, it); }); }).length;
  var hitLine = lineToks.filter(function(lt){ return itemToks.some(function(it){ return rcSame(lt, it); }); }).length;
  if (!hitItem) return 0;
  return 0.6 * hitItem / itemToks.length + 0.4 * hitLine / lineToks.length;
}
// text: what OCR read. items: [{item, category}]. Returns { receiptNo, rows: [{item, qty, text, candidates, check}], unmatched: [text] }
function parseReceipt(text, items){
  var prepared = items.map(function(m){ return { item: m.item, toks: rcTokens(m.item) }; });
  var rows = [], unmatched = [], receiptNo = '';
  var rn = String(text || '').match(/\b(?:order|receipt|invoice|inv|ticket|check|chk|transaction|trans|bill)\s*(?:no\.?|number|num|#|id)?\s*[:#.]?\s*([a-z0-9-]*\d[a-z0-9-]*)\b/i);
  if (rn && rn[1].length >= 3 && rn[1].length <= 20) receiptNo = rn[1].toUpperCase();
  String(text || '').split(/\r?\n/).forEach(function(raw){
    var line = raw.replace(/\s+/g, ' ').trim();
    if (line.replace(/[^a-z]/gi, '').length < 3) return;
    if (RC_SKIP.test(line)) return;
    var qr = rcQty(line), toks = rcTokens(qr.rest);
    if (!toks.length) return;
    var scored = prepared.map(function(p){ return { item: p.item, score: rcScore(toks, p.toks) }; })
      .filter(function(x){ return x.score >= 0.5; })
      .sort(function(a, b){ return b.score - a.score; });
    if (!scored.length){ unmatched.push(line); return; }
    var best = scored[0], close = scored.filter(function(x){ return best.score - x.score < 0.08; });
    rows.push({ item: best.item, qty: qr.qty, text: line,
      candidates: close.map(function(x){ return x.item; }), check: close.length > 1 || best.score < 0.55 });
  });
  // the same item on several lines becomes one row
  var merged = [];
  rows.forEach(function(r){
    var same = !r.check && merged.filter(function(x){ return x.item === r.item && !x.check; })[0];
    if (same){ same.qty = Math.min(999, same.qty + r.qty); same.text += ' · ' + r.text; }
    else merged.push(r);
  });
  return { receiptNo: receiptNo, rows: merged, unmatched: unmatched };
}
/* receipt-parser:end */

/* ---------- reading a photo of a receipt or invoice (Tesseract, loaded only when needed) ---------- */
var OCR = Object.assign({
  script: 'https://cdn.jsdelivr.net/npm/tesseract.js@5.1.1/dist/tesseract.min.js',
  workerPath: 'https://cdn.jsdelivr.net/npm/tesseract.js@5.1.1/dist/worker.min.js',
  corePath: 'https://cdn.jsdelivr.net/npm/tesseract.js-core@5.1.1',
  langPath: 'https://cdn.jsdelivr.net/npm/@tesseract.js-data/eng@1.0.0/4.0.0_best_int'
}, CONFIG.OCR || {});
var ocrWorker = null, ocrProgress = function(){};
function loadScript(src){
  return new Promise(function(res, rej){
    if (window.Tesseract) return res();
    var sc = document.createElement('script'); sc.src = src; sc.onload = res;
    sc.onerror = function(){ rej(new Error('Couldn’t load the reader. Check the internet connection.')); };
    document.head.appendChild(sc);
  });
}
function getWorker(){
  if (ocrWorker) return ocrWorker;
  ocrWorker = loadScript(OCR.script).then(function(){
    return Tesseract.createWorker('eng', 1, {
      workerPath: OCR.workerPath, corePath: OCR.corePath, langPath: OCR.langPath,
      logger: function(m){
        var pct = Math.round((m.progress || 0) * 100);
        if (m.status === 'recognizing text') ocrProgress('Reading…', 30 + pct * 0.7);
        else if (/load|init/.test(m.status || '')) ocrProgress('Getting the reader ready…', Math.min(30, pct * 0.3));
      }
    });
  }).then(function(w){
    return w.setParameters({ tessedit_pageseg_mode: '6', preserve_interword_spaces: '1' }).then(function(){ return w; });
  }).catch(function(e){ ocrWorker = null; throw e; });
  return ocrWorker;
}
// Grey, contrast-stretched, ~1800px wide: reads far better than a raw phone photo
function prepImage(file){
  return new Promise(function(res, rej){
    var url = URL.createObjectURL(file), img = new Image();
    img.onload = function(){
      var scale = Math.min(2.5, 1800 / Math.max(img.width, img.height) * (img.width > img.height ? 1 : 1.1));
      var c = document.createElement('canvas'); c.width = Math.round(img.width * scale); c.height = Math.round(img.height * scale);
      var g = c.getContext('2d'); g.drawImage(img, 0, 0, c.width, c.height);
      var d = g.getImageData(0, 0, c.width, c.height), px = d.data, lo = 255, hi = 0, i, v;
      for (i = 0; i < px.length; i += 16){ v = px[i] * .299 + px[i+1] * .587 + px[i+2] * .114; if (v < lo) lo = v; if (v > hi) hi = v; }
      var span = Math.max(40, hi - lo);
      for (i = 0; i < px.length; i += 4){
        v = (px[i] * .299 + px[i+1] * .587 + px[i+2] * .114 - lo) * 255 / span;
        v = v < 0 ? 0 : v > 255 ? 255 : v; px[i] = px[i+1] = px[i+2] = v;
      }
      g.putImageData(d, 0, 0);
      res({ canvas: c, url: url });
    };
    img.onerror = function(){ URL.revokeObjectURL(url); rej(new Error('That file isn’t an image we can read.')); };
    img.src = url;
  });
}
// file → Promise<{ text, thumb }>; onProgress(text, percent)
function readImage(file, onProgress){
  ocrProgress = onProgress || function(){};
  ocrProgress('Getting the reader ready…', 4);
  var thumb = '';
  return Promise.all([prepImage(file), getWorker()]).then(function(r){
    thumb = r[0].url; ocrProgress('Reading…', 30);
    return r[1].recognize(r[0].canvas);
  }).then(function(res){ return { text: (res && res.data && res.data.text) || '', thumb: thumb }; });
}

return { CONFIG: CONFIG, rpc: rpc, keyStore: keyStore, api: api, $: $, el: el, uuid: uuid, toast: toast, ymd: ymd,
  timeOf: timeOf, dayTime: dayTime, num: num, loading: loading, iconFor: iconFor, catIcon: catIcon,
  parseReceipt: parseReceipt, rcQty: rcQty, readImage: readImage };
})();
