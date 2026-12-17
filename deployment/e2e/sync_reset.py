"""Exercise encrypted sync and recovery in real browsers with one fresh synthetic account."""
import argparse
from datetime import datetime, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import re
import secrets
import sys
from urllib.parse import urlsplit
import uuid
import wave
import zipfile

import hosted
from playwright.sync_api import expect, sync_playwright

PHASE = 'startup'
SYNC_KEY = '/api/sync/key'
CHUNK_TYPE = 'recording_chunk_v1'
CHUNK_BYTES = 1024 * 1024
TABLES = ('persons', 'connections', 'places', 'events', 'objects', 'files')
PASSWORD_TITLE = 'Back up sync key with a password'
LOCK_TITLE = 'Unlock encrypted sync'
RESET = 'Start new sync'
RESET_CONFIRM = 'Type RESET to confirm'
ARCHIVE = 'Download encrypted cloud backup'
CANVASKIT = re.compile(r'^https://www\.gstatic\.com/flutter-canvaskit/[a-f0-9]+/(?:chromium/)?canvaskit\.(?:js|wasm)(?:\?.*)?$')


def wav_file(seconds, value):
    buffer = io.BytesIO()
    with wave.open(buffer, 'wb') as audio:
        audio.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
        audio.writeframes(value.to_bytes(2, 'little') * (16000 * seconds))
    return buffer.getvalue()


def fixture(path, prefix, durations):
    """Produce an ordinary portable backup imported through Settings."""
    timestamp = datetime.now(timezone.utc).isoformat()
    dates = {'createdAt': timestamp, 'updatedAt': timestamp, 'isDeleted': False}
    person = {'id': str(uuid.uuid4()), 'name': f'{prefix} Participant', **dates}
    tables = {table: [] for table in TABLES}
    tables['persons'].append({'data': person, 'id': person['id'], **dates})
    recordings = {}
    chunks = set()
    with zipfile.ZipFile(path, 'w') as archive:
        for index, seconds in enumerate(durations):
            recording_id = str(uuid.uuid4())
            wav = wav_file(seconds, 100 + index)
            digest = hashlib.sha256(wav).hexdigest()
            recordings[recording_id] = {'id': recording_id, 'sha256': digest, 'size': len(wav)}
            chunks.update(f'{recording_id}_{digest}_{number}'
                          for number, _ in enumerate(range(0, len(wav), CHUNK_BYTES)))
            title = f'{prefix} Story {index + 1}'
            file = {'id': recording_id, 'size': len(wav), 'sha256': digest, 'kind': 'recording',
                    'fileName': f'{recording_id}.wav', 'filePath': f'{recording_id}.wav',
                    'mimeType': 'audio/wav', 'addedAt': timestamp, 'durationMs': seconds * 1000}
            event = {'id': str(uuid.uuid4()), 'title': title,
                     'description': f'Synthetic notes for {title}', 'type': 'other',
                     'dateTime': timestamp, 'datePrecision': 'time', 'files': [file],
                     'participantIds': [person['id']], 'objectIds': [], **dates}
            tables['events'].append({'data': event, 'id': event['id'], **dates})
            archive.writestr(f'recordings/{recording_id}.wav', wav)
        archive.writestr('manifest.json', json.dumps({
            'formatVersion': 1, 'createdAt': timestamp,
            'counts': {table: len(rows) for table, rows in tables.items()},
            'recordings': list(recordings.values()), 'missingAudio': [],
        }))
        archive.writestr('data.json', json.dumps(tables))
    return tables, recordings, chunks


def api(page, token, path, *, data=None, key=None):
    response = hosted.api(page, token, path, 'GET' if data is None else 'POST', data, sync_key=key)
    assert 200 <= response['status'] < 300
    return response['body']


def load(page, args):
    page.goto(args.origin, wait_until='domcontentloaded')
    hosted.semantics(page)
    expect(page.get_by_text('Map', exact=True).last).to_be_visible()


