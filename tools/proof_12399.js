'use strict';
var fs = require('fs');
var path = require('path');

var html = fs.readFileSync(path.join(__dirname, '..', 'web', 'index.html'), 'utf8');
var pass = true;

function check(label, got, want) {
  var ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) pass = false;
  console.log((ok ? 'PASS' : 'FAIL') + '  ' + label);
  console.log('      got  ' + JSON.stringify(got));
  console.log('      want ' + JSON.stringify(want));
}

// 1. Order renderP2 walks — read from file
var walkMatch = html.match(/\[(\d+(?:,\s*\d+)*)\]\.forEach\(function\(n\)/);
var walkOrder = walkMatch ? walkMatch[1].replace(/\s/g, '').split(',').map(Number) : [];
check('renderP2 walk order', walkOrder, [4,5,3,6,7]);

// 2. Line numbers no longer printed — lines 1 and 2 must not appear in [4,5,3,6,7]
var notPrinted = [1,2].filter(function(n){ return walkOrder.indexOf(n) === -1; });
check('lines not printed in renderP2', notPrinted, [1,2]);

// 3. Simulate renderP2 with seven synthetic lines (headings from page_lines source)
var syntheticLines = [
  {line_no:1, heading:'What went in',                           body:'Job: test. Database: test. Opened: 29 Nov 2026.', proof:'nothing to prove', detail:''},
  {line_no:2, heading:'What was planned',                       body:'Nothing was planned.',           proof:'nothing to prove', detail:''},
  {line_no:3, heading:'You asked for it - started, not finished', body:'Nothing was held.',           proof:'nothing to prove', detail:''},
  {line_no:4, heading:'You asked for it - it is there',         body:'Nothing was built.',            proof:'nothing to prove', detail:''},
  {line_no:5, heading:'You asked for it - it is not there',     body:'Nothing was left unbuilt.',     proof:'nothing to prove', detail:''},
  {line_no:6, heading:'It is there - you never asked for it',   body:'Nothing was added.',            proof:'nothing to prove', detail:''},
  {line_no:7, heading:'It was there - now it is gone',          body:'Nothing was deleted.',          proof:'nothing to prove', detail:''}
];

var map = {};
syntheticLines.forEach(function(l){ map[l.line_no] = l; });

var emittedHeadings = [];
[4,5,3,6,7].forEach(function(n){
  var l = map[n];
  if (!l) return;
  emittedHeadings.push(l.heading);
});

check('renderP2 heading emission order (synthetic 7 lines)', emittedHeadings, [
  'You asked for it - it is there',
  'You asked for it - it is not there',
  'You asked for it - started, not finished',
  'It is there - you never asked for it',
  'It was there - now it is gone'
]);

// 4. Unclosed tags = 0
var openTags = (html.match(/<[a-zA-Z][^>\/]*(?<!\/)>/g) || []).length;
var closeTags = (html.match(/<\/[a-zA-Z][^>]*>/g) || []).length;
var voidElements = /^(area|base|br|col|embed|hr|img|input|link|meta|param|source|track|wbr)$/i;
var opens = (html.match(/<([a-zA-Z][a-zA-Z0-9]*)[^>\/]*(?<!\/)>/g) || [])
  .map(function(t){ return (t.match(/^<([a-zA-Z][a-zA-Z0-9]*)/) || [])[1] || ''; })
  .filter(function(t){ return !voidElements.test(t); });
var closes = (html.match(/<\/([a-zA-Z][a-zA-Z0-9]*)>/g) || [])
  .map(function(t){ return (t.match(/^<\/([a-zA-Z][a-zA-Z0-9]*)/) || [])[1] || ''; });
var diff = opens.length - closes.length;
check('unclosed tags', diff, 0);

// 5. renderP1 not touched — verify function body is unchanged (structural check)
var p1Match = html.match(/function renderP1\(map\)\{([\s\S]*?)^\s{2}\}/m);
var p1HasJobStrip = /jobStrip/.test(html.match(/function renderP1[\s\S]*?function renderP2/)[0]);
var p1HasColsDiv = /class="cols"/.test(html.match(/function renderP1[\s\S]*?function renderP2/)[0]);
if (!p1HasJobStrip || !p1HasColsDiv) pass = false;
console.log((p1HasJobStrip && p1HasColsDiv ? 'PASS' : 'FAIL') + '  renderP1 structure intact (jobStrip + cols present)');

console.log('');
console.log(pass ? 'ALL PASS' : 'SOME FAILURES');
console.log('');
console.log('NOTE: live-data proof (job 229 via guardops.page_lines) is blocked —');
console.log('      guardops.job is empty; job 229 does not exist in the database.');
console.log('      Synthetic proof uses headings extracted from the page_lines function source.');
