# Hosted Con browser verification

`hosted.py` exercises the production Flutter UI with two synthetic identities:
public PKCE sign-in at desktop/phone sizes, separate account/salt and scoped API
device lists, expected S3-unconfigured HTTP 503, locked encryption sync, a local
story and participant, fake microphone recording and actual media-clock playback,
a story-linked friend relationship, backup download, reload, and backup restore
with playback and original photo viewing in a fresh isolated browser context.
It checks year counts and year navigation, uploads a synthetic PNG through the
picker, and verifies original photo bytes/SHA-256 in the ZIP. German phone/desktop
screenshots cover the new controls. It never claims cloud sync or
cross-user sharing works. Native interactive login remains outside this harness.

Have the primary operator create the temporary identities with
`deployment/keycloak/provision.py create-users` in its narrow OpenBao child session.
The harness reads only that mode-0600 fixture artifact. It creates no Keycloak
users. Always run `cleanup-users` through the protected session afterward, including
when browser checks fail. Deleting identities does not remove synthetic API account
and device rows; this harness deliberately leaves those marked E2E rows rather
than deleting arbitrary application data.

Use an installed Playwright Python environment with the system Chromium binary.
The existing cached environment used for these checks is:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/hosted.py \
  --fixture /tmp/con-e2e-users.json --output /tmp/con-hosted-e2e
```

If direct workstation routing is unavailable, the primary operator can pass an
already established TLS gateway tunnel via, for example,
`--browser-arg='--host-resolver-rules=MAP con.coflnet.com 127.0.0.1:18443'`.
HTTPS verification remains enabled. App fetches run in the actual browser so they
honor its routing; no application authentication is replaced by password grants.

Chromium runs with a unique temporary profile, extensions disabled and a generated
16-kHz mono PCM WAV fake microphone. The harness records only its own PID,
verifies `/proc/<pid>/cmdline` contains its exact profile before termination,
and removes the PID file and profile after exit. A demonstrated late profile-write
race retries only `ENOTEMPTY` for at most five seconds; persistent or other
cleanup errors fail the run. No browser traces, HARs,
credential screenshots, raw callback URLs, error bodies, or token logs are saved.
Failures print their exception type and the current static UI/API phase without
Playwright's potentially sensitive call log or any typed field value. API progress
prints only method, fixed path, HTTP status and content type. The output contains
only a synthetic backup and boolean/status results; `completed` stays false on
partial runs.

The harness uses Flutter's accessibility semantics for the German UI:

- Text fields wait for focus and two animation frames before `fill`, allowing
  Flutter's editing listeners to activate. An inactive semantic input can keep an
  older value even when the canvas displays the updated controller text; focus
  the transcript before asserting its value.
- Person-add chips expose `checkbox`; relationship dropdown choices expose
  `menuitem`. Navigation exposes `tab` or a button with a `Tab N von 4` / `Tab N of 4` suffix.
  Select roles dynamically across route transitions, without matching tooltips.
- Story and Settings buttons merge titles with dates or subtitles. `open_item`
  matches an anchored title followed by whitespace; ordinary controls retain
  exact labels. Participant names include the avatar initial, so assertions
  match the person name at the end of the button name.
- The harness waits for the Save action to become enabled after stopping, which
  proves recording finalization. Every authenticated transcription request must
  succeed before typing and saving the story.
- Playback, relationship entry and back navigation use forced physical clicks
  for demonstrated overlapping semantics hit targets. Playback still must
  advance the actual media clock, and relationship creation must show the
  saved result. Original photo viewing also uses the demonstrated overlapping
  hit target. Playback assertions inspect active players; disposed historical
  players can report an error after their blob URL is released. The friend
  relationship submit button is `Hinzufügen`.
- Successful restore returns directly to the map; there is no extra Back
  action. Backup creation returns to Settings, which the harness waits for.
- The encryption-lock Snackbar is checked in semantics text because its exact
  text locator did not expose the visible message reliably.

Backups are ZIP files. The restore picker accepts `.zip`; the archive contains
`manifest.json`, `data.json`, `README.txt`, and `recordings/<id>.wav`. Format version
1 records each recording's byte count and SHA-256 digest. Hosted and independent
disposable local checks verified the story/recording/relationship workflow, ZIP recording
integrity, and fresh-profile restore with actual playback. Hosted completion is
established only by a successful full run against the deployed release: require
exit status zero and `result.json` with `completed: true`, then verify temporary
identity/token cleanup through the protected operator flow. A partial result or
local run alone does not establish hosted completion.

## Encrypted sync reset and recovery

`sync_reset.py` runs the same workflow through isolated Chromium profiles
on the local stack and on hosted Con. It imports synthetic portable backups
through Settings so every story, participant and WAV has a known ID and checksum.
The first device creates a sync key and password backup. Its next sync keeps that
key, and a second device uses the original password to download and verify the
cloud story.

The device that starts the reset has two local stories and no copy of the old
key. The harness checks that typing the confirmation still leaves the reset
button disabled, then downloads the encrypted ZIP and checks its receipt,
manifest, live object IDs and ciphertext, including packed metadata when enabled.
It interrupts the first upload after a recording chunk commits, reopens the
device, and verifies that the committed version is reused and all expected chunk
IDs and story metadata arrive. A fresh device unlocks with the replacement
password and verifies the downloaded WAVs byte for byte. The original device
sees that its key changed, unlocks with the new password, and keeps its local
story while receiving the replacement stories. Finally, the fresh device
checks that a wrong password is rejected, then uses the original password
to restore the encrypted ZIP alongside the
replacement stories, with every original recording checksum intact. After it
syncs, another fresh profile opens all the stories and recordings with the
replacement password, verifying the restored records were encrypted with the
replacement key for upload.

For local verification, serve the Flutter web build from the disposable API
on port 18087 with development auth and a disposable object store configured.
Enable packed uploads to exercise the ZIP's packed-object path. The local
run obtains a real dev-auth token for a new synthetic account.

```sh
sync_e2e_scratch=/run/media/ekwav/Data/codex-scratch/conui-sync
mkdir -p "$sync_e2e_scratch"
TMPDIR="$sync_e2e_scratch" python -B deployment/e2e/sync_reset.py \
  --origin http://127.0.0.1:18087 --serve-directory flutter_app/build/web \
  --output "$sync_e2e_scratch/local"
