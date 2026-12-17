// Run against a locally served release web build.
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || '@playwright/test');
const assert = require('node:assert/strict');

const app = new URL(process.argv[2] || 'http://127.0.0.1:4372');
assert.ok(['127.0.0.1', 'localhost', '[::1]'].includes(app.hostname));
app.searchParams.set('lang', 'de');

const button = (page, name) => page.getByRole('button', {name, exact: true});
const heading = (page, name) => page.getByRole('heading', {name, exact: true});

async function enableSemantics(page) {
  await page.locator('flt-semantics-placeholder').evaluate(el => el.click());
}

async function reload(page) {
  await page.reload({waitUntil: 'domcontentloaded'});
  await enableSemantics(page);
  assert.equal(new URL(page.url()).searchParams.get('lang'), 'de');
}

async function run(browser) {
  const context = await browser.newContext({
    locale: 'en-GB', viewport: {width: 390, height: 844}, serviceWorkers: 'block',
  });
  try {
    await context.route('**/*', route =>
      new URL(route.request().url()).origin === app.origin ? route.continue() : route.abort());
    const page = await context.newPage();
    page.setDefaultTimeout(12000);
    await page.goto(app.href, {waitUntil: 'domcontentloaded'});
    await enableSemantics(page);
    await heading(page, 'Karte').waitFor();

    await page.getByRole('tab', {name: 'Geschichten', exact: true}).click();
    await heading(page, 'Geschichten').waitFor();
    await button(page, 'Vorheriges Jahr').click();
    const previousYear = String(new Date().getFullYear() - 1);
    const year = page.getByRole('button', {name: new RegExp(previousYear + ' · Jahre')});
    await year.waitFor();
    await reload(page);
    await heading(page, 'Geschichten').waitFor();
    await year.waitFor();

    await button(page, 'Einstellungen').click();
    await page.getByText('Teilen & synchronisieren', {exact: true}).click();
    await button(page, 'Einladung annehmen').waitFor();
    await reload(page);
    await button(page, 'Einladung annehmen').waitFor();

    await button(page, 'Gerät hinzufügen').click();
    await button(page, 'Kopplungscode anzeigen').waitFor();
    await reload(page);
    await button(page, 'QR-Code scannen').waitFor();
    await page.getByRole('button', {name: /^Zurück/}).click();
    await button(page, 'Einladung annehmen').waitFor();
    await page.getByRole('button', {name: /^Zurück/}).click();
    await heading(page, 'Einstellungen').waitFor();
    await reload(page);
    await heading(page, 'Einstellungen').waitFor();
    await page.getByRole('button', {name: /^Zurück/}).click();
    await heading(page, 'Geschichten').waitFor();

    const freshTab = await context.newPage();
    await freshTab.goto(app.href, {waitUntil: 'domcontentloaded'});
    await enableSemantics(freshTab);
    await heading(freshTab, 'Karte').waitFor();
    await freshTab.close();
    await page.bringToFront();
    await page.getByRole('tab', {name: 'Personen', exact: true}).click();
    await button(page, 'Person hinzufügen').last().click();
    const name = page.getByRole('textbox', {name: /Name \*/}).first();
    await name.click();
    await name.fill('Testperson');
    await button(page, 'Speichern').click();
    await page.getByRole('button', {name: /Testperson/}).click();
    await button(page, 'Familiengrafik anzeigen').click();
    await heading(page, 'Familiengrafik von Testperson').waitFor();
    await reload(page);
    await heading(page, 'Familiengrafik von Testperson').waitFor();
    await page.getByRole('button', {name: /^Zurück/}).click();
    await button(page, 'Familiengrafik anzeigen').waitFor();
    assert.equal(new URL(page.url()).href, app.href);
    console.log('PASS refresh restores the view and back stack, preserves language, and keeps tabs independent');
  } finally {
    await context.close();
  }
}

(async () => {
  const browser = await chromium.launch({
    executablePath: process.env.PLAYWRIGHT_CHROMIUM || '/usr/bin/chromium',
  });
  try {
    await run(browser);
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