def login(page, args, identity):
    if args.fixture:
        return hosted.login(page, args.origin, identity, english=True)
    if page.url == 'about:blank':
        page.goto(args.origin + '/api/auth/config')
    response = api(page, '', '/api/auth/dev', data={'userId': identity})
    token = response['authToken']
    account = api(page, token, '/api/auth/me')
    # A release build has no dev login button. Seed the real dev-auth session
    # in the web SharedPreferences store, leaving records and keys untouched.
    page.evaluate("""values => {
      for (const [key, value] of Object.entries(values)) {
        localStorage.setItem('flutter.' + key, JSON.stringify(value));
      }
    }""", {'auth_token': token, 'user_id': account['id'], 'encryption_salt': account['encryptionKeySalt']})
    load(page, args)
    return token, account


def restore(page, path, *, archive_password=None):
    hosted.settings(page, english=True)
    with page.expect_file_chooser() as chooser:
        hosted.open_item(page, 'Restore from backup')
    chooser.value.set_files(path)
    if archive_password is not None:
        hosted.field(page, 'Old sync password or recovery key', 'synthetic wrong password')
        hosted.click(page, 'Unlock backup')
        expect(page.get_by_text(re.compile(r'^That password or key could not unlock'))).to_be_visible()
        hosted.field(page, 'Old sync password or recovery key', archive_password)
        hosted.click(page, 'Unlock backup')
    hosted.click(page, 'Restore')
    expect(page.get_by_text('Restore complete', exact=True)).to_be_visible()
    hosted.click(page, 'Done')
    expect(page.get_by_text('Map', exact=True).last).to_be_visible()


def backup(page, path):
    hosted.settings(page, english=True)
    hosted.open_item(page, 'Create backup')
    with page.expect_download() as download:
        hosted.click(page, 'Create backup')
    download.value.save_as(path)
    expect(page.get_by_text('Backup created', exact=True)).to_be_visible()
    hosted.click(page, 'Done')
    hosted.back(page)


def expect_data(page, output, name, *fixtures):
    path = output / f'{name}.zip'
    backup(page, path)
    with zipfile.ZipFile(path) as archive:
        actual = json.loads(archive.read('data.json'))
        manifest = json.loads(archive.read('manifest.json'))
        assert not manifest['missingAudio']
        for table in TABLES:
            expected = {row['id']: row['data'] for tables, _, _ in fixtures for row in tables[table]}
            rows = actual[table]
            assert len(rows) == len(expected) and {row['id'] for row in rows} == set(expected), table
            for row in rows:
                stable_fields = ('title', 'description', 'participantIds') if table == 'events' else ('name',)
                for key in stable_fields:
                    assert row['data'][key] == expected[row['id']][key], key
                if table == 'events':
                    recording, = row['data']['files']
                    source, = expected[row['id']]['files']
                    for key in ('id', 'kind', 'size', 'sha256', 'durationMs'):
                        assert recording[key] == source[key], key
        recordings = {key: value for _, items, _ in fixtures for key, value in items.items()}
        assert len(manifest['recordings']) == len(recordings)
        assert {item['id']: item for item in manifest['recordings']} == recordings
        for record in recordings.values():
            wav = archive.read(f"recordings/{record['id']}.wav")
            assert len(wav) == record['size'] and hashlib.sha256(wav).hexdigest() == record['sha256']


def inspect_archive(path, account, key, initial_entries):
    with zipfile.ZipFile(path) as archive:
        assert archive.testzip() is None
        manifest = json.loads(archive.read('sync-archive.json'))
        assert manifest['version'] == 1
        assert manifest['userId'] == account['id'] and manifest['salt'] == account['encryptionKeySalt']
        assert manifest['keyId'] == key['keyId'] and manifest['wrappedKey'] == key['wrappedKey']
        assert manifest['legacy'] is False
        assert re.fullmatch(rb'[a-f0-9]{64}', archive.read('receipt.txt').strip())
        assert manifest['missingBlobKeys'] == []
        files = {item['s3Key']: item for item in manifest['blobFiles']}
        assert len(files) == len(manifest['blobFiles'])
        assert set(archive.namelist()) == {'README.txt', 'sync-archive.json', 'receipt.txt'} | {
            item['path'] for item in files.values()
        }
        current = {(row['blobType'], row['blobId'], row['version']) for row in initial_entries}
        assert current == {(row['blobType'], row['blobId'], row['version']) for row in manifest['objects']}
        assert current <= {(row['blobType'], row['blobId'], row['version']) for row in manifest['entries']}
        for entry in manifest['objects']:
            if entry['isDeleted']:
                continue
            key = entry['s3Key']
            if key.startswith('pack:v1:'):
                _, _, pack_id, offset, length = key.split(':')
                key = f"{manifest['namespaceId']}/.packs/v1/{pack_id}"
                start, size = int(offset), int(length)
            else:
                start, size = 0, entry['size']
            metadata = files[key]
            payload = archive.read(metadata['path'])
            assert len(payload) == metadata['size'] and start + size <= len(payload)
            assert payload[start:start + size].startswith(b'con:v1:'), entry['blobType']


