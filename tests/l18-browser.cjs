'use strict';
// macOS-only, isolated local loopback. Reuses the web bundle shipped in the signed L18 app.
// The proxy models TCP and UDP port translation. It never contacts the actual router.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const net = require('node:net');
const dgram = require('node:dgram');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { setTimeout: delay } = require('node:timers/promises');
const { chromium } = require('playwright-core');
const project = path.resolve(__dirname, '..', 'macos');
const web = process.env.L18_E2E_WEB || path.join(project, '.build/TailRemote L18.app/Contents/Resources/Web');
const out = process.env.L18_BUILD || path.join(project, '.build/l18-browser');
const loop = '127.0.0.1';
const mapped = '10.42.0.5';
const listen = async server => {
  server.listen(0, loop);
  await once(server, 'listening');
  return server.address().port;
};

async function main() {
  assert(fs.existsSync(path.join(web, 'index.html')), 'Build the macOS L18 app before running the browser test');
  fs.mkdirSync(out, { recursive: true });
  const dir = fs.mkdtempSync(path.join(out, 'rtc-test-'));
  const udp = dgram.createSocket('udp4');
  const tcp = http.createServer();
  const probe = net.createServer();
  let child, childClosed, browser, closed = false, failed, ready = false, viewer;
  let uploads = 0, downloads = 0, offers = 0, auth = 0, links = 0;
  const log = path.join(out, 'browser-swift.log');
  const routes = [];
  try {
    const outer = await listen(tcp);
    const inner = await listen(probe);
    await new Promise(resolve => probe.close(resolve));
    assert.notEqual(outer, inner);
    udp.bind(outer, loop);
    await once(udp, 'listening');
    const origin = 'http://viewer.l18.test:' + outer;
    const authority = mapped + ':' + outer;
    udp.on('message', (bytes, peer) => {
      if (peer.address !== loop) return;
      if (peer.port === inner) {
        if (viewer) { downloads++; udp.send(bytes, viewer, loop); }
      } else {
        uploads++;
        viewer = peer.port;
        udp.send(bytes, inner, loop);
      }
    });
    tcp.on('request', (req, res) => {
      const headers = {...req.headers, host: authority, connection: 'close'};
      if (headers.origin === origin) headers.origin = 'http://' + authority;
      const next = http.request({host: loop, port: inner, method: req.method, path: req.url, headers}, response => {
        const chunks = [];
        response.on('data', buf => chunks.push(buf));
        response.on('end', () => {
          try {
            let body = Buffer.concat(chunks);
            const route = req.url.split('?')[0];
            const status = response.statusCode;
            routes.push([/^\/t\//i.test(route) ? '/t/…' : route, status]);
            if (route === '/api/auth' && status === 200) auth++;
            if (/^\/t\//i.test(route) && status === 302) {
              assert.equal(response.headers.location, '/');
              assert.equal(response.headers['referrer-policy'], 'no-referrer');
              links++;
            }
            if (route === '/api/offer' && status === 200) {
              const result = JSON.parse(body);
              assert(result.sdp.includes(' ' + mapped + ' ' + outer + ' typ host'), 'Incorrect mapped candidate');
              assert(result.sdp.includes('m=video ' + outer + ' UDP'), 'Incorrect mapped media port');
              // Chrome and the simulator must stay on lo0, including ICE. Keep the translated port.
              result.sdp = result.sdp.replaceAll(mapped, loop);
              body = Buffer.from(JSON.stringify(result));
              offers++;
            }
            const h = {...response.headers, 'content-length': body.length, connection: 'close'};
            delete h['transfer-encoding'];
            res.writeHead(status, h);
            res.end(body);
          } catch (e) {
            failed = e;
            res.writeHead(502).end();
          }
        });
      });
      next.on('error', e => { if (!closed) failed = e; res.writeHead(502).end(); });
      req.pipe(next);
    });

    const fd = fs.openSync(log, 'w', 0o600);
    child = spawn('/usr/bin/swift', ['test', '--filter', 'L18BrowserFixture'], {
      cwd: project, stdio: ['ignore', fd, fd],
      env: {...process.env, TAILREMOTE_SETTINGS_PATH: path.join(dir, 'settings.json'),
        CLANG_MODULE_CACHE_PATH: path.join(out, 'SwiftModuleCache'), L18_E2E_DIR: dir,
        L18_E2E_WEB: web, L18_E2E_IN: String(inner), L18_E2E_OUT: String(outer)},
    });
    fs.closeSync(fd);
    childClosed = once(child, 'close').then(([code]) => { closed = true; return code; });
    for (let i = 0; i < 1500 && !closed; i++) {
      if (fs.existsSync(path.join(dir, 'ready'))) { ready = true; break; }
      await delay(80);
    }
    assert(ready, 'Swift fixture not ready, see ' + log);
    browser = await chromium.launch({
      executablePath: process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      headless: true,
      args: ['--no-proxy-server', '--host-resolver-rules=MAP viewer.l18.test 127.0.0.1',
             '--disable-background-networking'],
    });
    for (const method of ['manual', 'copy', 'QR']) {
      const ctx = await browser.newContext({serviceWorkers: 'block'});
      await ctx.route('**/*', route => new URL(route.request().url()).origin === origin
        ? route.continue() : route.abort());
      const page = await ctx.newPage();
      const errors = [];
      page.on('pageerror', err => errors.push(err.message.slice(0, 120)));
      const initialOffers = offers;
      const entry = method === 'manual' ? '/' : (method === 'copy' ? '/t/7GM2J9' : '/T/7GM2J9');
      try {
        await page.goto(origin + entry, {timeout: 5000});
        assert([origin + '/', origin + '/display/fixture'].includes(page.url()), 'Expected a clean viewer URL');
        assert.equal(await page.evaluate(() => isSecureContext), false, 'Expected plain HTTP outside localhost');
        if (method === 'manual') {
          await page.locator('#authToken').pressSequentially('7GM2J9', {delay: 45, timeout: 5000});
        }
        await page.waitForFunction(() => {
          const v = document.querySelector('#screen');
          return v && v.videoWidth === 640 && v.videoHeight === 360 &&
            v.getVideoPlaybackQuality().totalVideoFrames >= 10 && v.readyState >= 2;
        }, null, {timeout: 9000});
        const pixels = await page.evaluate(() => {
          const video = document.querySelector('#screen');
          const canvas = document.createElement('canvas');
          canvas.width = video.videoWidth;
          canvas.height = video.videoHeight;
          const g = canvas.getContext('2d');
          g.drawImage(video, 0, 0);
          return [g.getImageData(80, 40, 1, 1).data[0], g.getImageData(560, 40, 1, 1).data[0]];
        });
        assert(pixels[0] < 65 && pixels[1] > 185, 'Wrong test pattern');
        assert(offers > initialOffers);
        assert.deepEqual(errors, []);
        console.log(method + ' login OK | plain HTTP non-secure context | H.264 640x360, >=10 frames | test pattern ' + pixels);
      } catch (e) {
        console.error('Fixture routes:', routes.slice(-14), 'UDP:', uploads, downloads, 'page errors:', errors);
        console.error('Browser status:', await page.locator('#connectionTitle').textContent({timeout: 300}).catch(() => 'unavailable'));
        throw failed || e;
      }
      await ctx.close();
    }
    assert.equal(auth, 1);
    assert.equal(links, 2);
    assert(uploads && downloads);
    if (failed) throw failed;
    console.log('TCP + UDP translation, different inner/outer ports | offers=' + offers +
                ' | UDP packets viewer-to-host=' + uploads + ' host-to-viewer=' + downloads);
  } finally {
    if (browser) await browser.close();
    fs.writeFileSync(path.join(dir, 'done'), '');
    if (child && !closed && !ready) child.kill();
    if (childClosed) await childClosed;
    if (probe.listening) probe.close();
    if (tcp.listening) tcp.close();
    try { udp.close(); } catch {}
    fs.rmSync(dir, {recursive: true, force: true});
  }
  const info = fs.readFileSync(log, 'utf8').match(/^L18 synthetic frames submitted=.*$/m);
  if (info) console.log(info[0]);
  assert.equal(await childClosed, 0, 'Swift fixture failed, see ' + log);
  assert(info && info[0].includes('video-ready=true input=true mouse=true'));
  console.log('PASS | local simulator only, no desktop capture or real router connection');
}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
