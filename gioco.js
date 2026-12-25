// Ombre su Insubria nel browser: mkxp-z (WebAssembly) + RetroArch, avviati con Nostalgist.js
import { Nostalgist } from './nostalgist.js';
const VERSIONE = 6; // la scrive assembla.sh
const $ = (i) => document.getElementById(i), q = new URLSearchParams(location.search);
const REMOTO = q.get('gioco'), MEM = +(q.get('mem') || 0), RADICE = '/ombre/opfs', FILE_GIOCO = 'ombre.mkxpz';
const iOS = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
const inHome = matchMedia('(display-mode: standalone)').matches || navigator.standalone;
const righe = [], tutto = []; // righe del motore, per capire gli errori
const stato = (t) => { $('stato').textContent = t; console.log('[pagina] ' + t); };
const barra = (f) => { $('barra').hidden = f == null; if (f != null) $('barra').firstElementChild.style.width = Math.round(f * 100) + '%'; };
const T0 = performance.now(); window.tempi = {}; const segna = (n) => { tempi[n] = Math.round(performance.now() - T0); };
const prova = (f, r) => { try { return f(); } catch { return r; } };

// --- disco del browser (OPFS)
async function cartella(p, crea = true) { let d = await navigator.storage.getDirectory(); for (const x of p.split('/').filter(Boolean)) d = await d.getDirectoryHandle(x, { create: crea }); return d; }
// Il processo che scrive apre la cartella da solo e riceve soltanto byte: alcuni Safari non lasciano passare ne' i riferimenti alle cartelle ne' i file.
async function scrivi(percorso, corpo, avanza, daQui = 0) { // testo, byte o file: il gioco non passa mai intero dalla memoria
  const dati = typeof corpo === 'string' ? new TextEncoder().encode(corpo) : corpo, quanti = dati instanceof Blob ? dati.size : dati.byteLength;
  const src = URL.createObjectURL(new Blob([`let h,n=0;onmessage=async(e)=>{const m=e.data;try{
    if(m.percorso){const p=m.percorso.split('/').filter(Boolean),nome=p.pop();let d=await navigator.storage.getDirectory();for(const x of p)d=await d.getDirectoryHandle(x,{create:true});
      h=await(await d.getFileHandle(nome,{create:true})).createSyncAccessHandle();await h.truncate(m.daQui);n=m.daQui;}
    else if(m.b){const b=new Uint8Array(m.b);let w=0;while(w<b.length){const k=h.write(b.subarray(w),{at:n+w});if(!k)throw new Error('spazio finito?');w+=k;}n+=w;}
    else{await h.flush();await h.close();h=null;}
    postMessage({n});}catch(x){try{h&&h.close()}catch{}postMessage({errore:x.name+': '+x.message});}}`], { type: 'text/javascript' }));
  const w = new Worker(src);
  const chiedi = (m, passa = []) => new Promise((ok, ko) => { w.onmessage = ({ data }) => data.errore ? ko(new Error('scrittura di ' + percorso + ': ' + data.errore)) : ok(data.n); w.onerror = (e) => ko(new Error('processo di scrittura: ' + (e.message || 'non parte'))); w.postMessage(m, passa); });
  try {
    await chiedi({ percorso, daQui });
    for (let p = 0; p < quanti; p += 4194304) { const b = await dati.slice(p, p + 4194304); const c = b instanceof Blob ? await b.arrayBuffer() : b.buffer; const n = await chiedi({ b: c }, [c]); if (dati instanceof Blob) avanza?.(n); }
    await chiedi({ fine: 1 });
  } finally { w.terminate(); URL.revokeObjectURL(src); }
}
async function pezzo(url, tipo) { // i .gz si scompattano qui: 40 MB di motore diventano circa 12 da scaricare
  const r = await fetch(url); if (!r.ok) throw new Error(url + ': ' + r.status); let b = new Uint8Array(await r.arrayBuffer());
  if (b[0] === 0x1f && b[1] === 0x8b) b = await new Response(new Blob([b]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer();
  return new Blob([b], { type: tipo });
}

// --- file del gioco: un .mkxpz (zip senza compressione)
async function controlla(f) {
  const v = new DataView(await f.slice(0, 4).arrayBuffer()), coda = new Uint8Array(await f.slice(Math.max(0, f.size - 65557)).arrayBuffer());
  if (f.size < 1e6 || v.getUint32(0, true) !== 0x04034b50) return 'Questo non è il file del gioco.';
  let i = coda.length - 22; while (i >= 0 && !(coda[i] === 0x50 && coda[i + 1] === 0x4b && coda[i + 2] === 5 && coda[i + 3] === 6)) i--;
  if (i < 0) return 'Il file è incompleto: scaricalo di nuovo.';
  const e = new DataView(coda.buffer, i), cd = await f.slice(e.getUint32(16, true), e.getUint32(16, true) + e.getUint32(12, true)).text();
  if (!cd.includes('Data/Scripts.rxdata')) return 'Questo zip non contiene il gioco.';
  if (cd.includes('Pokemon Essentials v21.1 2023-07-30/')) return 'Questo è lo zip per PC. Serve il file per il browser (.mkxpz).';
  return null;
}
async function dataGioco(f) {
  try {
    const coda = new DataView(await f.slice(f.size - 22).arrayBuffer()); if (coda.getUint32(0, true) !== 0x06054b50) return '';
    const cd = new DataView(await f.slice(coda.getUint32(16, true), coda.getUint32(16, true) + coda.getUint32(12, true)).arrayBuffer());
    let m = 0; for (let i = 0; i + 46 <= cd.byteLength && cd.getUint32(i, true) === 0x02014b50; i += 46 + cd.getUint16(i + 28, true) + cd.getUint16(i + 30, true) + cd.getUint16(i + 32, true)) m = Math.max(m, cd.getUint16(i + 14, true) * 65536 + cd.getUint16(i + 12, true));
    const d = m >>> 16, o = m & 65535, z = (n) => String(n).padStart(2, '0'); return `${z(d & 31)}/${z((d >> 5) & 15)}/${1980 + (d >> 9)} ${z(o >> 11)}:${z((o >> 5) & 63)}`;
  } catch { return ''; }
}
let nuova = 0, gioco = '';
async function versione() { // confronta la pagina aperta con quella pubblicata
  const e = $('versione'); const scrivi = (t) => { e.textContent = `Versione ${VERSIONE}${t}` + (gioco ? `\nFile del gioco del ${gioco}` : ''); };
  scrivi('');
  try { nuova = (await (await fetch('versione.json?t=' + Date.now(), { cache: 'no-store' })).json()).versione; } catch { return scrivi(' (non riesco a controllare se è la più recente)'); }
  scrivi(nuova > VERSIONE ? ` - è uscita la ${nuova}` : ' - è la più recente'); $('aggiorna').hidden = !(nuova > VERSIONE); $('aggiorna').textContent = 'Aggiorna alla versione ' + nuova;
}
async function installato() { try { let f = await (await (await cartella('gioco', false)).getFileHandle(FILE_GIOCO)).getFile(); const ok = +prova(() => localStorage.getItem('ombre-ok'), 0); if (ok && f.size > ok) { await scrivi('gioco/' + FILE_GIOCO, '', null, ok); f = await (await (await cartella('gioco', false)).getFileHandle(FILE_GIOCO)).getFile(); } return prova(() => localStorage.getItem('ombre-ok'), null) === String(f.size) ? f : null; } catch { return null; } }
// Aggiornamento: un .mkxpz piccolo con i soli file cambiati e "aggiornamento.json". I file nuovi si aggiungono in coda al gioco
// gia' copiato, poi si riscrive l'indice: finche' l'indice nuovo non e' completo resta valido quello vecchio.
async function indice(f) {
  const e = new DataView(await f.slice(f.size - 22).arrayBuffer()); if (f.size < 22 || e.getUint32(0, true) !== 0x06054b50) return null;
  const cd = new Uint8Array(await f.slice(e.getUint32(16, true), e.getUint32(16, true) + e.getUint32(12, true)).arrayBuffer()), v = new DataView(cd.buffer), r = new Map(), td = new TextDecoder();
  for (let i = 0; i + 46 <= cd.length && v.getUint32(i, true) === 0x02014b50;) { const n = v.getUint16(i + 28, true), l = 46 + n + v.getUint16(i + 30, true) + v.getUint16(i + 32, true); r.set(td.decode(cd.subarray(i + 46, i + 46 + n)), { voce: cd.slice(i, i + l), pos: v.getUint32(i + 42, true), peso: v.getUint32(i + 20, true), metodo: v.getUint16(i + 10, true) }); i += l; }
  return r;
}
async function corpo(f, x) { const h = new DataView(await f.slice(x.pos, x.pos + 30).arrayBuffer()), da = x.pos + 30 + h.getUint16(26, true) + h.getUint16(28, true); return { da, fine: da + x.peso }; }
async function aggiornaGioco(f, nuovi) { // restituisce un messaggio d'errore, o null
  const base = await installato(); if (!base) return 'Questo è un aggiornamento: prima scegli il file completo del gioco.';
  const j = nuovi.get('aggiornamento.json'), cj = await corpo(f, j), info = JSON.parse(await f.slice(cj.da, cj.fine).text()); nuovi.delete('aggiornamento.json');
  const origine = +(prova(() => localStorage.getItem('ombre-base'), 0) || base.size);
  if (!info.basi.includes(origine)) return 'Questo aggiornamento è per un\'altra versione del gioco: serve il file completo.';
  if ([...nuovi.values()].some((x) => x.metodo !== 0)) return 'Aggiornamento non valido.';
  const vecchi = await indice(base); if (!vecchi) return 'Il gioco copiato è danneggiato: scegli di nuovo il file completo.';
  const pezzi = []; let pos = base.size;
  for (const [nome, x] of nuovi) { const c = await corpo(f, x), b = f.slice(x.pos, c.fine), voce = x.voce.slice(); new DataView(voce.buffer).setUint32(42, pos, true); vecchi.set(nome, { voce }); pezzi.push(b); pos += b.size; }
  let lungo = 0; for (const x of vecchi.values()) { pezzi.push(x.voce); lungo += x.voce.length; }
  const e = new DataView(new ArrayBuffer(22)); e.setUint32(0, 0x06054b50, true); e.setUint16(8, vecchi.size, true); e.setUint16(10, vecchi.size, true); e.setUint32(12, lungo, true); e.setUint32(16, pos, true); pezzi.push(e.buffer);
  const agg = new Uint8Array(await new Blob(pezzi).arrayBuffer());
  await scrivi('gioco/' + FILE_GIOCO, agg, null, base.size); prova(() => { localStorage.setItem('ombre-ok', String(base.size + agg.length)); localStorage.setItem('ombre-base', String(origine)); });
  stato(`Gioco aggiornato (${nuovi.size === 1 ? '1 file' : nuovi.size + ' file'}). I salvataggi sono al loro posto.`); return null;
}
async function installa(f) {
  $('scegli').hidden = $('gioca').hidden = $('altro').hidden = true;
  const dentro = f.size < 2e8 ? await indice(f).catch(() => null) : null;
  if (dentro?.has('aggiornamento.json')) { stato('Aggiorno il gioco...'); const e = await aggiornaGioco(f, dentro); if (e) stato(e); return schermata(); }
  const err = await controlla(f); if (err) { stato(err); return schermata(); }
  const { quota = 0, usage = 0 } = await navigator.storage.estimate?.() ?? {};
  if (quota && quota - usage < f.size * 1.02) { stato(`Spazio insufficiente: servono ${Math.round(f.size / 1e6)} MB e il browser ne concede ${Math.round((quota - usage) / 1e6)}.`); return schermata(); }
  prova(() => localStorage.removeItem('ombre-ok')); stato(`Copio il gioco (${Math.round(f.size / 1e6)} MB)...\nTieni aperta questa pagina.`); barra(0);
  await scrivi('gioco/' + FILE_GIOCO, f, (n) => barra(n / f.size)); prova(() => { localStorage.setItem('ombre-ok', String(f.size)); localStorage.setItem('ombre-base', String(f.size)); });
  barra(null); stato('Gioco copiato.'); await schermata();
}

// --- salvataggi: gli stessi file della versione per PC (Game.rxdata, Game_2.rxdata, ...)
const SALVA = 'saves/mkxp-z/mkxp-z/Saves/Ombre su Insubria-';
async function salvataggi() { const r = []; try { for await (const [n, h] of (await cartella(SALVA, false)).entries()) if (/^Game(_\d+)?\.rxdata$/.test(n)) { const f = await h.getFile(); if (f.size) r.push(new File([await f.arrayBuffer()], n, { type: 'application/octet-stream' })); } } catch { /* ancora nessuno */ } return r.sort((a, b) => a.name.localeCompare(b.name)); }
async function esporta() {
  const f = await salvataggi(); if (!f.length) return stato('Non ci sono ancora salvataggi.');
  if (navigator.canShare?.({ files: f })) { try { await navigator.share({ files: f }); return stato('Salvataggi esportati.'); } catch (e) { if (e.name === 'AbortError') return; } }
  for (const x of f) { const a = document.createElement('a'); a.href = URL.createObjectURL(x); a.download = x.name; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 60000); await new Promise((r) => setTimeout(r, 400)); }
  stato('Salvataggi scaricati.');
}
async function importa(lista) {
  let n = 0; for (const f of lista) {
    const b = new Uint8Array(await f.arrayBuffer()); if (b[0] !== 4 || b[1] !== 8) { stato(`${f.name} non è un salvataggio del gioco.`); return; }
    const k = +(/Game_(\d+)/.exec(f.name)?.[1] || 1), nome = k > 1 ? `Game_${k}.rxdata` : 'Game.rxdata';
    if ((await salvataggi()).some((x) => x.name === nome) && !confirm(`La Partita ${k} esiste già. La sostituisco con ${f.name}?`)) continue;
    await scrivi(SALVA + '/' + nome, b); n++;
  }
  stato(n === 1 ? 'Importato 1 salvataggio.' : `Importati ${n} salvataggi.`);
}

// --- audio su iPhone: riparte al primo tocco o quando si torna sulla pagina
const audio = new Set(); for (const k of ['AudioContext', 'webkitAudioContext']) if (window[k]) { const O = window[k]; window[k] = class extends O { constructor(...a) { super(...a); audio.add(this); } }; }
const sveglia = () => { for (const c of audio) if (c.state !== 'running' && c.state !== 'closed') c.resume().catch(() => {}); };
for (const e of ['pointerdown', 'touchend', 'keydown']) addEventListener(e, sveglia, { passive: true, capture: true });
document.addEventListener('visibilitychange', () => { if (!document.hidden) { sveglia(); acceso(); } });
let blocco; async function acceso() { try { blocco = await navigator.wakeLock?.request('screen'); } catch { /* non importa */ } }

async function schermata() {
  const f = await installato(); gioco = f ? await dataGioco(f) : ''; versione(); $('scegli').hidden = !!f; $('gioca').hidden = !f; $('altro').hidden = false; $('cambia').hidden = !f;
  if (f && /^(Prep|Gioco copiato)/.test($('stato').textContent)) stato('Pronto.');
  if (!f && /^Prep/.test($('stato').textContent)) stato('Scegli il file del gioco (.mkxpz) che ti è stato inviato.\nSi copia una volta sola.');
  $('nota').textContent = iOS && !inHome && !f ? 'Su iPhone, prima di scegliere il file: tocca Condividi, poi "Aggiungi alla schermata Home", e apri il gioco da lì. Così occupa tutto lo schermo e Safari non cancella i salvataggi dopo una settimana.' : '';
}

async function avvia() {
  $('gioca').disabled = true; $('altro').hidden = $('aggiorna').hidden = true; stato('Scarico il motore...'); segna('tocco'); acceso(); navigator.storage.persist?.();
  let js2; const [js, wasm] = await Promise.all([pezzo('motore/mkxp-z_libretro.js', 'text/javascript'), pezzo('motore/mkxp-z_libretro.wasm.gz', 'application/wasm')]); segna('motore');
  if (q.get('tex')) js2 = new Blob([`{const M=${+q.get('tex')},P=WebGL2RenderingContext.prototype,g=P.getParameter;P.getParameter=function(x){return x===3379||x===34024?M:g.call(this,x)};for(const f of ['texImage2D','texStorage2D']){const o=P[f];P[f]=function(...a){const w=f==='texImage2D'?a[3]:a[3],h=a[4];if(w>M||h>M)console.log('[motore] TEXTURE TROPPO GRANDE '+f+' '+w+'x'+h);return o.apply(this,a)}}}\n`, js], { type: 'text/javascript' });
  // script caricati prima del gioco: zz-anil-web.rb (Anil-Online, GPL v3), poi i nostri; la prova solo con ?prova=1
  const PRE = ['zz-anil-web.rb', 'zzy-ombre-web.rb', ...(q.get('prova') ? ['zzz-ombre-prova.rb'] : []), ...(q.get('traccia') ? ['zzx-traccia.rb'] : [])], opz = {};
  for (const f of PRE) {
    let t = await (await fetch(f, { cache: 'no-cache' })).text();
    if (f === 'zzy-ombre-web.rb') t = `# encoding: utf-8\nOMBRE_VERSIONE = ${VERSIONE}\nOMBRE_GIOCO = '${gioco}'\n` + t;
    if (f === 'zz-anil-web.rb') t = '# encoding: utf-8\nmodule AnilWebLab; OPTS = {"gc"=>"rapida","img"=>"4"}.freeze; end\n' + t;
    await scrivi('system/mkxp-z/Scripts/Preload/' + f, t); opz['mkxp-z_preload-' + [...f].map((c) => c.charCodeAt(0).toString(16).padStart(2, '0')).join('')] = 'enabled';
  }
  await cartella(SALVA); await cartella('states');
  let memoria; for (const mb of MEM ? [MEM] : [1024, 768, 512]) { try { memoria = new WebAssembly.Memory({ initial: 2048, maximum: mb * 16, shared: true }); console.log('[pagina] memoria massima ' + mb + ' MB'); break; } catch (e) { console.log('[pagina] ' + mb + ' MB no: ' + e.message); } }
  if (!memoria) throw new Error('Memoria insufficiente: chiudi le altre schede e riprova.'); window.memoria = memoria;
  const fine = (t) => { $('avvio').hidden = false; $('gioca').hidden = true; $('altro').hidden = false; stato(t); $('nota').textContent = righe.slice(-6).join('\n'); $('diagnosi').hidden = false; };
  const riga = (t) => { console.log('[motore] ' + t); if (!/»|SET_HW_RENDER|Requesting OpenGL/.test(t)) { tutto.push(((performance.now() - T0) / 1000).toFixed(1) + ' ' + t.replace('[libretro INFO] [mkxp-z stdout] ', '')); if (tutto.length > 1500) tutto.splice(400, 100); }
    if (/\] GUASTO/.test(t)) $('diagnosi').hidden = false; if (!/»|\[INFO\]/.test(t)) { righe.push(t.replace(/^.*?stdout\] /, '')); if (righe.length > 200) righe.shift(); }
    const m = /\[ombre-web\] fps ([\d.]+)/.exec(t); if (m) { $('avvio').hidden = true; if (q.get('fps') !== '0') { $('dati').hidden = false; $('dati').textContent = Math.round(m[1]) + ' fps'; } }
    const s = /»s (\d+):/.exec(t); if (s) barra(Math.min(1, s[1] / 877)); if (/primer cuadro/.test(t)) { segna('primo'); $('avvio').hidden = true; } };
  const n = await Nostalgist.prepare({
    element: '#canvas', core: { name: 'mkxp-z', js: js2 || js, wasm },
    emscriptenModule: { wasmMemory: memoria, preRun: [(m) => { m.ENV.OPFS_MOUNT = RADICE; }], print: riga, printErr: riga, onAbort: (w) => fine('Il motore si è fermato: ' + w) },
    retroarchConfig: { savefile_directory: RADICE + '/saves', savestate_directory: RADICE + '/states', system_directory: RADICE + '/system', log_verbosity: true, libretro_log_level: 1, frontend_log_level: 1,
      input_player1_a: 'z', input_player1_b: 'x', input_player1_x: 'shift', input_player1_y: 'a', input_player1_l3: 's', input_player1_r3: 'd', input_player1_l: 'q', input_player1_r: 'w', input_player1_l2: 'ctrl', input_player1_r2: 'rshift', input_player1_start: 'alt', input_player1_select: 'nul', input_menu_toggle: 'f1' },
    retroarchCoreConfig: { 'mkxp-z_saveStateSize': '256', ...opz },
  });
  const M = n.getEmscripten().Module; M.setCanvasSize ||= () => {}; // le misure le segue da solo RetroArch (ResizeObserver)
  M.arguments = [RADICE + '/gioco/' + FILE_GIOCO]; window.nost = n; segna('pronto');
  stato('Carico il gioco...\nPuò volerci un minuto.'); barra(0.02);
  await n.start(); segna('partito'); comandi(n);
}
function scheda() { try { const g = document.createElement('canvas').getContext('webgl2'), x = g.getExtension('WEBGL_debug_renderer_info'); return (x ? g.getParameter(x.UNMASKED_RENDERER_WEBGL) : g.getParameter(g.RENDERER)) + ', immagini fino a ' + g.getParameter(g.MAX_TEXTURE_SIZE); } catch (e) { return String(e); } }
async function diagnosi() {
  const t = ['Ombre su Insubria web, versione ' + VERSIONE + ', gioco del ' + (gioco || '?') + ', diagnosi del ' + new Date().toString(), navigator.userAgent, 'scheda: ' + scheda(), `schermo ${innerWidth}x${innerHeight} x${devicePixelRatio}, memoria ${navigator.deviceMemory ?? '?'} GB, motore ${window.memoria ? Math.round(window.memoria.buffer.byteLength / 1048576) : 0} MB, tempi ${JSON.stringify(tempi)}`, '', ...tutto].join('\n');
  const b = $('diagnosi'), detto = (x) => { b.textContent = x; setTimeout(() => { b.textContent = 'Copia diagnosi'; b.hidden = true; }, 3000); };
  try { await navigator.clipboard.writeText(t); detto('Copiata: incollala in chat'); }
  catch { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([t], { type: 'text/plain' })); a.download = 'diagnosi_ombre.txt'; a.click(); detto('Scaricata'); }
}
function comandi(n) {
  const tasto = (id, b) => { const e = $(id); let giu = false; const su = (v) => { if (giu === v) return; giu = v; e.classList.toggle('su', v); for (const x of b) v ? n.pressDown(x) : n.pressUp(x); };
    e.onpointerdown = (v) => { e.setPointerCapture(v.pointerId); su(true); }; e.onpointerup = e.onpointercancel = e.onlostpointercapture = () => su(false); };
  tasto('a', ['a']); tasto('b', ['b']); tasto('menu', ['x']); tasto('vel', ['l']); tasto('x', ['y']); tasto('y', ['l3']); tasto('z', ['r3']);
  const c = $('croce'); let ora = null; const vai = (d) => { if (d === ora) return; if (ora) { n.pressUp(ora); c.querySelector(`[d=${ora}]`).classList.remove('su'); } ora = d; if (d) { n.pressDown(d); c.querySelector(`[d=${d}]`).classList.add('su'); } };
  const dove = (e) => { const r = c.getBoundingClientRect(), x = e.clientX - r.left - r.width / 2, y = e.clientY - r.top - r.height / 2; return Math.hypot(x, y) < 16 ? null : Math.abs(x) > Math.abs(y) ? (x > 0 ? 'right' : 'left') : (y > 0 ? 'down' : 'up'); };
  let giu = false; c.onpointerdown = (e) => { giu = true; c.setPointerCapture(e.pointerId); vai(dove(e)); }; c.onpointermove = (e) => { if (giu) vai(dove(e)); }; c.onpointerup = c.onpointercancel = c.onlostpointercapture = () => { giu = false; vai(null); };
  document.addEventListener('contextmenu', (e) => e.preventDefault());
}