def unlock(page, password):
    expect(page.get_by_text(LOCK_TITLE, exact=True)).to_be_visible()
    page.locator('input[name="con-encryption-password"]').fill(password)
    hosted.click(page, 'Unlock and sync')


def sync_button(page):
    # With the pointer over the icon Flutter includes the tooltip twice.
    return page.get_by_role('button', name=re.compile(r'^Sync now(?: Sync now)?$'))


def expect_synced(page):
    expect(page.get_by_text(LOCK_TITLE, exact=True)).to_have_count(0)
    expect(sync_button(page)).to_be_enabled()
    expect(page.get_by_text(re.compile(r'^Could not sync\.'))).to_have_count(0)


def upload_and_wait(page):
    # The button can still be enabled in the frame immediately after the click.
    # Wait for the last commit before reloading or closing this device.
    def index_committed(response):
        return (urlsplit(response.url).path == '/api/sync/commit'
                and response.request.method == 'POST'
                and response.request.post_data_json['blobType'] == 'index')

    with page.expect_response(index_committed) as commit:
        sync_button(page).click()
    assert commit.value.status == 200
    expect_synced(page)


def set_password(page, password):
    expect(page.get_by_text(PASSWORD_TITLE, exact=True)).to_be_visible()
    hosted.field(page, 'Backup password', password)
    hosted.field(page, 'Confirm backup password', password)
    hosted.click(page, 'Continue')