```

For hosted verification, use a fresh, protected fixture from the same
Keycloak operator flow described above and clean up those temporary identities
afterward. The harness checks that the account's sync store is empty before
seeding it. Use a fresh fixture for each run. Keep the output directory private
and use a new directory each time. It holds synthetic ZIPs and `result.json`.
Require exit status zero and `completed: true` for the origin you tested.

```sh
TMPDIR="$sync_e2e_scratch" python -B deployment/e2e/sync_reset.py \
  --origin https://con.coflnet.com --fixture "$sync_e2e_scratch/hosted-users.json" \
  --output "$sync_e2e_scratch/hosted"
```

## Anonymous recordings

`anonymous.py` verifies the deployed guest transcription-seconds contract without
routinely exhausting an IP's allowance. Guests share 300 seconds per IP and UTC
day, with a warning after 180 seconds. Only successfully transcribed PCM WAV
seconds are charged; recording count and the former one-minute recording limit
are no longer quota units. Status and successful transcription responses expose
`usedSeconds`, `remainingSeconds`, `dailyLimitSeconds`, `warningAfterSeconds` and
`resetAt`.

The default `--recordings 1` uses the hash-pinned public synthetic 11-second
English speech fixture. The UI captures 13 seconds including the tail, preserves
typed notes, saves the story and verifies playback. The receipt compares actual
`consumedSeconds` with successful uploaded WAV durations, deduplicated by
recording UUID and sequence. It does not assume a fresh quota or charge silent
capture time that VAD did not upload. Up to three recordings can be requested;
when fewer than 13 seconds remain, further capture is explicitly skipped rather
than spending the last allowance on a partial fixture.

Prefer an operator-owned loopback port-forward to the deployed backend:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/anonymous.py \
  --output /tmp/con-anonymous-e2e \
  --audio-fixture /run/media/ekwav/Data/dev/lifenizer/e2e/fixtures/speech-sample.wav \
  --recordings 1 --api-forward http://127.0.0.1:18083
```

Only transcription calls are forwarded; actual methods, audio bodies and headers
reach the deployed backend and persistent quota store. UI assets and navigation
still use the public HTTPS site. This mode uses a separate effective IP and records
`server_path: isolated_deployed_backend`; it does not establish public-ingress IP
forwarding. Existing ingress allowlist/configuration and trusted/untrusted
forwarding tests provide that separate evidence. No fake transcription or quota
response is injected. Omit `--api-forward` to test the public path, which consumes
real shared public-IP transcription time for successful UI recordings.

