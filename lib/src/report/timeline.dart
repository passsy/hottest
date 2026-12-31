import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/resource_monitor.dart';

void writeTimeline(String path, List<TestTimelineEntry> tests, ResourceMonitor monitor, int peakWorkers) {
  const mib = 1024 * 1024;
  final data = jsonEncode({
    'peakWorkers': peakWorkers,
    'memoryScope': Platform.isMacOS ? 'Physical RAM including non-free caches' : 'Physical RAM in use',
    'cpuScope': Platform.isLinux ? 'CPU within available limits' : 'System CPU',
    'tests': [
      for (final test in tests)
        {...test.toJson(), 'startMs': test.startMs, 'endMs': test.endMs, 'schedule': test.schedule},
    ],
    'samples': [
      for (final sample in monitor.samples)
        {
          'tMs': sample.tMs,
          'cpu': sample.cpuCores,
          'rss': sample.rssBytes / mib,
          'coordinatorCpu': sample.coordinatorCpuCores,
          'coordinatorRss': sample.coordinatorRssBytes / mib,
          'systemCpu': sample.systemCpuCores,
          'systemRss': sample.systemMemoryBytes == null ? null : sample.systemMemoryBytes! / mib,
        },
    ],
  }).replaceAll('<', r'\u003c');
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(_html.replaceFirst('TIMELINE_DATA', data));
  stdout.writeln('Timeline: $path');
}