def run(args, output, result):
    global PHASE
    old_path, new_path = output / 'old-fixture.zip', output / 'reset-fixture.zip'
    old_data = fixture(old_path, 'Cloud', [3])
    new_data = fixture(new_path, 'Local', [35, 3])
    identity = hosted.read_fixture(args.fixture)['users'][0] if args.fixture else 'con-e2e-' + str(uuid.uuid4())
    old_password, new_password = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
    errors = []
    with hosted.chromium(args, output, profile_root=output) as endpoint, sync_playwright() as playwright:
        browser = playwright.chromium.connect_over_cdp(endpoint)

        def renderer(route):
            asset = args.serve_directory / 'canvaskit' / Path(*urlsplit(route.request.url).path.split('/')[3:])
            route.fulfill(path=asset, headers={'Access-Control-Allow-Origin': '*'})

        def new_device():
            device = browser.new_context(viewport={'width': 1440, 'height': 900}, locale='en-US',
                                         service_workers='block', accept_downloads=True)
            if not args.fixture:
                device.route('https://**', lambda route: route.abort())
            if args.serve_directory:
                device.route(CANVASKIT, renderer)
            page = device.new_page()
            page.on('pageerror', lambda _: errors.append(True))
            page.set_default_timeout(45000)
            return page

        try:
            first = new_device()
            PHASE = 'first sync and password backup'
            # Keep automatic enrollment from racing the fresh-account check.
            enrollment = args.origin + SYNC_KEY
            def pause_enrollment(route):
                if route.request.method == 'POST':
                    route.abort()
                else:
                    route.continue_()
            first.route(enrollment, pause_enrollment)
            token, account = login(first, args, identity)
            assert api(first, token, SYNC_KEY)['mode'] == 'empty'
            assert api(first, token, '/api/sync/all') == []
            first.unroute(enrollment, pause_enrollment)
            restore(first, old_path)
            upload_and_wait(first)
            PHASE = 'set password backup on the first synced device'
            hosted.settings(first, english=True)
            backup_option = re.compile('^' + re.escape(PASSWORD_TITLE) + r'(?:\s|$)')
            hosted.PHASE = 'UI switch: ' + PASSWORD_TITLE
            password_switch = first.get_by_role('switch', name=backup_option)
            password_switch.click()
            with first.expect_response(lambda response: urlsplit(response.url).path == SYNC_KEY + '/backup') as saved:
                set_password(first, old_password)
            assert saved.value.status == 200
            expect(password_switch).to_be_checked()
            hosted.back(first)
            old_key = api(first, token, SYNC_KEY)
            assert old_key['mode'] == 'local' and old_key['wrappedKey'] and not old_key['legacy']
            old_entries = api(first, token, '/api/sync/all', key=old_key['keyId'])
            assert {row['blobType'] for row in old_entries} >= {'event_month', 'person', CHUNK_TYPE}
            if args.serve_directory:
                assert any(row['s3Key'].startswith('pack:v1:') for row in old_entries)
            result['first_sync'] = True

            PHASE = 'existing device and existing password on a second device'
            load(first, args)
            with first.expect_response(lambda response: urlsplit(response.url).path == '/api/sync/updates') as synced:
                sync_button(first).click()
            assert synced.value.status == 200
            expect_synced(first)
            assert api(first, token, SYNC_KEY) == old_key
            second = new_device()
            _, second_account = login(second, args, identity)
            assert second_account['id'] == account['id']
            sync_button(second).click()
            unlock(second, old_password)
            expect_synced(second)
            expect_data(second, output, 'second-device', old_data)
            assert api(first, token, SYNC_KEY) == old_key
            assert api(first, token, '/api/sync/all', key=old_key['keyId']) == old_entries
            result['existing_sync_and_second_unlock'] = True

            PHASE = 'keyless device must download a complete archive before reset'
            second.context.close()
            replacement = new_device()
            load(replacement, args)
            restore(replacement, new_path)
            replacement_token, replacement_account = login(replacement, args, identity)
            assert replacement_account['id'] == account['id']
            sync_button(replacement).click()
            expect(replacement.get_by_text(LOCK_TITLE, exact=True)).to_be_visible()
            hosted.click(replacement, 'Forgot password? Start new sync')
            reset = replacement.get_by_role('button', name=RESET, exact=True)
            expect(reset).to_be_disabled()
            hosted.field(replacement, RESET_CONFIRM, 'RESET')
            expect(reset).to_be_disabled()
            assert api(replacement, replacement_token, SYNC_KEY) == old_key
            with replacement.expect_download() as download:
                hosted.click(replacement, ARCHIVE)
            path = output / 'prior-encrypted-cloud.zip'
            download.value.save_as(path)
            inspect_archive(path, account, old_key, old_entries)
            expect(reset).to_be_enabled()
            result['archive_required_and_verified'] = True

            PHASE = 'reset and interrupt after a durable recording chunk'
            attempted = []
            def interrupt(route):
                body = route.request.post_data_json
                if body['blobType'] != CHUNK_TYPE:
                    route.continue_()
                    return
                attempted.append(body['blobId'])
                if len(attempted) == 1:
                    route.continue_()
                else:
                    route.abort()
            upload = args.origin + '/api/sync/upload'
            replacement.route(upload, interrupt)
            hosted.click(replacement, RESET)
            set_password(replacement, new_password)
            expect(replacement.get_by_text(PASSWORD_TITLE, exact=True)).to_have_count(0)
            new_key = api(replacement, replacement_token, SYNC_KEY)
            assert old_key['keyId'] != new_key['keyId'] and new_key['wrappedKey']
            partial = api(replacement, replacement_token, '/api/sync/all', key=new_key['keyId'])
            committed, = [row for row in partial if row['blobType'] == CHUNK_TYPE]
            assert len(attempted) >= 2 and committed['blobId'] == attempted[0]
            assert all(row['blobType'] != 'event_month' for row in partial)
            replacement.unroute(upload, interrupt)
            result['repopulation_interrupted_after_commit'] = True

            PHASE = 'reopen interrupted device and finish without duplicate chunks'
            load(replacement, args)
            upload_and_wait(replacement)
            updates = api(replacement, replacement_token, '/api/sync/updates',
                          data={'lastSyncVersion': 0}, key=new_key['keyId'])
            entries = updates['entries']
            chunks = [row for row in entries if row['blobType'] == CHUNK_TYPE]
            assert len(chunks) == len(new_data[2]) and {row['blobId'] for row in chunks} == new_data[2]
            assert next(row['version'] for row in chunks if row['blobId'] == attempted[0]) == committed['version']
            assert len([row for row in entries if row['blobType'] == 'event_month']) == 1
            assert {row['blobId'] for row in entries if row['blobType'] == 'person'} == {
                row['id'] for row in new_data[0]['persons']
            }
            result['repopulation_resumed_without_duplicates'] = True

            PHASE = 'new context restores only the replacement cloud state and original WAV bytes'
            replacement.context.close()
            fresh = new_device()
            login(fresh, args, identity)
            sync_button(fresh).click()
            unlock(fresh, new_password)
            expect_synced(fresh)
            expect_data(fresh, output, 'replacement-device', new_data)
            result['replacement_download_matches_metadata_and_wav_bytes'] = True

            PHASE = 'old device reports the changed key and unlocks with the replacement password'
            first.bring_to_front()
            sync_button(first).click()
            expect(first.get_by_text('The sync key changed on another device. Unlock sync again to reconnect.', exact=True)).to_be_visible()
            unlock(first, new_password)
            expect_synced(first)
            expect_data(first, output, 'old-device', old_data, new_data)
            assert api(first, token, SYNC_KEY) == new_key
            result['old_device_unlocked_with_replacement_password'] = True

            PHASE = 'restore the downloaded encrypted ZIP using the original password'
            fresh.bring_to_front()
            restore(fresh, path, archive_password=old_password)
            expect_data(fresh, output, 'encrypted-archive-restore', old_data, new_data)
            assert api(first, token, SYNC_KEY) == new_key
            result['encrypted_archive_restores_with_original_password'] = True

            PHASE = 'sync restored archive records under the replacement key'
            upload_and_wait(fresh)
            fresh.context.close()
            receiving = new_device()
            login(receiving, args, identity)
            sync_button(receiving).click()
            unlock(receiving, new_password)
            expect_synced(receiving)
            expect_data(receiving, output, 'restored-cloud-redownload', old_data, new_data)
            assert api(first, token, SYNC_KEY) == new_key
            result['restored_archive_uploaded_under_replacement_key'] = True
            assert not errors, 'Uncaught browser errors'
        finally:
            result['uncaught_errors'] = len(errors)
            for device in browser.contexts:
                device.close()
            browser.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if not __debug__:
        parser.error('Run the sync reset checks with Python assertions enabled')
    parser.add_argument('--origin', default='http://127.0.0.1:18087')
    parser.add_argument('--fixture', help='Protected fresh disposable hosted identity fixture')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--serve-directory', type=Path, help='Local Flutter web build for bundled CanvasKit')
    parser.add_argument('--chromium', default='/usr/bin/chromium')
    parser.add_argument('--browser-arg', action='append', default=[])
    args = parser.parse_args()
    args.origin = args.origin.rstrip('/')
    if args.origin not in ('http://127.0.0.1:18087', 'http://localhost:18087', 'https://con.coflnet.com'):
        parser.error('Use the disposable local stack on port 18087 or hosted Con HTTPS origin')
    if bool(args.fixture) != args.origin.startswith('https://'):
        parser.error('Hosted execution requires a fresh disposable fixture; local execution uses development auth')
    if args.serve_directory and (args.fixture or not (args.serve_directory / 'canvaskit').is_dir()):
        parser.error('--serve-directory requires the local Flutter web build with bundled CanvasKit')
    args.audio_fixture = None
    os.umask(0o077)
    output = args.output.resolve()
    output.mkdir(parents=True)
    result = {'completed': False}
    try:
        run(args, output, result)
        result['completed'] = True
        print(json.dumps(result), flush=True)
    except Exception as error:
        print(f'Con sync E2E failed: {type(error).__name__}; phase={PHASE}; control={hosted.PHASE}', file=sys.stderr)
        raise SystemExit(1) from None
    finally:
        (output / 'result.json').write_text(json.dumps(result, indent=2) + '\n')


if __name__ == '__main__':
    main()