`--recordings 0` needs no audio fixture and performs status and quota rejection
checks without ASR. Each rejection probe is valid mono 8-bit 8-kHz PCM WAV whose
duration is `floor(remainingSeconds) + 1`: at most 301 seconds and under 2.5 MB,
below the normal request-size limit. Both a fresh UUID and spoofed
`X-Forwarded-For` must receive `anonymous_daily_limit` before ASR, with unchanged
usage. At already-zero quota, the script also presses Record to verify the German
quota notice and available text/photo actions; it does not spend allowance solely
to reach that state. No quota warning is expected on app entry.

Alternatively route the entire owned browser through a TLS ingress tunnel with
`--browser-arg='--host-resolver-rules=MAP con.coflnet.com 127.0.0.1:18443'`.
This preserves HTTPS/SNI and records `server_path: isolated_ingress`. The tunnel
can share the same effective quota as a backend tunnel; the script reads actual
status before starting. Existing owned Chromium profile/PID cleanup is preserved.

Require exit zero, `completed: true` and zero uncaught errors for the performed
checks. A guest recording claim additionally requires
`recording_verification_complete: true` and the expected nonzero
`recorded_stories_saved_played`. `--recordings 0` or an insufficient-budget skip
establishes quota checks only; the receipt reports requested/completed recordings,
`recording_skipped`, actual usage and consumption separately. Failures retain
`completed: false`; unavailable failure-time consumption is left unknown. Never
reset production quota to obtain a passing receipt. Concurrent use or a UTC day
change prevents a reliable before/after comparison and fails verification.

Backend unit tests separately cover signed-in 20-minute limits, CAS concurrency,
idempotent retries and UTC day resets; this anonymous browser script does not
claim those checks or authenticated coverage. Both anonymous and signed-in API
segments require a recording UUID, sequence 0–4095 and valid PCM WAV.

## Automatic story participants

`people.py` checks person recognition through the actual Flutter web UI, without
entering names in the manual person field. A German story recognizes Jane Smith,
Paul and Eva; Eva is removed before Save. A second English story reuses Jane and
Paul. ZIP exports prove exact person counts, absence of Eva and reused participant
IDs; reload and restore into a fresh browser context preserve those same IDs.
German screenshots cover 390px and 1440px. Any uncaught browser error fails the run.

Build the current app with `flutter build web --release` in `flutter_app`, then run:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/people.py \
  --serve-directory flutter_app/build/web --output /tmp/con-person-local-e2e
```

The harness serves only localhost port 18085, records its owned HTTP server PID,
verifies its exact command before stopping it, and uses the existing isolated
Chromium profile/PID lifecycle. Local checks need no backend and use typed text;
they do not claim speech recognition was verified. No account or secret is needed.

For hosted speech verification, the primary operator creates and cleans up a
protected disposable identity fixture using the existing OpenBao child-session
flow described above. Pass a fictional 16-kHz mono PCM `people-speech.wav` narrating
Jane Smith visiting Uncle Paul and meeting Mother Anna Miller:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/people.py \
  --origin https://con.coflnet.com --fixture /tmp/con-e2e-users.json \
  --audio-fixture /tmp/con-person-e2e/people-speech.wav --output /tmp/con-person-hosted-e2e
```

Hosted recording sends the fictional fixture to real ASR, preserves typed notes,
adds Anna Miller and verifies recording ZIP integrity and actual media playback
before/after reload and fresh restore. It injects no transcription responses.
Require exit zero and `result.json` with `completed: true`, `uncaught_errors: 0`,
and the expected `recorded` mode. Failures print only exception type and static
phase/control names; credentials and token values are never printed.

## Transcript relationships and person facts

`connections.py` seeds known James Smith through typed quick add, then uses
**Informationen aufnehmen** in his person detail. The exact fictional narrative
is: “James Smith got a new car. James Smith is the brother of Paul Miller, who
works at Google and is a colleague of Dana Brown.” No people or connections are
entered manually. A repeated typed story verifies global relationship deduplication
and both source story IDs. ZIP checks require exactly James, Paul and Dana,
James–Paul siblings, Paul–Dana colleagues, Paul's company Google, James's car fact,
correct source IDs and no invented place on either information story. Person
facts and their source story link, 390px/1440px screenshots, reload, fresh-context
restore, exact serialized object IDs and zero uncaught browser errors are required.

