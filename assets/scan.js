/* Café · barcode reading for stock-in (ported from Potato Scan).
   The phone tries each reader until one works:
     1. the phone's built-in reader (Android Chrome)
     2. ZXing compiled to WebAssembly (iPhone and others)
     3. ZXing JavaScript and Quagga2 as last resorts for still photos
   A number only counts after the same code is read in 2 frames in a row (3 for short codes), so misreads are rare.
   Usage: CAFE_SCAN.start(videoEl, onCode, onStatus) · CAFE_SCAN.stop() · CAFE_SCAN.decodeFile(file) → {code, format} | null */
window.CAFE_SCAN = (function(){
'use strict';
var BASE = (document.currentScript && document.currentScript.src || location.href).replace(/[^/]*$/, '') + 'lib/';

function loadScript(urls){
  return new Promise(function(res){
    var next = function(i){
      if (i >= urls.length) return res(false);
      var s = document.createElement('script'); s.src = urls[i];
      s.onload = function(){ res(true); }; s.onerror = function(){ s.remove(); next(i + 1); };
      document.head.appendChild(s);
    };
    next(0);
  });
}
var libs = null, wasmOk = null;
function libsReady(){
  if (libs) return libs;
  wasmOk = loadScript([BASE + 'zxing-wasm-reader.js', 'https://cdn.jsdelivr.net/npm/zxing-wasm@3.1.6/dist/iife/reader/index.js']).then(function(ok){
    if (!ok || !window.ZXingWASM) return false;
    try{ ZXingWASM.prepareZXingModule({ overrides: { locateFile: function(path, prefix){ return path.endsWith('.wasm') ? BASE + path : prefix + path; } } }); }
    catch(e){ return false; }
    return true;
  });
  libs = Promise.all([wasmOk,
    loadScript([BASE + 'zxing.min.js', 'https://cdn.jsdelivr.net/npm/@zxing/library@0.21.3/umd/index.min.js']),
    loadScript([BASE + 'quagga.min.js', 'https://cdn.jsdelivr.net/npm/@ericblade/quagga2@1.8.4/dist/quagga.min.js'])]);
  return libs;
}

// 0012345678905, 012345678905 and 00012345678905 are the same product → 012345678905
function canon(code){
  var s = String(code || '').trim();
  if (/^\d{12,14}$/.test(s)){ var t = s.replace(/^0+/, ''); return t.length <= 12 ? t.padStart(12, '0') : t.padStart(13, '0'); }
  return s;
}
var fmtName = function(f){ return String(f).toUpperCase().replace(/_/g, ' ').replace(/^(EAN|UPC) (\d+|[AE])$/, '$1-$2'); };
var WASM_FMT = { EAN13:'EAN-13', EAN8:'EAN-8', UPCA:'UPC-A', UPCE:'UPC-E', ISBN:'EAN-13', Code128:'CODE 128', Code39:'CODE 39', Code93:'CODE 93', Codabar:'CODABAR', ITF:'ITF', ITF14:'ITF' };
var ok = function(r){ return r && r.code && r.format !== 'EAN-8' && !/:\/\//.test(r.code) && r.code.length <= 48; };

var native;
function nativeDetector(){
  if (native !== undefined) return Promise.resolve(native);
  native = null;
  if (!('BarcodeDetector' in window)) return Promise.resolve(null);
  return BarcodeDetector.getSupportedFormats().then(function(f){
    if (f.indexOf('ean_13') >= 0 || f.indexOf('upc_a') >= 0) native = new BarcodeDetector({ formats: f.filter(function(x){ return !/qr|matrix|aztec|pdf|maxi/.test(x); }) });
    return native;
  }).catch(function(){ return null; });
}
function readNative(c){
  return nativeDetector().then(function(d){
    if (!d) return null;
    return d.detect(c).then(function(rs){ return rs.map(function(r){ return { code: r.rawValue, format: fmtName(r.format) }; }).filter(ok)[0] || null; })
      .catch(function(){ return null; });
  });
}
var wasmBroken = false;
function readWasm(c){
  if (wasmBroken) return Promise.resolve(null);
  return libsReady().then(function(){ return wasmOk; }).then(function(ready){
    if (!ready) return null;
    var img = c.getContext('2d').getImageData(0, 0, c.width, c.height);
    return ZXingWASM.readBarcodes(img, { tryHarder: true, tryRotate: true, tryInvert: false, maxNumberOfSymbols: 1,
      formats: ['EAN13','UPCA','UPCE','Code128','Code39','Code93','Codabar','ITF'] })
      .then(function(res){ return res.filter(function(r){ return r.isValid !== false && r.text; })
        .map(function(r){ return { code: r.text, format: WASM_FMT[r.format] || fmtName(r.format) }; }).filter(ok)[0] || null; });
  }).catch(function(e){ wasmBroken = true; return null; });
}
var zx = null;
function zxReader(){
  if (zx || !window.ZXing) return zx;
  var F = ZXing.BarcodeFormat, H = ZXing.DecodeHintType, h = new Map();
  h.set(H.TRY_HARDER, true); h.set(H.POSSIBLE_FORMATS, [F.EAN_13, F.UPC_A, F.UPC_E, F.CODE_128, F.CODE_39, F.CODE_93, F.CODABAR, F.ITF]);
  zx = new ZXing.BrowserMultiFormatReader(h);
  return zx;
}
function zxTry(c){
  var r = zxReader(); if (!r) return Promise.resolve(null);
  return r.decodeFromImageUrl(c.toDataURL('image/jpeg', .92)).then(function(res){
    var x = { code: res.getText(), format: fmtName(ZXing.BarcodeFormat[res.getBarcodeFormat()]) }; return ok(x) ? x : null;
  }).catch(function(){ return null; });
}
function quagga(c, size){
  if (!window.Quagga) return Promise.resolve(null);
  return new Promise(function(res){
    try{
      Quagga.decodeSingle({ src: c.toDataURL('image/jpeg', .92), numOfWorkers: 0, locate: true, inputStream: { size: size },
        locator: { patchSize: 'medium', halfSample: true },
        decoder: { readers: ['ean_reader','upc_reader','upc_e_reader','code_128_reader','code_39_reader','code_93_reader','codabar_reader','i2of5_reader'] } },
        function(r){ res(r && r.codeResult && r.codeResult.code ? { code: r.codeResult.code, format: fmtName(r.codeResult.format) } : null); });
    }catch(e){ res(null); }
  });
}
function canvasOf(src, maxSide, rotate){
  var sw = src.videoWidth || src.naturalWidth || src.width, sh = src.videoHeight || src.naturalHeight || src.height;
  var s = Math.min(1, maxSide / Math.max(sw, sh)), w = Math.round(sw * s), h = Math.round(sh * s);
  var c = document.createElement('canvas'); c.width = rotate ? h : w; c.height = rotate ? w : h;
  var x = c.getContext('2d', { willReadFrequently: true }); x.fillStyle = '#fff'; x.fillRect(0, 0, c.width, c.height);
  if (rotate){ x.translate(h, 0); x.rotate(Math.PI / 2); }
  x.drawImage(src, 0, 0, w, h); return c;
}
function first(fns){
  return fns.reduce(function(p, fn){ return p.then(function(r){ return r || fn(); }); }, Promise.resolve(null));
}

// A still photo: try hard
function decodeFile(file){
  return libsReady().then(function(){
    return new Promise(function(res, rej){
      var url = URL.createObjectURL(file), img = new Image();
      img.onload = function(){ res(img); }; img.onerror = function(){ rej(new Error('That file isn’t an image we can read.')); };
      img.src = url;
    });
  }).then(function(img){
    var big = canvasOf(img, 2000, false);
    return first([
      function(){ return readNative(big); },
      function(){ return readWasm(big); },
      function(){ return zxTry(canvasOf(img, 1600, false)); },
      function(){ return zxTry(canvasOf(img, 1000, true)); },
      function(){ return quagga(big, 800); },
      function(){ return quagga(big, 1280); }
    ]);
  }).then(function(r){ return r ? { code: canon(r.code), format: r.format } : null; });
}

// Live camera
var stream = null, timer = null;
function start(video, onCode, onStatus){
  onStatus = onStatus || function(){};
  libsReady();
  return navigator.mediaDevices.getUserMedia({ video: { facingMode: { ideal: 'environment' }, width: { ideal: 1280 }, height: { ideal: 720 } } })
    .then(function(s){
      stream = s; video.srcObject = s; video.setAttribute('playsinline', ''); video.muted = true;
      return video.play().catch(function(){});
    }).then(function(){
      var busy = false, cand = { code: '', n: 0, t: 0 }, last = { code: '', t: 0 };
      onStatus('Hold the barcode inside the box');
      timer = setInterval(function(){
        if (busy || !video.videoWidth || !stream) return; busy = true;
        var c = canvasOf(video, 1280, false);
        nativeDetector().then(function(d){ return d ? readNative(c) : readWasm(c).then(function(r){ return r || zxTry(c); }); })
          .then(function(r){
            if (!r) return;
            var code = canon(r.code);
            if (code === last.code && Date.now() - last.t < 2500) return;
            var need = code.length >= 12 ? 2 : 3;
            if (cand.code === code && Date.now() - cand.t < 1500) cand.n++; else cand = { code: code, n: 1, t: 0 };
            cand.t = Date.now();
            if (cand.n < need){ onStatus('Reading… hold still'); return; }
            cand = { code: '', n: 0, t: 0 }; last = { code: code, t: Date.now() };
            onStatus('Hold the barcode inside the box');
            onCode({ code: code, format: r.format });
          }).catch(function(){}).then(function(){ busy = false; });
      }, 200);
    });
}
function stop(){
  clearInterval(timer); timer = null;
  if (stream){ stream.getTracks().forEach(function(t){ t.stop(); }); stream = null; }
}
function running(){ return !!stream; }

return { start: start, stop: stop, running: running, decodeFile: decodeFile, canon: canon };
})();
