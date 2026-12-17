// Synthetic accounts on the in-memory Kestrel test host only.
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || '@playwright/test');
const assert = require('node:assert/strict');
const base = new URL(process.argv[2]);
assert.equal(base.hostname, '127.0.0.1');
const pageErrors = [];
const invite = 'Invite someone';
const accept = 'Accept invitation';
const button = (page, name) => page.getByRole('button', {name, exact: true});

async function device(browser, userId) {
  const context = await browser.newContext({
    locale: 'en-GB', viewport: {width: 940, height: 840}, permissions: ['clipboard-read', 'clipboard-write'],
  });
  const login = await context.request.post(new URL('/api/auth/dev', base).href,
    {data: {userId, email: userId + '@example.test'}});
  const {authToken} = await login.json();
  const me = await context.request.get(new URL('/api/auth/me', base).href,
    {headers: {Authorization: 'Bearer ' + authToken}});
  const {id, encryptionKeySalt} = await me.json();
  await context.addInitScript(values => {
    for (const [k,v] of Object.entries(values)) localStorage.setItem('flutter.' + k, JSON.stringify(v));
  }, {auth_token: authToken, user_id: id, encryption_salt: encryptionKeySalt});
  return openSharing(context);
}

async function openSharing(context) {
  await context.route('**/*', route => new URL(route.request().url()).origin === base.origin
    ? route.continue() : route.abort());
  const page = await context.newPage();
  page.setDefaultTimeout(20000);
  page.on('pageerror', e => pageErrors.push(e.message));
  const parts = [];
  page.on('request', r => {
    if (r.url().endsWith('.part.js')) parts.push(new URL(r.url()).pathname);
  });
  await page.goto(base.href, {waitUntil: 'domcontentloaded'});
  await page.locator('flt-semantics-placeholder').evaluate(el => el.click());
  await button(page, 'Settings').click();
  await page.getByText('Sharing & sync', {exact: true}).click();
  await button(page, accept).waitFor();
  assert.deepEqual(parts, []);
  return {page, parts};
}

async function deviceMenu(page, action) {
  const add = button(page, 'Add device');
  await add.or(button(page, action)).first().waitFor();
  if (await add.isVisible()) await add.click();
  await button(page, action).click();
}

async function startScan(page, pairing) {
  if (pairing) await deviceMenu(page, 'Scan QR code');
  else await button(page, accept).click();
}

async function enter(page, code) {
  const pairing = code.startsWith('con-pair:');
  await page.evaluate(() => {
    navigator.mediaDevices.getUserMedia = async () => { throw new DOMException('Denied', 'NotAllowedError'); };
  });
  await startScan(page, pairing);
  await page.getByText(/Camera unavailable/).waitFor();
  const field = page.getByRole('textbox').filter({visible: true}).first();
  await field.click();
  const active = page.locator('input:focus, textarea:focus').first();
  await active.waitFor({state: 'attached'});
  await page.evaluate(value => navigator.clipboard.writeText(value), code);
  await page.keyboard.press('Control+v');
  await active.evaluate((field, value) => {
    if (field.value !== value) throw Error('Paste did not reach the active field');
  }, code);
  await button(page, pairing ? 'Save' : 'Open invitation').click();
}

// Feed the displayed code to the real web decoder, including a permission
// denial first. All frames stay in the synthetic browser contexts.
async function scan(page, sender, pairing = false) {
  await sender.getByText(/Show QR code/).or(sender.getByLabel(/Show QR code/)).first().waitFor();
  const image = (await sender.screenshot()).toString('base64');
  await page.evaluate(async png => {
    const source = new Image();
    source.src = 'data:image/png;base64,' + png;
    await source.decode();
    let denied = true;
    navigator.mediaDevices.getUserMedia = async () => {
      if (denied) {
        denied = false;
        throw new DOMException('Denied', 'NotAllowedError');
      }
      const canvas = document.createElement('canvas');
      canvas.width = source.width;
      canvas.height = source.height;
      const stream = canvas.captureStream(5);
      window.testCamera = stream;
      const timer = setInterval(() => {
        if (!stream.active) return clearInterval(timer);
        canvas.getContext('2d').drawImage(source, 0, 0);
      }, 200);
      return stream;
    };
  }, image);
  await startScan(page, pairing);
  await page.getByText(/Camera unavailable/).waitFor();
  await button(page, 'Retry').click();
}

