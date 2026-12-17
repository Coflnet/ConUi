// Synthetic accounts on the in-memory Kestrel test host only.
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || '@playwright/test');
const assert = require('node:assert/strict');
const base = new URL(process.argv[2]);
assert.equal(base.hostname, '127.0.0.1');
const pageErrors = [];
const paste = 'Paste pairing code or invitation link';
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
  await page.getByText('Scan QR code', {exact: true}).waitFor();
  assert.deepEqual(parts, []);
  return {page, parts};
}

async function enter(page, code) {
  await page.getByText(paste, {exact: true}).click();
  await page.locator('textarea').fill(code);
  await button(page, 'Save').click();
}

// Feed the displayed code to the real web decoder, including a permission
// denial first. All frames stay in the synthetic browser contexts.
async function scan(page, sender) {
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
  await page.getByText('Scan QR code', {exact: true}).click();
  await page.getByText(/Camera unavailable/).waitFor();
  await button(page, 'Retry').click();
}

async function run(browser) {
  const guest = await browser.newContext({locale: 'en-GB', viewport: {width: 940, height: 840}});
  const {page, parts} = await openSharing(guest);
  for (const action of ['Scan QR code', paste]) {
    await page.getByText(action, {exact: true}).click();
    await page.getByText('Account required', {exact: true}).waitFor();
    await button(page, 'Cancel').click();
  }
  assert.deepEqual(parts, []);
  await guest.close();
  console.log('PASS sign-in precedes scanning or pasting a code');

  const a = await device(browser, 'owner');
  await a.page.getByText('Add my own device', {exact: false}).first().click();
  await button(a.page, 'Copy pairing code').click();
  const code = await a.page.evaluate(() => navigator.clipboard.readText());
  assert.match(code, /^con-pair:1:[a-f0-9-]{36}:[A-Za-z0-9_-]{43}$/);
  const other = await device(browser, 'other');
  const [denied] = await Promise.all([
    other.page.waitForResponse(r => r.url().endsWith('/claim')),
    scan(other.page, a.page),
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
  // Fail the write before it reaches the server. No automatic invitation replay.
  let attempts = 0;
  await a.page.route('**/api/sharing/invites', route => {
    attempts++;
    assert.equal(route.request().postDataJSON().expectedEmail, 'private-recipient@example.test');
    return route.fulfill({status: 503, body: 'private-response'});
  });
  await a.page.getByText(/^Share with someone else/).first().click();
  const email = a.page.getByRole('textbox').first();
  await email.click();
  await email.fill('private-recipient@example.test');
  await button(a.page, 'Invite someone').click();
  await button(a.page, 'Contact technical support').click();
  await a.page.evaluate(() => { window.open = url => { window.testDraft = url; return null; }; });
  await button(a.page, 'Open email draft').click();
  const draft = new URL(await a.page.evaluate(() => window.testDraft));
  assert.equal(draft.protocol, 'mailto:');
  assert.equal(draft.pathname, 'support@coflnet.com');
  assert.match(draft.searchParams.get('body'), /Invite someone[\s\S]*share_http_503/);
  assert.doesNotMatch(decodeURIComponent(draft.href), /private-|example\.test|con-pair:|\/invite\//);
  await button(a.page, 'Close').click();
  await a.page.unroute('**/api/sharing/invites');
  await button(a.page, 'Retry').last().click();
  await email.click();
  await a.page.waitForFunction(() => document.activeElement?.value === 'private-recipient@example.test');
  assert.equal(attempts, 1);
  await email.fill('');
  console.log('PASS failed invitation preserved the recipient, sanitized mailto draft and no automatic resend');
  await button(a.page, 'Invite someone').click();
  await button(a.page, 'Copy link').click();
  const link = await a.page.evaluate(() => navigator.clipboard.readText());
  await button(b.page, 'Close').click();
  await enter(b.page, link);
  await b.page.locator('flt-semantics-host').getByText(/This is your own invitation/).waitFor();
  await button(other.page, 'Close').click();
  await scan(other.page, a.page);
  await button(other.page, 'Request access').click();
  await other.page.getByText('Access requested. The sender needs to approve it.', {exact: true}).waitFor();
  console.log('PASS same-account warning and cross-account invitation request');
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