Run only after the operator has completed the current release build:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/connections.py \
  --serve-directory flutter_app/build/web --output /tmp/con-connections-local-e2e
```

Local mode uses the exact typed narrative and no identity/audio fixture. It uses
`people.py`'s owned localhost 18085 server lifecycle and `hosted.py`'s isolated
Chromium, redacted error handling, accessibility controls and playback checks.
It establishes extraction and persistence, without claiming ASR verification.

For deployed verification, the primary operator provisions and cleans up the
protected disposable identity through the OpenBao child-session flow above.
Generate only fictional speech; for example, in an ephemeral gTTS environment:

```sh
mkdir -p /tmp/con-connections-e2e
uv run --with gtts python - <<'PY'
from gtts import gTTS
gTTS('James Smith got a new car. James Smith is the brother of Paul Miller, who works at Google and is a colleague of Dana Brown.', lang='en').save('/tmp/con-connections-e2e/connections-speech.mp3')
PY
ffmpeg -hide_banner -loglevel error -y \
  -i /tmp/con-connections-e2e/connections-speech.mp3 -af atempo=0.75 \
  -ar 16000 -ac 1 -c:a pcm_s16le /tmp/con-connections-e2e/connections-speech.wav
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/connections.py \
  --origin https://con.coflnet.com --fixture /tmp/con-e2e-users.json \
  --audio-fixture /tmp/con-connections-e2e/connections-speech.wav \
  --output /tmp/con-connections-hosted-e2e
```

The harness requires an 11–20 second, 16-kHz mono PCM fictional WAV and sets the
actual recording language to English. Public PKCE sign-in, microphone capture,
real deployed ASR HTTP 200 responses, transcript-derived participants/facts,
recording ZIP integrity and media-clock playback before/after reload and restore
are mandatory. It injects no transcription responses and creates no identities.
Optional browser routing uses the same owned TLS tunnel argument as `people.py`.
Require exit zero and `result.json` with `completed: true`, `uncaught_errors: 0`
and the intended `recorded` mode; partial/local results do not establish deployed
completion. Identity/token cleanup remains the protected operator's responsibility.

Failure diagnostics include semantic-role geometry and, only when the information
form has one of the two fixed synthetic titles, its title and fictional transcript.
No login field values, callback URLs or tokens are collected.

## Typed personal fact extraction

`extraction.py` uses one fictional typed story in a fresh guest profile, locally
or on public Con. It checks exactly 13 human participants and their exact saved
source facts: abbreviated street/unit text, a corrected residence, pet ownership
without creating Milo as a person, a future move, birthday, hobby, profession,
phone number, historical moves, shared residence and Paul's employer Bosch.
Negated Sara and uncertain Quinn are excluded; no relationship or contact address
is invented. Clara's fact opens its source story. ZIP exports before and after
reload must preserve every person/story ID, participant and attributed fact.
Screenshots cover 390px and 1440px. No account, recording or cloud content is used.

Run after building the current release, using the installed Playwright environment:

```sh
python deployment/e2e/extraction.py \
  --serve-directory flutter_app/build/web --output /tmp/con-extraction-local-e2e
python deployment/e2e/extraction.py \
  --origin https://con.coflnet.com --output /tmp/con-extraction-hosted-e2e
```

The harness reuses the owned localhost server and isolated Chromium lifecycle.
Require exit zero, `result.json` with `completed: true` and `uncaught_errors: 0`.
Failures report only exception type and static phase/control names. A local run
establishes typed extraction and persistence; the public run verifies the deployed
release. Neither verifies speech recognition.

## Consented training reports

`training.py` restores the prior synthetic real-ASR connections backup into a
fresh German guest browser, opens `Informationen über James Smith`, and verifies
that sending stays disabled until explicit consent and cancelling sends no POST.
It sends two real reports: the original selected WAV plus a correction, then the
same transcript and extraction with audio disabled. Both count against the real
10-reports-per-effective-IP UTC-day allowance. It creates no identity, starts no
recording and consumes no transcription allowance.

Use the existing Playwright environment, a protected reviewer token file, and a
new result directory whose parent exists:

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/training.py \
  --backup /run/media/ekwav/Data/dev/Con/ConUi-work/review-transcript-connections-2026-10-04/hosted-e2e/connections-backup.zip \
  --token-file /run/media/ekwav/Data/dev/ansible/out/con-training/reviewer-token \
  --output /tmp/con-training-hosted-e2e
```