// Dove il sito non manda le intestazioni COOP/COEP (GitHub Pages) le aggiunge un service worker: si aspetta che sia attivo e si ricarica
async function isola() {
  const vecchio = 'Questo browser non permette al gioco di partire.\nServono Safari o Chrome aggiornati, non in navigazione privata.';
  const n = +prova(() => sessionStorage.getItem('ombre-iso'), 0) || 0; stato('Preparo la pagina...');
  if (!navigator.serviceWorker || n >= 3) throw new Error(vecchio);
  try { await navigator.serviceWorker.register('coi-serviceworker.js'); } catch (e) { throw new Error(vecchio + '\n(' + e.message.slice(0, 160) + ')'); }
  await Promise.race([navigator.serviceWorker.ready, new Promise((_, ko) => setTimeout(() => ko(new Error('Connessione troppo lenta: ricarica la pagina.')), 45000))]);
  prova(() => sessionStorage.setItem('ombre-iso', String(n + 1))); location.reload();
}

addEventListener('error', (e) => tutto.push('ERRORE ' + e.message)); addEventListener('unhandledrejection', (e) => tutto.push('ERRORE ' + (e.reason?.message || e.reason)));
async function main() {
  $('versione').textContent = 'Versione ' + VERSIONE;
  if (!crossOriginIsolated) return isola();
  prova(() => sessionStorage.removeItem('ombre-iso'));
  if (!navigator.storage?.getDirectory) throw new Error('Questo browser è troppo vecchio: aggiornalo e riprova.');
  $('scegli').onclick = $('cambia').onclick = () => $('file').click(); $('file').onchange = (e) => { const f = e.target.files[0]; e.target.value = ''; if (f) installa(f).catch(guasto); };
  $('esporta').onclick = () => esporta().catch(guasto); $('importa').onclick = () => $('fsalva').click(); $('fsalva').onchange = (e) => { const f = [...e.target.files]; e.target.value = ''; importa(f).catch(guasto); };
  $('gioca').onclick = () => avvia().catch(guasto); $('aggiorna').onclick = () => location.replace('./?v=' + nuova); $('diagnosi').onclick = () => diagnosi(); $('dati').onclick = () => { $('diagnosi').hidden = !$('diagnosi').hidden; };
  if (REMOTO) { const testa = await fetch(REMOTO, { method: 'HEAD' }); if (!(await installato()) || q.get('nuovo') || +testa.headers.get('content-length') !== (await installato()).size) await installa(await (await fetch(REMOTO)).blob()); }
  await schermata(); if (q.get('auto') && !$('gioca').hidden) $('gioca').click();
}
const guasto = (e) => { tutto.push('ERRORE PAGINA ' + (e?.name || '') + ': ' + (e?.message || e) + '\n' + (e?.stack || '')); $('diagnosi').hidden = false; $('avvio').hidden = false; barra(null); stato('Errore: ' + (e?.message || e)); console.error(e); $('gioca').disabled = false; };
main().catch(guasto);
