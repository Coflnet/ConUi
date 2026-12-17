// Run against a locally served release web build. All provider and API requests are synthetic.
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || '@playwright/test');
const assert = require('node:assert/strict');
const {createHash} = require('node:crypto');

const app = new URL(process.env.AUTH_TEST_BASE || 'http://127.0.0.1:4372');
assert.ok(['127.0.0.1', 'localhost', '[::1]'].includes(app.hostname));
const issuer = 'https://identity.invalid/realms/con';
const oidc = issuer + '/protocol/openid-connect/';
const account = {id: 'synthetic-user', encryptionKeySalt: 'synthetic-salt'};
const token = 'synthetic.' + Buffer.from(JSON.stringify({sub: account.id})).toString('base64url') + '.signature';

async function testLocaleSwitch(browser, beforeExchange) {
  const context = await browser.newContext({locale: 'en-GB', serviceWorkers: 'block'});
  try {
    let authorize;
    let tokenPosts = 0;
    let signInPosts = 0;
    let callbackDocuments = 0;
    let release;
    const hold = new Promise(resolve => { release = resolve; });

    await context.route('**/*', async route => {
      const request = route.request();
      const url = new URL(request.url());
      if (url.href.startsWith(oidc + 'auth?')) {
        authorize = url.searchParams;
        const callback = new URL(authorize.get('redirect_uri'));
        assert.equal(callback.href, app.href);
        callback.search = new URLSearchParams({
          code: 'synthetic-code', state: authorize.get('state'), iss: issuer,
        });
        return route.fulfill({contentType: 'text/html',
          body: `<a href="${callback.href.replaceAll('&', '&amp;')}">Finish synthetic sign-in</a>`});
      }
      if (url.href === oidc + 'token') {
        tokenPosts++;
        if (!beforeExchange) await hold;
        const fields = new URLSearchParams(request.postData());
        assert.equal(fields.get('code'), 'synthetic-code');
        assert.equal(fields.get('redirect_uri'), app.href);
        assert.equal(authorize.get('code_challenge_method'), 'S256');
        assert.equal(createHash('sha256').update(fields.get('code_verifier')).digest('base64url'),
          authorize.get('code_challenge'));
        return route.fulfill({headers: {'access-control-allow-origin': app.origin},
          json: {access_token: 'synthetic-access-token'}});
      }
      if (url.origin !== app.origin) return route.abort();
      if (url.pathname === '/api/auth/config') {
        return route.fulfill({json: {enabled: true, issuer, clientId: 'con-app'}});
      }
      if (url.pathname === '/api/auth/oidc') {
        signInPosts++;
        assert.deepEqual(request.postDataJSON(), {accessToken: 'synthetic-access-token'});
        return route.fulfill({json: {authToken: token}});
      }
      if (url.pathname === '/api/auth/me') {
        assert.equal(request.headers().authorization, 'Bearer ' + token);
        return route.fulfill({json: account});
      }
      if (url.pathname.startsWith('/api/')) return route.fulfill({status: 404});
      if (url.pathname === '/' && authorize && request.isNavigationRequest()) callbackDocuments++;
      if (beforeExchange && callbackDocuments && /^\/main\.dart(\.[^.]+)?\.js$/.test(url.pathname)) await hold;
      return route.continue();
    });

    const page = await context.newPage();
    await page.goto(app.href);
    await page.locator('flt-semantics-placeholder').evaluate(el => el.click());
    await page.getByRole('button', {name: 'Settings', exact: true}).click();
    const signIn = page.getByRole('button', {name: /^Sign in with your account/});
    for (let step = 0; step < 8 && !await signIn.isVisible(); step++) {
      await page.mouse.move(600, 400);
      await page.mouse.wheel(0, 600);
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    }
    await signIn.click();
    await page.getByRole('button', {name: 'Sign in with email', exact: true}).click();
    const provider = page.getByRole('link', {name: 'Finish synthetic sign-in'});
    await provider.waitFor();
    assert.equal(authorize.get('ui_locales'), 'en');

    // Keep startup visible either before Dart reads the callback or while its token POST is pending.
    const exchangeStarted = !beforeExchange && page.waitForRequest(oidc + 'token');
    await provider.evaluate(el => el.click());
    const overlay = page.locator('#startup');
    const german = overlay.getByRole('link', {name: 'Deutsch'});
    await german.waitFor();
    if (exchangeStarted) await exchangeStarted;
    const before = new URL(page.url());
    assert.equal(before.searchParams.has('code'), beforeExchange);
    await page.evaluate(() => { window.callbackDocument = true; });
    await german.click();
    assert.equal(await page.evaluate(() => window.callbackDocument), true,
      'Switching language reloaded the callback document');
    assert.equal(await overlay.getByRole('heading').innerText(), 'Geschichten bleiben.\nMenschen verbinden.');
    assert.equal(await german.getAttribute('aria-current'), 'true');
    const after = new URL(page.url());
    assert.equal(after.searchParams.get('lang'), 'de');
    after.searchParams.delete('lang');
    assert.equal(after.href, before.href, 'Language switch changed callback parameters');
    release();

    await overlay.waitFor({state: 'detached'});
    await page.locator('flt-semantics-placeholder').evaluate(el => el.click());
    await page.getByRole('button', {name: 'Einstellungen', exact: true}).waitFor();
    const saved = await page.evaluate(() => ({
      user: JSON.parse(localStorage.getItem('flutter.user_id')),
      language: JSON.parse(localStorage.getItem('flutter.settings_app_language')),
      pending: sessionStorage.getItem('con.oidc'),
    }));
    assert.deepEqual(saved, {user: account.id, language: 'de', pending: null});
    assert.equal(callbackDocuments, 1);
    assert.equal(tokenPosts, 1);
    assert.equal(signInPosts, 1);
    assert.equal(new URL(page.url()).search, '?lang=de');
  } finally {
    await context.close();
  }
}

(async () => {
  const browser = await chromium.launch({executablePath: process.env.PLAYWRIGHT_CHROMIUM || '/usr/bin/chromium',
    headless: true, args: ['--no-sandbox']});
  try {
    for (const beforeExchange of [true, false]) {
      await testLocaleSwitch(browser, beforeExchange);
      console.log(`Sign-in completed after changing language ${beforeExchange ? 'before' : 'during'} token exchange.`);
    }
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