The backup is SHA-256-pinned to the already verified fictional speech archive;
other backups are refused before any upload. The default origin is
`https://con.coflnet.com`, with HTTPS verification enabled. Loopback HTTP origins
are accepted for disposable future checks. Optional `--browser-arg` values go to
the existing Chromium helper, which verifies its owned PID/profile before stopping
it and removes the profile/PID artifact. Reviewer API requests and the exporter
use direct connections, refuse redirects, and identify themselves as
`ConTrainingExport/1.0`. An ingress tunnel passed only to Chromium does not also
route those Python requests; the reviewer origin must be reachable directly.

The harness invokes `deployment/training/export.py --sample-id` for each observed
HTTP-201 receipt, so only its own sample metadata and WAV reach disk. It checks
the exact prior transcript, correction, three names, two relationships, Google
attributed to Paul, and only facts scoped to that story. Retrieved audio must
match the original ZIP bytes, size and SHA-256; the metadata-only report must
have no WAV. Both reports must retain `language: null`: restored legacy recordings
do not store their captured language, and the current recording setting cannot
provide that ground truth. Guest reads and an invalid ordinary bearer token must return HTTP
401. Valid ordinary account JWTs still do not grant reviewer access; backend
controller authorization tests cover that distinction without creating another
hosted identity. German form and durable receipt screenshots cover 390px and
1440px viewports. No token, response body or full Playwright error is printed.

On success or failure, it deletes only its captured sample IDs with the reviewer
credential, verifies HTTP-404 audio and their absence from the paginated day
list, and preserves the real quota reservations. `owned-samples.json` is a private
receipt artifact for recovery if cleanup fails; it contains only synthetic UUIDs
and UTC dates. Never use it to delete another run's or an owner's samples. Result
and export artifacts use private permissions. Require exit zero, `result.json`
with `completed: true`, `cleanup_verified: true`, zero uncaught errors, and no
remaining Chromium PID file. Partial runs keep `completed: false`; inspect the
sanitized phase/status and use the reviewer DELETE endpoint for unresolved
owned IDs before another run.

## Read-only page-load measurements

`load.py` measures fresh-context cold navigation and a same-context warm reload,
ending when Flutter exposes the usable **Continue without account** button. It
creates no accounts, recordings or stories and sends no ASR/training requests.
Each run records public asset paths, resource timing/byte counts and uncaught
error counts in `result.json`; require `completed: true`. Browser caching and
service workers remain enabled. The default is three independent browser contexts.

```sh
/home/ekwav/.cache/uv/archive-v0/eq7TXxf37ojESxDq/bin/python deployment/e2e/load.py \
  --origin https://con.coflnet.com --output /tmp/con-load-hosted
```

For source comparisons, serve each release build with the same HTTP server and
pass its loopback origin. Keep renderer/build flags, browser/network conditions
and trial counts equal. Local transfer sizes/timings reflect that server's
compression and cache headers; they do not establish deployed performance.
`transfer_bytes` counts resource transfers and excludes the HTML document. A cold
SQLite preload should appear once in the resource list, early alongside Flutter,
and be reused by database initialization without an extra download.

## Loading screen and guest-first entry

`startup.py` checks the semantic HTML/SEO shell before Flutter, an actual blocked
main script and reload recovery, JavaScript-disabled guidance, and direct guest
entry with four primary navigation items at 390px/1440px in German and English (including 200% text). It creates a
fictional local draft, visits the optional account page and returns, then verifies
that the draft and saved story survive without an account. No sign-in is started
and no account or cloud content is created.

```sh
python deployment/e2e/startup.py --origin http://127.0.0.1:18085 \
  --serve-directory flutter_app/build/web --output /tmp/con-startup-local
python deployment/e2e/startup.py --origin https://con.coflnet.com \
  --output /tmp/con-startup-hosted
```

Require `result.json` with `completed: true` and six successful layout checks.
`load.py` now measures readiness at the usable guest home rather than a login
button; measurements using those different endpoints are not directly comparable.
