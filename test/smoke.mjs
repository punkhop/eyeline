// Eyeline smoke test — drives the running Eyeline app the way the Chrome add-on does, with fake video,
// and checks it never crashes and does the right thing. Run before every change:
//   node test/smoke.mjs
// Run it outside a call: while a real Meet tab is sending video, Eyeline (rightly) ignores the test.
import { execSync } from 'node:child_process';
import { readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';

const URL = 'ws://127.0.0.1:47231', MEET = { headers: { Origin: 'https://meet.google.com' } };
const LOG = `${homedir()}/Library/Logs/Eyeline.log`;
const sleep = ms => new Promise(r => setTimeout(r, ms));
const pid = () => execSync('pgrep -x Eyeline || true').toString().trim();
const rssMB = () => Number(execSync(`ps -o rss= -p ${pid()}`).toString()) / 1024;
let logStart = statSync(LOG).size, failures = 0;
const logSince = () => readFileSync(LOG).subarray(logStart).toString();
const mark = () => { logStart = statSync(LOG).size; };
function check(ok, what) { console.log(`${ok ? '✓' : '✗'} ${what}`); if (!ok) failures++; }

// A frame as the add-on sends it: 32-byte header ("EYL1", width, height, layout, color matrix, full range),
// then the pixel planes. Layouts: 0 = I420, 1 = NV12, 2 = BGRA.
function frame(w, h, format, shade = 128) {
  const cw = (w + 1) >> 1, ch = (h + 1) >> 1;
  const size = format === 2 ? w * h * 4 : w * h + cw * ch * 2;
  const buf = Buffer.alloc(32 + size, shade);
  buf.writeUInt32BE(0x45594c31, 0); buf.writeUInt32BE(w, 4); buf.writeUInt32BE(h, 8);
  buf.writeUInt32BE(format, 12); buf.writeUInt32BE(1, 16); buf.writeUInt32BE(0, 20);
  return buf;
}
function open(opts = MEET) {
  return new Promise(resolve => {
    const ws = new WebSocket(URL, opts);
    ws.onopen = () => resolve(ws);
    ws.onerror = () => resolve(null);
  });
}
async function stream(ws, make, ms, fps = 30) {
  const end = Date.now() + ms;
  while (Date.now() < end) { ws.send(make()); await sleep(1000 / fps); }
}

const startPid = pid();
if (!startPid) { console.log('✗ Eyeline is not running'); process.exit(1); }
const startRss = rssMB();

check(await open({ headers: { Origin: 'https://evil.example' } }) === null, 'a site other than Meet is turned away');

mark();
const a = await open();
check(!!a, 'Meet can connect');
await stream(a, () => frame(640, 360, 0), 1500);
check(/showing Google Meet from the add-on, 640x360/.test(logSince()), 'I420 video appears in Eyeline');

for (const junk of [Buffer.alloc(10), Buffer.alloc(64, 7), frame(640, 360, 0).subarray(0, 5000),
                    (() => { const f = frame(16, 16, 1); f.writeUInt32BE(100000, 4); return f; })(),
                    (() => { const f = frame(16, 16, 9); return f; })()]) a.send(junk);
a.send('hello');
await stream(a, () => frame(1280, 720, 1), 800);
await stream(a, () => frame(641, 361, 0), 500);
await stream(a, () => frame(320, 240, 2), 500);
check(pid() === startPid, 'garbage, truncated frames, odd sizes, NV12 and BGRA: no crash');

mark();
const b = await open();
await stream(b, () => frame(480, 270, 0), 800);
check(!/showing tab/.test(logSince()), 'a second Meet tab is ignored while the first is showing');
await sleep(2500);
mark();
await stream(b, () => frame(480, 270, 0), 800);
check(/showing tab/.test(logSince()), 'the second tab takes over once the first goes quiet');

mark();
a.close();
await sleep(3000);
check(/add-on stopped: frames stopped/.test(logSince()), 'Eyeline hides when the video stops');

mark();
await stream(b, () => frame(480, 270, 0), 800);
for (let i = 0; i < 4; i++) { b.send('idle'); await sleep(1000); }
check(/add-on stopped: no video/.test(logSince()), 'Eyeline hides when the other person turns their camera off');
b.close();

await sleep(500);
check(pid() === startPid, 'Eyeline is still running, same process');
const grew = rssMB() - startRss;
check(grew < 100, `memory stayed in check (${grew.toFixed(0)} MB growth, now ${rssMB().toFixed(0)} MB)`);
console.log(failures ? `\n${failures} failed` : '\nall good');
process.exit(failures ? 1 : 0);
