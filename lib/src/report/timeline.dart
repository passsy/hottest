import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/resource_monitor.dart';

void writeTimeline(String path, List<TestTimelineEntry> tests, ResourceMonitor monitor, int peakWorkers) {
  final data = jsonEncode({
    'peakWorkers': peakWorkers,
    'tests': tests,
    'samples': [
      for (final sample in monitor.samples)
        {'tMs': sample.tMs, 'cpu': sample.cpuCores, 'rss': sample.rssBytes / (1024 * 1024)},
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
#axis { cursor:default } #lanes { max-height:54vh; overflow-y:auto; scrollbar-width:thin }
#detail { min-height:46px; margin:12px 0 0; overflow-wrap:anywhere; color:#d5deef }
footer { justify-content:space-between; margin-top:12px }
table { border-collapse:collapse; width:100%; text-align:left; font-size:13px }
td,th { padding:9px 8px; border-bottom:1px solid #303a4a; white-space:nowrap }
td:first-child { white-space:normal; overflow-wrap:anywhere; width:65%; min-width:180px }
td small { display:block; color:#aab8cf }
.swatch { display:inline-block; width:9px; height:9px; border-radius:3px; margin-right:8px }
.failed { color:#ff918c } .skipped { color:#b8c2d4 }
</style></head>
<body><main>
<header><h1><span>hottest</span>Worker timeline</h1><div id='stats'></div></header>
<section>
<nav><input id='search' type='search' placeholder='Find a test or file' aria-label='Find a test or file'>
<select id='outcome' aria-label='Initial outcome'><option value=''>All outcomes</option><option>passed</option><option>failed</option><option>skipped</option></select>
<button id='reset'>Reset zoom</button></nav>
<p>One color per file. Gaps have no recorded test. Hover for details, drag across time to zoom.</p>
<canvas id='axis' aria-label='Elapsed time since run start'></canvas>
<div id='lanes'></div>
<canvas id='cpu' aria-label='Worker CPU usage in cores'></canvas>
<canvas id='rss' aria-label='Worker memory usage in MiB'></canvas>
<div id='detail' role='status'></div>
</section>
<section>
<div style='overflow-x:auto'><table><thead><tr><th>Test / file</th><th>Worker</th><th>Start</th><th>Span</th><th>Initial result</th></tr></thead><tbody id='rows'></tbody></table></div>
<footer><span id='count'></span><div><button id='back'>Previous</button> <button id='next'>Next</button></div></footer>
</section>
</main>
<script type='application/json' id='data'>TIMELINE_DATA</script>
<script>
'use strict';
const byId = id => document.getElementById(id);
const {tests, samples, peakWorkers} = JSON.parse(byId('data').textContent);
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
const seconds = ms => (ms/1000).toFixed(3) + 's';
const span = test => `${test.endMs-test.startMs} ms`;
const caption = test => `Worker ${test.worker} · ${seconds(test.startMs)} · ${span(test)} · ${test.outcome} · ${test.name}`;
byId('stats').textContent = `${tests.length.toLocaleString()} tests  ·  ${files.size} files  ·  ${peakWorkers} peak workers  ·  ${seconds(duration)} test window`;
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
const timeAt = event => start + Math.max(0, Math.min(1, (event.offsetX-margin)/width))*(end-start);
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
let windowSamples;
function resources(key, label, color) {
  const peak = windowSamples.reduce((max,sample) => Math.max(max,sample[key]),0);
  const context = prepare(byId(key),64,label);
  context.fillStyle = color;
  if (!windowSamples.length) {
    context.fillText('No samples in this interval',margin+8,36);
    return;
  }
  context.strokeStyle = color;
  context.lineWidth = 2;
  context.beginPath();
  for (const sample of windowSamples) {
    const pixel = position(sample.tMs);
    const top = 56-46*sample[key]/(peak || 1);
    context.lineTo(pixel,top);
    context.fillRect(pixel-1,top-1,3,3);
  }
  context.stroke();
  context.restore();
  context.fillStyle = color;
  context.fillText(`Peak ${peak.toFixed(key === 'cpu' ? 2 : 1)}`,0,52);
}
function draw() {
  width = Math.max(1,byId('lanes').clientWidth-margin-32);
  ticks = Math.max(1,Math.floor(width/88));
  prepare(byId('axis'),30,'Run time');
  const query = byId('search').value.toLowerCase();
  const outcome = byId('outcome').value;
  visible = tests.filter(test => test.endMs >= start && test.startMs <= end &&
    (!outcome || test.outcome === outcome) && (!query || test.name.toLowerCase().includes(query) || test.file.toLowerCase().includes(query)));
  const matches = new Set(visible);
  for (const [canvas,lane] of lanes) {
    const context = prepare(canvas,34,`Worker ${lane.id}`);
    for (const test of lane.entries) {
      if (test.endMs < start || test.startMs > end) continue;
      const left = Math.min(margin+width-1,position(test.startMs));
      const size = Math.max(1,position(test.endMs)-left-1);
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
        context.fillText(test.file.split('/').pop(),left+6,21);
        context.restore();
      }
    }
  }
  windowSamples = samples.filter(sample => sample.tMs >= start && sample.tMs <= end);
  resources('cpu','CPU · cores','#65daca');
  resources('rss','RSS · MiB','#c6a4ff');
  byId('detail').textContent = tests.length ? 'Worker totals are sampled every 250 ms. Test spans show the first pass, before diagnostic retries.' : 'No test spans recorded.';
  byId('reset').disabled = start === first && end === last;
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
    cell.append(swatch,test.name.slice(test.file.length).trim() || test.name,file);
    for (const value of [test.worker, seconds(test.startMs), span(test), test.outcome]) row.insertCell().textContent = value;
    row.lastChild.className = test.outcome;
  }
  byId('count').textContent = visible.length ? `${offset+1}–${Math.min(offset+pageSize,visible.length)} of ${visible.length} tests` : 'No matching tests';
  byId('back').disabled = page === 0;
  byId('next').disabled = offset+pageSize >= visible.length;
}
for (const canvas of document.querySelectorAll('canvas:not(#axis)')) {
  const lane = lanes.get(canvas);
  canvas.onpointerdown = event => {
    if (event.offsetX < margin) return;
    canvas.setPointerCapture(event.pointerId);
    drag = timeAt(event);
  };
  canvas.onpointercancel = () => drag = null;
  canvas.onpointerup = event => {
    const time = timeAt(event);
    if (drag !== null && Math.abs(position(time)-position(drag)) > 6 && Math.abs(time-drag) >= 1) {
      start = Math.min(time,drag); end = Math.max(time,drag); draw();
    }
    drag = null;
  };
  canvas.onpointermove = event => {
    const time = timeAt(event);
    const detail = byId('detail');
    if (drag !== null) {
      detail.textContent = `Zoom: ${seconds(Math.min(drag,time))} – ${seconds(Math.max(drag,time))}`;
    } else if (lane) {
      const test = lane.entries.find(entry => entry.startMs <= time && time <= Math.max(entry.endMs,entry.startMs+(end-start)/width));
      detail.textContent = test ? caption(test) : `Worker ${lane.id} · ${seconds(time)} · No recorded test`;
    } else if (windowSamples.length) {
      const nearest = windowSamples.reduce((best,sample) => Math.abs(sample.tMs-time)<Math.abs(best.tMs-time) ? sample : best);
      detail.textContent = `Sample at ${seconds(nearest.tMs)} · ${nearest.cpu.toFixed(2)} CPU cores · ${nearest.rss.toFixed(1)} MiB RSS`;
    } else {
      detail.textContent = 'No resource samples in this interval. Workers are sampled every 250 ms.';
    }
  };
}
byId('back').onclick = () => { page--; renderTable(); };
byId('next').onclick = () => { page++; renderTable(); };
byId('search').oninput = draw;
byId('outcome').onchange = draw;
byId('reset').onclick = () => { start = first; end = last; draw(); };
window.onresize = draw;
draw();
</script></body></html>''';
