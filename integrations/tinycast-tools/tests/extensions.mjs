import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import vm from 'node:vm';
import { pathToFileURL, fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = process.env.TINYCAST_SOURCE || '/tmp/tinycast-translation-reference';
const { createHarness, bootConfig } = await import(pathToFileURL(path.join(source, 'Scripts/raycast-runtime/test.mjs')));
const context = vm.createContext({ Buffer });
vm.runInContext(fs.readFileSync(path.join(root, 'extensions/local-toolkit/transform.cjs'), 'utf8'), context);
const transform = (op, text) => context.transformText(op, text);
const unicode = '中文 / Hello 🌏\n第二行';
assert.equal(transform('base64-decode', transform('base64-encode', unicode)), unicode);
assert.equal(transform('url-decode', transform('url-encode', unicode + '+?&=')), unicode + '+?&=');
assert.throws(() => transform('base64-decode', '%%%'), /Base64/);
assert.throws(() => transform('base64-decode', '/w=='), /UTF-8/);
assert.throws(() => transform('json-pretty', '{broken'), /JSON|property|Expected/);
assert.equal(transform('json-minify', '{ "代码": "$(touch nope)", "n": 1 }'), '{"代码":"$(touch nope)","n":1}');
assert.equal(transform('dedupe-lines', '甲\r\n乙\r\n甲'), '甲\n乙');
assert.equal(transform('trim-lines', '  甲  \n 乙 '), '甲\n乙');
assert.match(transform('count', '中文 hello world'), /中文汉字：2/);

function nodes(node) {
  if (!node) return [];
  const slots = Object.values(node.props || {}).filter(v => v && typeof v === 'object' && v.type);
  return [node, ...[...(node.children || []), ...slots].flatMap(nodes)];
}
function latest(harness, type, id) {
  return nodes(harness.state.trees.at(-1)).find(n => n.type === type && (!id || n.props.id === id || n.props.title === id));
}
async function until(predicate, timeout = 1000) {
  const end = Date.now() + timeout;
  while (!predicate() && Date.now() < end) await new Promise(r => setTimeout(r, 20));
  assert.ok(predicate(), 'expected runtime state did not appear');
}
function mount(extension, command, stubs = {}, launchContext = {}, assetsPath) {
  const harness = createHarness({ stubs });
  const dir = path.join(root, 'dist', extension);
  const file = path.join(dir, command + '.js');
  harness.boot(bootConfig({ environment: { ...bootConfig().environment,
    extensionName: extension, commandName: command, assetsPath: assetsPath || path.join(dir, 'assets'),
    supportPath: path.join(os.homedir(), 'Library/Application Support/com.tinycast.app/extension-support', extension)
  } }));
  harness.start('test', fs.readFileSync(file, 'utf8'), file, dir, 'view', { launchProps: { launchContext } });
  return harness;
}

const assets = fs.mkdtempSync(path.join(os.tmpdir(), 'tinycast-ux-tests-'));
const log = path.join(assets, 'requests.jsonl');
fs.writeFileSync(path.join(assets, 'TinycastTools'), `#!${process.execPath}
const fs = require('fs');
const request = JSON.parse(fs.readFileSync(0, 'utf8'));
fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify(request) + '\\n');
setTimeout(() => {
 const output = request.text === 'failure' ? {ok:false,error:'Test failure'} :
  {ok:true,text:request.engine+':'+request.text,target:request.target};
 process.stdout.write(JSON.stringify(output));
 process.exit(output.ok ? 0 : 1);
}, request.text === 'slow' ? 1600 : 20);
`);
fs.chmodSync(path.join(assets, 'TinycastTools'), 0o755);
const calls = () => fs.existsSync(log) ? fs.readFileSync(log,'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [];
function change(h, id, value) { h.dispatch('test', latest(h, 'Form.' + (id === 'engine' || id === 'target' || id === 'operation' ? 'Dropdown' : 'TextArea'), id).props.onTinycastChange.$fn, [value]); }
const pause = ms => new Promise(r => setTimeout(r, ms));

const translation = mount('tinycast-dual-translate', 'translate', {
  'system.selectedText': () => 'Welcome to Tinycast.',
  'clipboard.readText': () => 'Do not read old clipboard text.'
}, {}, assets);
await until(() => latest(translation, 'Form')?.props.isLoading === false);
assert.equal(latest(translation, 'Form.TextArea', 'source').props.value, 'Welcome to Tinycast.');
assert.equal(latest(translation, 'Form.Dropdown', 'engine').children.length, 2);
assert.equal(latest(translation, 'Form.Dropdown', 'target'), undefined, 'language settings stay hidden');
assert.ok(!translation.state.hostCalls.includes('clipboard.readText'));
await until(() => latest(translation, 'Form.TextArea', 'translation')?.props.value, 3000);
assert.equal(latest(translation, 'Form.TextArea', 'translation').props.value, 'ds:Welcome to Tinycast.');
change(translation, 'source', 'one'); await pause(100);
change(translation, 'source', 'two'); await pause(100);
change(translation, 'source', 'three');
await until(() => latest(translation, 'Form.TextArea', 'translation')?.props.value === 'ds:three', 3000);
assert.ok(!calls().some(c=>c.text==='one'||c.text==='two'), 'typing is debounced');
change(translation, 'source', 'slow');
await until(() => calls().some(c=>c.text==='slow'), 3000);
change(translation, 'source', 'latest');
await until(() => latest(translation, 'Form.TextArea', 'translation')?.props.value === 'ds:latest', 3000);
await pause(1700);
assert.equal(latest(translation, 'Form.TextArea', 'translation').props.value, 'ds:latest', 'a cancelled response cannot replace new text');
change(translation, 'engine', 'apple');
await until(() => latest(translation, 'Form.TextArea', 'translation')?.props.value === 'apple:latest', 3000);
const count = calls().length;
change(translation, 'engine', 'ds');
await until(() => latest(translation, 'Form.TextArea', 'translation')?.props.value === 'ds:latest');
assert.equal(calls().length, count, 'switching back uses the panel cache');
change(translation, 'source', 'failure');
await until(() => latest(translation, 'Form.Description')?.props.text === 'Test failure', 3000);
assert.equal(latest(translation, 'Form.TextArea', 'translation').props.value, '');
translation.dispatch('test', latest(translation, 'Action', '立即翻译 / 重试').props.onAction.$fn);
await until(() => calls().filter(c=>c.text==='failure').length === 2);
assert.deepEqual(translation.state.failures, []);
translation.stop('test');

const empty = mount('tinycast-dual-translate', 'translate', {
 'system.selectedText': () => null, 'clipboard.readText': () => 'Private old clipboard'
}, {}, assets);
await until(() => latest(empty, 'Form')?.props.isLoading === false);
assert.equal(latest(empty, 'Form.TextArea', 'source').props.value, '');
await pause(700);
assert.ok(!empty.state.hostCalls.includes('clipboard.readText'), 'empty launch does not read the clipboard');
empty.stop('test');

const ocrContext = mount('tinycast-dual-translate', 'translate', {}, { text: 'OCR 测试文字' }, assets);
await until(() => latest(ocrContext, 'Form.TextArea', 'translation')?.props.value === 'ds:OCR 测试文字', 3000);
ocrContext.stop('test');

const toolkit = mount('tinycast-local-toolkit', 'text-tools', { 'system.selectedText': () => '{"a":1}' });
await until(() => latest(toolkit, 'Form.TextArea', 'result')?.props.value);
assert.equal(latest(toolkit, 'Form.TextArea', 'result').props.value, '{\n  "a": 1\n}');
change(toolkit, 'operation', 'base64-encode');
await until(() => latest(toolkit, 'Form.TextArea', 'result')?.props.value === 'eyJhIjoxfQ==');
assert.ok(!toolkit.state.hostCalls.some(x => x.startsWith('fetch.') || x.startsWith('proc.')));
assert.deepEqual(toolkit.state.failures, []);
toolkit.stop('test');
fs.rmSync(assets,{recursive:true,force:true});
console.log('PASS: automatic translation, debounce, cancellation, stale-response protection, cache, engine switching, error recovery, clipboard privacy, OCR handoff and automatic local text tools.');