async function run(browser) {
  const guest = await browser.newContext({permissions: ['clipboard-read','clipboard-write'], locale: 'en-GB', viewport: {width: 940, height: 840}});
  const {page, parts} = await openSharing(guest);
  await button(page, invite).click();
  await page.getByText('Account required', {exact: true}).waitFor();
  await button(page, 'Cancel').click();
  assert.deepEqual(parts, []);
  await enter(page, base.origin + '/invite/59f3f9c4-e5ab-4206-8470-b85f078c22bd#' + 'A'.repeat(43));
  await page.getByText('Account required', {exact: true}).waitFor();
  await guest.close();
  console.log('PASS guest can scan or paste before sign-in and creating an invitation requires sign-in');

  const a = await device(browser, 'owner');
  await deviceMenu(a.page, 'Show pairing code');
  await button(a.page, 'Copy pairing code').click();
  const code = await a.page.evaluate(() => navigator.clipboard.readText());
  assert.match(code, /^con-pair:1:[a-f0-9-]{36}:[A-Za-z0-9_-]{43}$/);
  const other = await device(browser, 'other');
  const [denied] = await Promise.all([
    other.page.waitForResponse(r => r.url().endsWith('/claim')),
    scan(other.page, a.page, true),
  ]);
  assert.equal(denied.status(), 403);
  assert.equal(await other.page.evaluate(() => window.testCamera.active), false);
  await other.page.getByText(/These devices use different accounts/).waitFor();
  const b = await device(browser, 'owner');
  const sent = [];
  a.page.on('request', r => { if (r.url().endsWith('/send')) sent.push(r); });
  await enter(b.page, code);
  const number = /^\d{4} \d{4}$/;
  assert.equal(await a.page.getByText(number).innerText(), await b.page.getByText(number).innerText());
  assert.equal(sent.length, 0);
  await button(a.page, 'Numbers match – send key').click();
  await b.page.getByText(/Device added/).waitFor();
  assert.equal(sent.length, 1);
  await button(b.page, 'Sync now').click();
  await b.page.getByText('Sync complete', {exact: true}).first().waitFor();
  await enter(b.page, code);
  await b.page.getByText(/expired or was already used/).waitFor();
  console.log('PASS permission retry, scan, refusal, confirmation, sync and replay', a.parts, other.parts, b.parts);
  await button(a.page, 'Close').click();
  await a.page.getByRole('button', {name: /^Back/}).click();
  // The first tap creates one QR invitation. All sharing actions use its exact URL.
  let attempts = 0;
  a.page.on('request', r => { if (r.url().endsWith('/api/sharing/invites')) attempts++; });
  await button(a.page, invite).click();
  await button(a.page, 'Copy link').click();
  const link = await a.page.evaluate(() => navigator.clipboard.readText());
  assert.match(link, /\/invite\/[a-f0-9-]{36}#[A-Za-z0-9_-]{43}$/);
  await a.page.reload({waitUntil: 'domcontentloaded'});
  await a.page.locator('flt-semantics-placeholder').evaluate(el => el.click());
  await button(a.page, 'Copy link').click();
  assert.equal(await a.page.evaluate(() => navigator.clipboard.readText()), link);
  assert.equal(attempts, 1);
  console.log('PASS refresh reopens the existing invitation without creating another');
  await a.page.evaluate(() => {
    window.open = url => { window.testDraft = url; return null; };
    navigator.canShare = () => true;
    navigator.share = async data => { window.testLink = data.url; };
  });
  await button(a.page, 'Share link').click();
  await a.page.waitForFunction(() => window.testLink);
  assert.equal(await a.page.evaluate(() => window.testLink), link);
  const email = a.page.getByRole('textbox').first();
  await email.click();
  await email.fill('other@example.test');
  await a.page.route('**/api/sharing/invites/*/email', route =>
    route.fulfill({status: 503, body: 'private-response'}));
  await button(a.page, 'Open email draft').click();
  await button(a.page, 'Contact technical support').click();
  await button(a.page, 'Open email draft').click();
  const draft = new URL(await a.page.evaluate(() => window.testDraft));
  assert.equal(draft.protocol, 'mailto:');
  assert.equal(draft.pathname, 'support@coflnet.com');
  assert.match(draft.searchParams.get('body'), /share_email_unavailable/);
  assert.doesNotMatch(decodeURIComponent(draft.href), /private-|example\.test|con-pair:|\/invite\//);
  await button(a.page, 'Close').click();
  await a.page.unroute('**/api/sharing/invites/*/email');
  await button(a.page, 'Open email draft').click();
  await a.page.waitForFunction(() => window.testDraft.startsWith('mailto:other@'));
  const mail = new URL(await a.page.evaluate(() => window.testDraft));
  assert.equal(mail.pathname, 'other@example.test');
  assert.equal(mail.searchParams.get('body'), link);
  assert.equal(attempts, 1);
  console.log('PASS one invitation for QR, native share, copy and email with retry and sanitized support');
  const direct = await other.page.context().newPage();
  await direct.goto(link, {waitUntil: 'domcontentloaded'});
  await direct.locator('flt-semantics-placeholder').evaluate(el => el.click());
  await button(direct, 'Request access').waitFor();
  assert.equal(new URL(direct.url()).pathname, '/');
  assert.equal(new URL(direct.url()).hash, '');
  await direct.close();
  console.log('PASS opening the full invitation URL reaches the same account preview');
  await button(b.page, 'Close').click();
  await b.page.getByRole('button', {name: /^Back/}).click();
  await enter(b.page, link);
  await b.page.locator('flt-semantics-host').getByText(/This is your own invitation/).waitFor();
  await button(other.page, 'Close').click();
  await other.page.getByRole('button', {name: /^Back/}).click();
  await scan(other.page, a.page);
  await button(other.page, 'Request access').click();
  await other.page.getByText('Access requested. The sender needs to approve it.', {exact: true}).waitFor();
  console.log('PASS cross-account invitation request');
  await button(a.page, 'Add device').click();
  await button(a.page, 'Copy pairing code').waitFor();
  await scan(b.page, a.page, true);
  assert.equal(await a.page.getByText(number).innerText(), await b.page.getByText(number).innerText());
  assert.equal(sent.length, 1);
  await button(a.page, 'Numbers match – send key').click();
  await b.page.getByText(/Device added/).waitFor();
  assert.equal(sent.length, 2);
  console.log('PASS same-account invitation switches to device pairing on both ends with explicit confirmation');
}

(async () => {
  const browser = await chromium.launch({executablePath: process.env.PLAYWRIGHT_CHROMIUM || '/usr/bin/chromium'});
  try {
    await run(browser);
    assert.deepEqual(pageErrors, []);
  } finally {
    await browser.close();
  }
})().catch(e => { console.error(e); process.exitCode = 1; });