const _html = r'''
<!doctype html>
<html lang='en'><head><meta charset='utf-8'>
<meta name='viewport' content='width=device-width, initial-scale=1'>
<title>Worker timeline · hottest</title>
<style>
* { box-sizing:border-box }
html { scrollbar-gutter:stable }
body { margin:0; background:#10141c; color:#e7edf7; font:14px/1.5 system-ui,sans-serif; font-variant-numeric:tabular-nums }
main { max-width:1680px; margin:auto; padding:clamp(12px,3vw,48px) }
header,nav,footer { display:flex; flex-wrap:wrap; gap:10px; align-items:center }
header { justify-content:space-between; margin-bottom:22px }
h1 { margin:0; font-size:23px; letter-spacing:-.7px }
h1 span { color:#ffa578; margin-right:12px }
section { background:#191f2a; border:1px solid #303a4a; border-radius:14px; padding:16px; margin-bottom:18px }
button,input,select { color:inherit; font:inherit; padding:7px 12px; border:1px solid #414e63; border-radius:7px; background:#222c3c; max-width:100% }
button { cursor:pointer } button:hover { border-color:#ffa578 } button:disabled { opacity:.45; cursor:default }
input { flex:1; min-width:130px } p,footer,#stats { color:#aab8cf }
canvas { width:100%; display:block; cursor:crosshair; touch-action:pan-y }
.peaks { display:flex; flex-wrap:wrap; gap:4px 20px; font-size:12px; color:#b7c5db; padding:9px 0 2px; border-top:1px solid #303a4a }
.peaks strong { min-width:76px; color:#e7edf7 }
#cursor { position:absolute; top:0; bottom:0; pointer-events:none; width:1px; background:#fff9 }
#hint .readings { display:grid; grid-template-columns:1fr auto auto; gap:4px 16px; color:#d5deef; text-align:right }
#hint .readings span:nth-child(3n+1) { text-align:left }
#plot { position:relative; user-select:none }
#selection { position:absolute; inset-block:0; pointer-events:none; background:#75bcff33; border-inline:2px solid #99daff }
#hint { position:fixed; z-index:2; pointer-events:none; width:min(390px,94vw); padding:12px 15px;
  background:#080d16; border:1px solid #53667f; border-radius:10px; box-shadow:0 6px 24px #0007;
  overflow-wrap:anywhere; font-size:13px }
#hint strong,#hint small { display:block }
#hint small { color:#b3c2d9; margin-bottom:8px; font-size:12px }
#hint div { color:#ffbd90; margin-top:7px; white-space:pre-line }
#range { margin-left:auto; color:#b3c2d9 }
.balance { color:#65daca } .steal { color:#ffb17a }
tbody tr:hover { background:#242f40 }
td:nth-child(5) { white-space:normal; min-width:145px }
 #lanes { max-height:54vh; overflow-y:auto; scrollbar-width:thin }
#detail { min-height:46px; margin:12px 0 0; overflow-wrap:anywhere; color:#d5deef }
footer { justify-content:space-between; margin-top:12px }
table { border-collapse:collapse; width:100%; text-align:left; font-size:13px }
td,th { padding:9px 8px; border-bottom:1px solid #303a4a; white-space:nowrap }
td:first-child { white-space:normal; overflow-wrap:anywhere; width:48%; min-width:180px }
td small { display:block; color:#aab8cf }
.swatch { display:inline-block; width:9px; height:9px; border-radius:3px; margin-right:8px }
.failed { color:#ff918c } .skipped { color:#b8c2d4 }
</style></head>
<body><main>
<header><h1><span>hottest</span>Worker timeline</h1><div id='stats'></div></header>
<section>
<nav><input id='search' type='search' placeholder='Find a test or file' aria-label='Find a test or file'>
<select id='outcome' aria-label='Test result'><option value=''>All outcomes</option><option>passed</option><option>failed</option><option>skipped</option></select>
<select id='scheduling' aria-label='Scheduling'>
<option value=''>All scheduling decisions</option>
<option value='balance' id='balanceCount'></option>
<option value='steal' id='stealCount'></option>
</select>
<button id='out' aria-label='Zoom out'>−</button><button id='in' aria-label='Zoom in'>+</button>
<button id='reset'>Reset zoom</button></nav>
<footer><span>Colors identify files. <b class='balance'>●</b> Load balancing · <b class='steal'>◆</b> Work stealing. Hover for details or drag to zoom.</span><span id='range'></span></footer>
<div id='plot'>
<canvas id='axis' aria-label='Elapsed time since run start'></canvas>
<div id='lanes'></div>
<div id='cpuPeaks' class='peaks'></div>
<canvas id='cpu' aria-label='CPU usage in cores'></canvas>
<div id='rssPeaks' class='peaks'></div>
<canvas id='rss' aria-label='RAM usage'></canvas>
<div id='cursor' hidden></div>
<div id='selection' hidden></div></div>
<div id='hint' hidden><strong></strong><small></small><span></span><div></div></div>
<div id='detail' role='status'></div>
</section>
<section>
<div style='overflow-x:auto'><table><thead><tr><th>Test / file</th><th>Worker</th><th>Start</th><th>Duration</th><th>Scheduling</th><th>Result</th></tr></thead><tbody id='rows'></tbody></table></div>
<footer><span id='count'></span><div><button id='back'>Previous</button> <button id='next'>Next</button></div></footer>
</section>
</main>
<script type='application/json' id='data'>TIMELINE_DATA</script>
<script>
'use strict';
const byId = id => document.getElementById(id);
const {tests, samples, peakWorkers, cpuScope, memoryScope} = JSON.parse(byId('data').textContent);
tests.sort((left,right) => left.startMs - right.startMs);
const files = new Map(), workers = new Map();
let last = 0;
for (const test of tests) {
  if (!files.has(test.file)) files.set(test.file, `hsl(${(files.size*137.508+178)%360} 70% 68%)`);
  if (!workers.has(test.worker)) workers.set(test.worker, []);
  workers.get(test.worker).push(test);
  last = Math.max(last, test.endMs);
}
const first = tests[0]?.startMs ?? 0;
const duration = last-first;
last = Math.max(first + 1, last);
let start = first, end = last, page = 0, visible = [], drag = null;
const seconds = ms => (ms/1000).toFixed(end-start < 20 ? 6 : 3) + 's';
const span = test => +((test.endMs-test.startMs).toFixed(3)) + ' ms';
const nameOf = test => test.name.slice(test.file.length).trim() || test.name;
function scheduling(test) {
  if (test.hook) return '';
  const s = test.schedule;
  if (s.position > 1) {
    return '';
  }
  if (s.reason === 'balance') {
    return 'balance';
  }
  if (s.sharedWith.length && (s.reason === 'tail' || s.reason === 'warmTail')) {
    return 'steal';
  }
  return '';
}
const reasons = {
  priority: ['Previous failure', 'This file had a failing test last run.'],
  declared: ['Declared file', 'This slot already declared the file, so it gets preference.'],
  queued: ['Next file', 'This was the next unclaimed file in the queue.'],
  continued: ['Same file', 'The worker continued its current file.'],
  balance: ['Load balancing', 'Estimated work per worker on this file exceeded an even share.'],
  warmTail: ['Revisited file', 'All files were claimed. This previously visited file had the most work per worker among familiar files.'],
  tail: ['Remaining work', 'All files were claimed. This file had the most remaining work per worker.']
};
function label(test) {
  if (test.hook) return 'Group hook';
  const s = test.schedule;
  if (scheduling(test) === 'balance') {
    return '● Load balancing';
  }
  if (scheduling(test) === 'steal') {
    return '◆ Work stealing';
  }
  return s.position > 1 ? 'Same batch' : reasons[s.reason][0];
}
function why(test) {
  if (test.hook) return 'Runs with the group.';
  const s = test.schedule;
  const peers = s.sharedWith.map(id => 'Worker ' + id).join(', ');
  const lines = [label(test) + ' at ' + seconds(s.atMs) + '.'];
  if (peers) lines.push('Shared with ' + peers + '.');
  if (s.shareMs != null) {
    lines.push('Before joining, this file had ' + seconds(s.shareMs) +
      ' of queued work per worker, above the fair share of ' + seconds(s.evenShareMs) + '.' +
      (s.reconstructed ? ' Reconstructed from saved estimates.' : ''));
  } else {
    lines.push(reasons[s.reason][1]);
  }
  if (s.batchSize > 1) lines.push('Test ' + s.position + ' of ' + s.batchSize + ' sent together.');
  if (s.seed != null) lines.push('Shuffled order (seed ' + s.seed + ').');
  else if (s.isolation === 'file') lines.push('Tests run in file order.');
  else lines.push((s.failedLast ? 'Failed last run. ' : '') +
    'Within the file, failures first, then longest estimates first. ' +
    (s.estimateMs == null ? 'No history, ranked as 100 ms.' : 'Estimate ' + s.estimateMs + ' ms.'));
  return lines.join('\n');
}
const hint = byId('hint');
function showTest(event,test) {
  const [name,file,info,decision] = hint.children;
  name.textContent = nameOf(test);
  file.textContent = test.file;
  info.textContent = ['Worker ' + test.worker, test.outcome, seconds(test.startMs) + ' – ' + seconds(test.endMs),
    span(test) + ' span', test.ms + (test.hook ? ' ms hook' : ' ms test'), test.cpuMs == null ? '' : test.cpuMs + ' ms CPU'].filter(Boolean).join(' · ');
  decision.className = '';
  decision.textContent = why(test);
  placeHint(event);
}
function placeHint(event) {
  hint.hidden = false;
  const x = event.clientX + 16, y = event.clientY + 16;
  hint.style.left = Math.max(4, x + hint.offsetWidth < innerWidth ? x : event.clientX - hint.offsetWidth - 16) + 'px';
  hint.style.top = Math.max(4,Math.min(innerHeight-hint.offsetHeight-4,y)) + 'px';
}
byId('balanceCount').textContent = '● Load balancing (' + tests.filter(t => scheduling(t) === 'balance').length + ')';
byId('stealCount').textContent = '◆ Work stealing (' + tests.filter(t => scheduling(t) === 'steal').length + ')';
byId('stats').textContent = `${tests.filter(t => !t.hook).length.toLocaleString()} tests  ·  ${files.size} files  ·  ${peakWorkers} peak workers  ·  ${seconds(duration)} test window`;
const lanes = new Map();
for (const id of [...workers.keys()].sort((left,right) => left-right)) {
  const canvas = document.createElement('canvas');
  canvas.setAttribute('aria-label', `Worker ${id}`);
  canvas.style.height = '34px';
  byId('lanes').append(canvas);
  lanes.set(canvas,{id,entries:workers.get(id)});
}
const margin = 96;
let width, ticks;
const position = ms => margin + (ms-start)/(end-start)*width;
const timeAt = event => start + Math.max(0, Math.min(1, (event.clientX-byId('plot').getBoundingClientRect().left-margin)/width))*(end-start);
function prepare(canvas, height, label) {
  const scale = window.devicePixelRatio || 1;
  canvas.style.height = `${height}px`;
  canvas.width = Math.round(canvas.clientWidth*scale);
  canvas.height = Math.round(height*scale);
  const context = canvas.getContext('2d');
  context.scale(scale,scale);
  context.font = '12px system-ui';
  context.fillStyle = '#b7c5db';
  context.fillText(label, 0, height/2+4);
  for (let index=0; index<=ticks; index++) {
    const time = start+(end-start)*index/ticks;
    const pixel = position(time);
    if (canvas.id === 'axis') {
      context.textAlign = 'center';
      context.fillText(seconds(time),pixel,18);
    } else {
      context.fillStyle = '#303a4a';
      context.fillRect(pixel,0,1,height);
    }
  }
  context.save();
  context.beginPath();
  context.rect(margin,0,width,height);
  context.clip();
  return context;
}
const cursor = byId('cursor');
const workerOnly = samples.length > 0 && samples[0].coordinatorCpu == null;
const series = [
  {name:workerOnly ? 'Workers' : 'Hottest', color:'#65daca'},
  {name:'Other (est.)', color:'#ffb17a'},
  {name:'Total', color:'#bdadff'}
];
function readings(worker, coordinator, total) {
  const hottest = worker + (coordinator ?? 0);
  // Overlapping RSS and sampling skew can put the process sum above the system reading.
  const other = total != null && total >= hottest ? total - hottest : null;
  return [hottest, other, total, worker, coordinator];
}
for (const s of samples) {
  s.cpu = readings(s.cpu,s.coordinatorCpu,s.systemCpu);
  s.rss = readings(s.rss,s.coordinatorRss,s.systemRss);
}
function value(key,n) {
  if (n == null) {
    return '—';
  }
  if (key === 'cpu') {
    return n.toFixed(2) + ' cores';
  }
  return n >= 1024 ? (n/1024).toFixed(2) + ' GiB' : n.toFixed(1) + ' MiB';
}
let windowSamples;
const peaks = {};
function resources(key,label) {
  const header = byId(key+'Peaks');
  const title = document.createElement('strong');
  title.textContent = label + ' peaks';
  header.replaceChildren(title);
  const context = prepare(byId(key),78,label);
  if (!windowSamples.length) {
    context.fillText('No samples in this interval',margin+8,40);
    return;
  }
  peaks[key] = Array(5).fill(null);
  for (const sample of windowSamples) {
    for (const [i,n] of sample[key].entries()) {
      if (n != null) peaks[key][i] = Math.max(peaks[key][i] ?? 0,n);
    }
  }
  const ceiling = Math.max(...peaks[key].slice(0,3)) || 1;
  for (const [i,{name,color}] of series.entries()) {
    if (workerOnly && i > 0) {
      break;
    }
    const metric = document.createElement('span');
    metric.style.color = color;
    metric.textContent = name + '  ' + value(key,peaks[key][i]);
    header.append(metric);
    context.strokeStyle = context.fillStyle = color;
    context.lineWidth = i === 0 ? 2.5 : 1.5;
    context.beginPath();
    let connected = false;
    for (const sample of windowSamples) {
      const n = sample[key][i];
      if (n == null) {
        connected = false;
        continue;
      }
      const x = position(sample.tMs), y = 70-62*n/ceiling;
      if (connected) context.lineTo(x,y);
      else context.moveTo(x,y);
      context.fillRect(x-1,y-1,2,2);
      connected = true;
    }
    context.stroke();
  }
  context.restore();
}
function showResources(event,sample,key) {
  cursor.hidden = false;
  cursor.style.left = position(sample.tMs) + 'px';
  const [title,subtitle,info,grid] = hint.children;
  title.textContent = 'Sample at ' + seconds(sample.tMs);
  subtitle.textContent = workerOnly ? 'Only worker data was recorded' : cpuScope + ' · ' + memoryScope;
  info.textContent = '';
  grid.className = 'readings';
  grid.replaceChildren();
  function row(name,current,peak,color) {
    for (const text of [name,current,peak]) {
      const cell = document.createElement('span');
      cell.textContent = text;
      if (color) cell.style.color = color;
      grid.append(cell);
    }
  }
  for (const metric of [key,key === 'cpu' ? 'rss' : 'cpu']) {
    row(metric === 'cpu' ? 'CPU' : 'RAM','At cursor','Visible peak','#acb9ce');
    const items = workerOnly ? series.slice(0,1) : [...series,{name:'↳ Workers'},{name:'↳ Coordinator'}];
    for (const i of workerOnly ? [0] : [0,3,4,1,2]) {
      row(items[i].name,value(metric,sample[metric][i]),value(metric,peaks[metric][i]),items[i].color);
    }
  }
  placeHint(event);
}
function inWindow(test) {
  if (test.startMs === test.endMs) {
    return test.startMs >= start && test.startMs <= end;
  }
  return test.endMs > start && test.startMs < end;
}
function updateRange() {
  byId('range').textContent = seconds(start) + ' – ' + seconds(end) + ' · ' + (end-start).toFixed(1) + ' ms';
}
function draw() {
  width = Math.max(1,byId('lanes').clientWidth-margin-32);
  ticks = Math.max(1,Math.floor(width/98));
  prepare(byId('axis'),30,'Run time');
  const query = byId('search').value.toLowerCase();
  const outcome = byId('outcome').value;
  visible = tests.filter(test => inWindow(test) &&
    (!outcome || test.outcome === outcome) && (!query || test.name.toLowerCase().includes(query) || test.file.toLowerCase().includes(query)));
  const decision = byId('scheduling').value;
  if (decision) visible = visible.filter(test => scheduling(test) === decision);
  const matches = new Set(visible);
  for (const [canvas,lane] of lanes) {
    const context = prepare(canvas,34,`Worker ${lane.id}`);
    lane.hits = [];
    for (const test of lane.entries) {
      if (!inWindow(test)) {
        continue;
      }
      const left = Math.max(margin,Math.min(margin+width-1,position(test.startMs)));
      const size = Math.max(1,Math.min(margin+width,position(test.endMs))-left-1);
      lane.hits.push({test,left,right:left+size});
      context.globalAlpha = matches.has(test) ? 1 : .13;
      context.fillStyle = files.get(test.file);
      context.fillRect(left,4,size,26);
      if (test.outcome === 'failed') {
        context.fillStyle = '#ff514e';
        context.fillRect(left,26,size,4);
      }
      if (size > 55) {
        context.save();
        context.beginPath(); context.rect(left,4,size-4,26); context.clip();
        context.fillStyle = '#111722';
        context.fillText(nameOf(test),left+6,21);
        context.restore();
      }
    }
    for (const hit of lane.hits) {
      const kind = scheduling(hit.test);
      if (!kind || !matches.has(hit.test)) {
        continue;
      }
      hit.marker = true;
      context.globalAlpha = 1;
      context.fillStyle = kind === 'balance' ? '#65daca' : '#ffb17a';
      context.strokeStyle = '#10141c';
      context.lineWidth = 2;
      context.beginPath();
      if (kind === 'balance') {
        context.arc(hit.left,6,5,0,Math.PI*2);
      } else {
        context.moveTo(hit.left,0); context.lineTo(hit.left+6,6);
        context.lineTo(hit.left,12); context.lineTo(hit.left-6,6);
      }
      context.closePath(); context.fill(); context.stroke();
    }
  }
  windowSamples = samples.filter(sample => sample.tMs >= start && sample.tMs <= end);
  resources('cpu','CPU');
  resources('rss','RAM');
  cursor.hidden = true;
  hint.hidden = true;
  byId('detail').textContent = workerOnly ? 'This run recorded workers only. Run again to capture system usage.' :
    'Peaks cover the visible interval, sampled every 250 ms. Hottest includes the coordinator, workers, and the programs your tests start. Other ≈ total minus Hottest. Shared memory and sample timing can affect estimates. — means unavailable.';
  updateRange();
  byId('out').disabled = byId('reset').disabled = start === first && end === last;
  byId('in').disabled = end-start <= 1;
  page = 0;
  renderTable();
}
const pageSize = 50;
function renderTable() {
  const rows = byId('rows');
  rows.replaceChildren();
  const offset = page*pageSize;
  for (const test of visible.slice(offset,offset+pageSize)) {
    const row = rows.insertRow();
    const cell = row.insertCell();
    const swatch = document.createElement('span');
    swatch.className = 'swatch'; swatch.style.background = files.get(test.file);
    const file = document.createElement('small'); file.textContent = test.file;
    cell.append(swatch,nameOf(test),file);
    for (const value of [test.worker, seconds(test.startMs), span(test), label(test), test.outcome]) row.insertCell().textContent = value;
    row.cells[4].className = scheduling(test);
    row.cells[4].append(document.createElement('small'));
    if (!test.hook) {
      const peers = test.schedule.sharedWith.map(id => 'W' + id).join(', ');
      row.cells[4].lastChild.textContent = 'Picked ' + seconds(test.schedule.atMs) + (peers ? ' · shared with ' + peers : '');
    }
    row.onpointermove = event => showTest(event,test);
    row.onpointerleave = () => hint.hidden = true;
    row.lastChild.className = test.outcome;
  }
  byId('count').textContent = visible.length ? `${offset+1}–${Math.min(offset+pageSize,visible.length)} of ${visible.length} entries` : 'No matching tests';
  byId('back').disabled = page === 0;
  byId('next').disabled = offset+pageSize >= visible.length;
}
const selection = byId('selection');
function cancelDrag() {
  if (drag !== null) updateRange();
  selection.hidden = true;
  drag = null;
}
function zoom(factor) {
  const size = Math.min(last-first,Math.max(1,(end-start)*factor));
  start = Math.max(first,Math.min(last-size,(start+end-size)/2));
  end = start+size;
  draw();
}
for (const canvas of document.querySelectorAll('canvas')) {
  const lane = lanes.get(canvas);
  canvas.onpointerdown = event => {
    if (event.button !== 0 || !event.isPrimary || event.offsetX < margin) {
      return;
    }
    hint.hidden = true;
    cursor.hidden = true;
    canvas.setPointerCapture(event.pointerId);
    drag = timeAt(event);
  };
  canvas.onpointercancel = canvas.onlostpointercapture = cancelDrag;
  canvas.onpointerleave = () => { hint.hidden = cursor.hidden = true; };
  canvas.onpointerup = event => {
    if (!event.isPrimary || drag === null) {
      return;
    }
    const time = timeAt(event);
    const from = drag;
    cancelDrag();
    if (Math.abs(position(time)-position(from)) > 6) {
      start = Math.min(time,from);
      end = Math.min(last,Math.max(start+1,time,from));
      start = Math.max(first,Math.min(start,end-1));
      draw();
    }
  };
  canvas.onpointermove = event => {
    const time = timeAt(event);
    if (drag !== null) {
      selection.hidden = false;
      selection.style.left = position(Math.min(drag,time)) + 'px';
      selection.style.width = Math.abs(position(time)-position(drag)) + 'px';
      byId('range').textContent = seconds(Math.min(drag,time)) + ' – ' + seconds(Math.max(drag,time));
    } else if (lane) {
      const x = event.offsetX, y = event.offsetY;
      const marker = y <= 12 && lane.hits.findLast(hit => hit.marker && Math.abs(x-hit.left) <= 6);
      const hit = marker || (y >= 4 && y <= 30 && lane.hits.findLast(hit => hit.left <= x && x < hit.right));
      if (hit) showTest(event,hit.test);
      else hint.hidden = true;
    } else if (canvas.id !== 'axis' && windowSamples.length && event.offsetX >= margin && event.offsetX <= margin+width) {
      const nearest = windowSamples.reduce((best,sample) => Math.abs(sample.tMs-time)<Math.abs(best.tMs-time) ? sample : best);
      showResources(event,nearest,canvas.id);
    } else {
      hint.hidden = cursor.hidden = true;
    }
  };
}
byId('in').onclick = () => zoom(.5);
byId('out').onclick = () => zoom(2);
byId('scheduling').onchange = draw;
window.addEventListener('scroll', () => { hint.hidden = cursor.hidden = true; }, true);
byId('back').onclick = () => { page--; renderTable(); };
byId('next').onclick = () => { page++; renderTable(); };
byId('search').oninput = draw;
byId('outcome').onchange = draw;
byId('reset').onclick = () => { start = first; end = last; draw(); };
window.onresize = draw;
draw();
</script></body></html>''';
