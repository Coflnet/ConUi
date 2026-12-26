# Relationship Manager

A full-stack application designed to track and manage relationships, people, places, and events, featuring offline-first capabilities and secure cloud synchronization.

## Project Overview

This system is divided into two main components:
* **Frontend (`flutter_app`)**: A cross-platform Flutter client app representing the user interface. It works offline using a local database and synchronizes data when a network connection is available. Data is encrypted prior to sync.
* **Backend (`backend/RelationshipManager.Api`)**: An ASP.NET Core 10 Web API that provides authentication, metadata synchronization, blob storage, and live speech-to-text transcription for stories being recorded. The backend never needs to read user content - blobs are opaque, already-encrypted bytes to it.

Con opens directly into the local app; no account or guest-selection step is required. New users see a short introduction and can start by recording their first story without providing account details or location. Recording starts only after tapping the microphone. Title, people and relationship suggestions are extracted from the transcript and remain editable; other metadata can be added below. Account sign-in remains optional in Settings. Main navigation contains Map, People, Stories and Places; Objects remains available in Settings. On desktop, the sidebar offers the most recently saved story location as a shortcut to add another story there. Grouped map markers show one aggregate story count. A branded HTML loading screen explains the tool before Flutter is ready, includes search/social metadata and no-JavaScript guidance, and offers reload after a startup failure. German browser preferences use German copy; explicit `?lang=de` / `?lang=en` variants keep the loading screen and app language aligned. Reciprocal hreflang links, localized metadata and Open Graph locales identify these variants. After ten seconds the loading status updates honestly and a tip appears; tips rotate every fifteen seconds until the app opens or loading fails.

Story descriptions and recording transcripts automatically suggest people in both story forms. Existing names, aliases and unique first names reuse local records; unfamiliar names are recognized conservatively after German/English human cues such as “meine Schwester Anna” or “my uncle Paul”. Suggestions can be removed, ambiguous names require a choice, and new people are created only when the story is saved. Recognition runs on the device and does not upload transcript text to an additional service. Unintroduced names and pronoun resolution remain outside this first pass.

Record information from a person’s page to capture connections without choosing a location or re-entering that person’s name. Explicit German/English relationship statements also suggest removable connections, including simple relative chains such as “Alex is the brother of Ben, who works at Zeta and is a colleague of Dana”. Repeated recordings reuse the relationship and retain all source stories. Explicit employer, residence, move, profession, hobby, pet, birthday, phone-number and new-car statements are indexed on the relevant person and link back to the original story/recording. “John wohnt in Dorfstraße 17” becomes a removable fact under John with its source story; existing contact addresses are preserved. Existing employers and notes are preserved. This local first pass supports explicit sentence templates, not general pronoun resolution or arbitrary fact extraction.

The [50-case extraction regression set](docs/extraction-suggestion-cases.md) covers address punctuation, fact attribution, bounded same-sentence residence corrections, uncertainty, and the supported fact types. All cases run in the normal test suite. Shared residences attach evidence to both named people without inferring a romantic relationship; pet names do not create people. Facts preserve past/future qualifiers and never overwrite existing contact fields.

Detection also supports possessives, appositions, explicit named lists, and natural wording such as “Anna teaches Ben” or “Ben reports to Anna”. Family, adoptive, stepfamily, in-law, guardian, mentor, household, school, team, business and employment roles retain their direction and distinct meaning. The [116-case bilingual relationship corpus](docs/relationship-matching-cases.md) checks exact connections, aliases, inverse duplicates and hard negatives alongside the original extraction cases. Questions, negation and uncertain claims do not produce relationship suggestions; each suggestion retains the original wording as evidence. Shared workplaces, addresses and activities alone do not establish a personal relationship, and ambiguous names require a choice before linking.

For example, “Anna and Ben have two children, Clara and David” suggests four child-to-parent links. It adds a spouse link only if the story also states that Anna and Ben are married. “Annas Tochter Clara arbeitet bei Zeta” suggests the same Clara–Anna link and fills Clara’s employer if it is blank. Remove any unwanted suggestions before saving.

“Anna Müller, genannt Anni” and “Anna’s nickname is Anni” suggest a profile nickname. Save the story to reuse it in later recordings. “Anni lives next door to Ben” and “Anni und Ben wohnen nebeneinander” suggest a neighbour relationship. Sharing a town or an address alone is insufficient.

Tap a place suggestion below the transcript to reuse an existing map pin. Suggestions include names explicitly given to the location in earlier saved stories, such as “We call this place The Willows” or “Dieser Ort heißt Seeblick”. A mention alone leaves your chosen location unchanged.

Refreshing the web app restores the current tab and navigation stack, including the selected story month, detail pages and sharing settings. Each browser tab keeps its own destinations. Refreshing an open invitation reopens its existing QR code when available. Camera, pairing and editing sessions return to their parent view.

Unfinished forms warn before a browser refresh or tab close; in-app back navigation offers Save draft, Discard or Keep editing.

Microphone capture requests a screen wake lock to prevent automatic dimming and locking, and releases it on stop, failure or disposal. Wake-lock denial does not interrupt recording; manual locking, backgrounding and OS power policy can still suspend capture. Web hiding/closing retains the existing best-effort stop and durable-audio recovery. `deployment/e2e/wake_lock.py` checks real browser acquisition/release plus denied and delayed requests using a synthetic microphone and mocked transcription.

Web startup preloads SQLite while Flutter downloads and initializes the database, account and settings concurrently. Repeat cold/warm browser measurements with `deployment/e2e/load.py`. The app icon source and generator live in `flutter_app/tool/`; run `python3 flutter_app/tool/generate_app_icons.py` with `rsvg-convert` installed to regenerate the web and Android icons.

New unnamed places use the closest mapped street address within 50 metres. The client queries [Photon’s reverse geocoder](https://github.com/komoot/photon/blob/master/docs/api-v1.md) with the selected coordinates and previews the address while choosing a location. Photon uses OpenStreetMap data; its public service has no availability guarantee and requires reasonable request volume. Manually entered names are preserved; opening or moving a place with a generated coordinate name retries its address lookup. Missing addresses or lookup failures retain the localized coordinate fallback.

Recordings offer an explicit training-sample report: preview the shared story text and extracted information, add a correction, optionally include the selected audio, and consent before uploading. Reports are persisted in the server database. Authorized reviewers can export private JSON/WAV datasets with the [training export script](deployment/training/README.md).

### Tech Stack
* **Client:** Flutter / Dart (Local DB: sqflite)
* **API:** C# / .NET 10 / ASP.NET Core
* **Databases/Storage:**
  * **ScyllaDB (Cassandra):** High-performance NoSQL database for structured user metadata and sync entries.
  * **MinIO:** S3-compatible object storage for the encrypted blobs (people, events, files) synced from the client. Storage is optional at start-up; the API still starts and answers 503 on the blob endpoints when it isn't reachable or configured.
* **Infrastructure:** Docker & Docker Compose.

---

## Getting Started for Developing

### Prerequisites
* [Docker](https://docs.docker.com/get-docker/) & Docker Compose (for running the database, object storage, and backend)
* [Flutter 3.50.3 SDK](https://docs.flutter.dev/get-started/install) (for running the frontend client)
* [.NET 10 SDK](https://dotnet.microsoft.com/en-us/download/dotnet/10.0) *(Optional: if you plan on debugging the backend locally outside of Docker)*

### 1. Starting the Backend Environment

The entire backend infrastructure (ScyllaDB, MinIO, and the .NET API) is containerized for easy local development.

ScyllaDB 2026.4.1 starts with a fresh `scylla_2026_data` volume. The old `scylla_data` volume remains untouched. If you need existing development data, export it using ScyllaDB 5.4 before switching and import it into the new database.

From the root of the workspace, run:

```bash
docker compose up -d
```

*Note: On first launch, the API itself creates the Cassandra keyspace (and each table, lazily, the first time it's needed) once ScyllaDB is reachable - there is no separate init container for it. `minio-init` still runs once to create the S3 bucket ahead of the first request.*

**Local Services:**
* **ASP.NET API:** `http://localhost:5000`
  * Check the **Swagger UI** for testing endpoints at: `http://localhost:5000/swagger`
  * Liveness: `http://localhost:5000/health` - readiness (checks Cassandra, reports whether S3/transcription are configured): `http://localhost:5000/health/ready`
* **MinIO Storage Console:** `http://localhost:9001`
  * *Username:* `minioadmin`
  * *Password:* `minioadmin123`
* **ScyllaDB:** Port `9042`

### 2. Running the Flutter Client

The Flutter app is configured to talk to your local backend API (`http://localhost:5000`).

Open a new terminal and navigate to the `flutter_app` directory to acquire packages and start the app:

```bash
cd flutter_app
flutter pub get

# To run on the web:
flutter run -d chrome

# To run on an emulator or connected device:
flutter run
```

### 3. Backend Development (Debugging Locally)

If you need to make changes to the C# API and wish to debug it using Visual Studio, Rider, or VS Code (instead of running it via Docker):

1. Spin up only the backing services:
   ```bash
   docker compose up -d scylladb minio minio-init
   ```
2. Navigate to `backend/RelationshipManager.Api` or open `backend/RelationshipManager.sln` in your IDE.
3. Start the project using your debugger or run:
   ```bash
   dotnet run
   ```

Local defaults (Cassandra at `localhost:9042`, MinIO at `localhost:9000`, `ENABLE_DEV_AUTH` off) come from `appsettings.Development.json`; the base `appsettings.json` only holds values safe to ship in every environment (an obvious JWT secret placeholder, no S3/Cassandra connection info). `POST /api/auth/dev` (mint a token for any user id, no real login) only ever works when `ASPNETCORE_ENVIRONMENT=Development` **and** `ENABLE_DEV_AUTH=true` - set the latter in your shell or launch profile if you need it outside `docker compose` (which already sets it).

### 4. Running the Backend Tests

```bash
cd backend
dotnet test RelationshipManager.sln
```

The default NUnit suite uses in-memory stores and starts a loopback Kestrel
server for request tests. To include the schema migration and reset tests against
disposable local ScyllaDB, run `CONUI_TEST_LOCAL_SCYLLA=1 CASSANDRA__HOSTS=127.0.0.1 dotnet test`
from `backend/`. This test creates and drops its own randomly named keyspace.

## Configuration

Every key below can be set via `appsettings*.json` or the matching environment variable (`__` for nesting, e.g. `CASSANDRA__HOSTS`). Booleans accept `true`/`false`. The `Environment Variable` column is the exact spelling a Kubernetes chart (or any other env-var-only deployment) needs to use - verified against each key's actual binding site in code, not just derived mechanically, since .NET's env var provider is case-insensitive but `docker-compose.yml`'s existing usage (the source of truth for the casing already running today) mixes `jwt__issuer`/`jwt__secret` (lowercase, matching the `jwt:issuer`/`jwt:secret` config keys) with `CASSANDRA__*`/`S3__*` (uppercase, matching those config keys).

| Key | Environment Variable | Purpose | Default |
| --- | --- | --- | --- |
| `ASPNETCORE_ENVIRONMENT` | `ASPNETCORE_ENVIRONMENT` | `Development` relaxes JWT-secret and CORS checks and enables Swagger; anything else is treated as production-like. | unset (→ Production) |
| `ASPNETCORE_URLS` | `ASPNETCORE_URLS` | Address(es) Kestrel listens on. | `http://+:8000` in the container |
| `jwt:issuer` / `jwt:secret` | `jwt__issuer` / `jwt__secret` | Signs and validates auth tokens. Outside Development the app **refuses to start** if `jwt:secret` is missing, shorter than 32 characters, or still the shipped placeholder. | placeholder in `appsettings.json` (Development only) |
| `ENABLE_DEV_AUTH` | `ENABLE_DEV_AUTH` | Enables `POST /api/auth/dev`. Also requires `ASPNETCORE_ENVIRONMENT=Development`; the endpoint is a 404 otherwise. | `false` |
| `GOOGLE_APPLICATION_CREDENTIALS` | `GOOGLE_APPLICATION_CREDENTIALS` | Path to a Firebase/Google service account JSON. When set (and the file exists), `POST /api/auth/firebase` verifies real tokens; otherwise it answers `503 sign_in_not_configured`. Read directly from the process environment (not through `IConfiguration`), so this is the one key that has no `appsettings*.json` equivalent. | unset |
| `Cors:AllowedOrigins` | `Cors__AllowedOrigins__0`, `Cors__AllowedOrigins__1`, ... | Array of allowed CORS origins - one env var per index, since `IConfiguration` binds arrays positionally; there is no single-variable/comma-separated form. Empty means no cross-origin access at all. In Development, `localhost`/`127.0.0.1`/`::1` on any port are also allowed (for `flutter run -d chrome`). | `[]` |
| `CASSANDRA:HOSTS` | `CASSANDRA__HOSTS` | Comma-separated Cassandra/Scylla contact points. | `localhost` (Development) |
| `CASSANDRA:KEYSPACE` | `CASSANDRA__KEYSPACE` | Keyspace name; created automatically if it doesn't exist (alphanumeric/underscore only). | `relationship_manager` (Development) |
| `CASSANDRA:USER` / `CASSANDRA:PASSWORD` | `CASSANDRA__USER` / `CASSANDRA__PASSWORD` | Cassandra credentials. | `cassandra`/`cassandra` (Development) |
| `CASSANDRA:REPLICATION_CLASS` / `CASSANDRA:REPLICATION_FACTOR` | `CASSANDRA__REPLICATION_CLASS` / `CASSANDRA__REPLICATION_FACTOR` | Replication used only when creating the keyspace. | `NetworkTopologyStrategy` with 3 replicas by default and 1 in Development |
| `CASSANDRA:TLS:CA_CERT_PATH` / `CERT_PATH` / `KEY_PATH` / `SERVER_NAME` | `CASSANDRA__TLS__CA_CERT_PATH` / `CASSANDRA__TLS__CERT_PATH` / `CASSANDRA__TLS__KEY_PATH` / `CASSANDRA__TLS__SERVER_NAME` | Per-service PEM client certificate (cert chain + private key) for Scylla. When any `CASSANDRA:TLS:*` key is present all four are required and take precedence over the `X509Certificate_*` keys below. The server must chain to `CA_CERT_PATH` only and carry `SERVER_NAME` (DNS SAN, or CN without SANs); a renewed client certificate is picked up for new connections. Client intermediates are added to the CurrentUser CA store, so `HOME` must be writable. | unset (falls back to `X509Certificate_*`) |
| `CASSANDRA:X509Certificate_PATHS` | `CASSANDRA__X509Certificate_PATHS` | Comma-separated PFX client certificate file(s) for TLS, used when `CASSANDRA:TLS` is absent. | unset (TLS off) |
| `CASSANDRA:X509Certificate_PASSWORD` | `CASSANDRA__X509Certificate_PASSWORD` | Password for the client certificate(s). Required if `X509Certificate_PATHS` is set. | - |
| `CASSANDRA:X509Certificate_VALIDATION_PATH` | `CASSANDRA__X509Certificate_VALIDATION_PATH` | Root CA certificate to pin server validation to, instead of the system trust store. | unset |
| `CASSANDRA:TLS_SERVER_NAME` | `CASSANDRA__TLS_SERVER_NAME` | Expected server certificate name when contact points are IP addresses. Certificate name and CA validation still apply. | unset (driver resolves host name) |
| `S3:ENDPOINT` / `S3:ACCESS_KEY` / `S3:SECRET_KEY` / `S3:BUCKET` | `S3__ENDPOINT` / `S3__ACCESS_KEY` / `S3__SECRET_KEY` / `S3__BUCKET` | S3-compatible blob storage. Provision the bucket before enabling S3; the app checks only that bucket and never lists or creates buckets. S3 is optional: if any of these is blank, or the bucket can't be reached, blob-related endpoints answer `503` instead of failing to start. | MinIO dev values (Development) |
| `S3:USE_PATH_STYLE` | `S3__USE_PATH_STYLE` | Path-style S3 addressing (needed for MinIO). | `true` |
| `Transcription:BaseUrl` | `Transcription__BaseUrl` | Upstream speech-to-text base URL. Empty disables the feature (`503 transcription_not_configured`). | unset |
| `Transcription:Api` | `Transcription__Api` | `asr-webservice` (onerahmet/openai-whisper-asr-webservice, used in production) or `openai` (`/audio/transcriptions`-compatible). | `asr-webservice` |
| `Transcription:Model` | `Transcription__Model` | Model name, `openai` protocol only. | `whisper-1` |
| `Transcription:ApiKey` | `Transcription__ApiKey` | Bearer token, `openai` protocol only. | unset |
| `Transcription:TimeoutSeconds` | `Transcription__TimeoutSeconds` | Upstream call timeout. | `60` |
| `Transcription:DefaultLanguage` | `Transcription__DefaultLanguage` | ISO 639-1 language used when a request doesn't specify one. Empty means auto-detect. | unset |
| `Transcription:MaxConcurrentPerUser` | `Transcription__MaxConcurrentPerUser` | Max transcription segments one user can have in flight at once (`429` beyond it). | `2` |
| `Transcription:MaxSegmentBytes` | `Transcription__MaxSegmentBytes` | Max size of one audio segment, enforced while the body is being streamed in (`413` beyond it). | `5242880` (5 MB) |

## Container image and deployment

Production runs a single container image, built from the root `Dockerfile`, that contains both
the compiled Flutter web app and the backend: the backend serves the web app from `wwwroot` and
answers `/api`/`/health` itself, all on one port. (`backend/RelationshipManager.Api/Dockerfile` is
a separate, backend-only image used by `docker-compose.yml` for local development - it is not
what ships to production.)

### Stages

1. `flutter-base` / `web` - installs the exact pinned Flutter SDK (see the version pin in the
   Dockerfile) and runs `flutter build web --release`. No API base URL is passed at build time:
   the web app is served from the same origin as the API in production, so it should fall back to
   relative (same-origin) requests when none is configured.
2. `build` - `dotnet restore` and `dotnet publish -c Release` of `backend/RelationshipManager.Api`.
3. `test` - runs `dotnet test` for `backend/RelationshipManager.sln` and `flutter test` for the
   app. Pull requests build this stage (see `.github/workflows/ci.yml`); it is not part of the
   final image, so a normal build never pays its cost.
4. Final stage - an ASP.NET Core 10 runtime image with the published backend and the web build
   copied into `/app/wwwroot`, running as a non-root user on port 8000.

### Building and running it locally the way production does

```bash
docker build -t relationship-manager:local .

docker run --rm --name relationship-manager \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --user 1654:1654 --tmpfs /tmp \
  -p 127.0.0.1:8000:8000 \
  -e ASPNETCORE_ENVIRONMENT=Production \
  -e Jwt__Secret=<a real secret, at least 32 characters> \
  -e Jwt__Issuer=https://con.coflnet.com \
  relationship-manager:local
```

This starts the API-only first production stage (no Cassandra/S3/transcription configured):
`/health` answers 200 immediately; `/health/ready` answers 503 until Cassandra is reachable and
configured (`CASSANDRA:HOSTS`, `CASSANDRA:KEYSPACE`, ...; see the Configuration table above); S3
and transcription stay optional (their endpoints answer 503 until configured). The image runs
correctly fully read-only, as a non-root user, with all capabilities dropped - no writable paths
were required for this baseline configuration in testing, though `/tmp` is still mounted above as
a defensive `emptyDir`-equivalent (loading a Cassandra client `.pfx` certificate, once configured,
can need a writable temp directory on Linux).

`jwt:secret` is the one setting the app refuses to start without outside Development: it must be
at least 32 characters and not the development placeholder.



While a user records a story, the client sends short audio segments (at speech pauses, with a six-second fallback; WAV PCM 16kHz mono is the primary case; `webm`/`ogg`/`mp4`/`mpeg` are also accepted) and the backend streams each one straight through to a speech-to-text upstream and returns the text - it is a pass-through, not a store.

Sentence cuts use the Silero v5 `VadIterator` from [vad 0.0.8](https://pub.dev/packages/vad/versions/0.0.8) (MIT, © 2024–2025 Keyur Maru). The model is copied unchanged from [upstream](https://github.com/keyur2maru/vad/tree/28bb26c734e1e5ef6a1c14a07dfcdb7452dcbf93)'s `companion-package/silero_vad_v5.onnx` into `flutter_app/assets/vad/`; SHA-256 is `2623a2953f6ff3d2c1e61740c6cdb7168133479b267dfef114a4a3cc5bdd788f`, with its upstream MIT license alongside it. The iterator consumes existing microphone PCM locally and ends an utterance after about 512ms of silence; segments have a one-second minimum to avoid excessive tiny uploads. Continuous speech uses the existing quiet-cut fallback. Every segment must contain locally detected speech before upload; silence is skipped, and audio that could not be classified stays saved for retry. The ASR webservice also receives `vad_filter=true` to filter nonspeech before transcription. The model and ONNX Runtime 1.31.1 web assets are self-hosted; inference does not send audio elsewhere. Original PCM stays intact, and device-local segment lengths and speech decisions are saved before submission so retries preserve their identities after restart. Record 7 remains the microphone capture dependency; only upstream's PCM iterator is imported, bypassing its Record 6 microphone handler.

* `GET /api/transcription/status` (public) → `{ "available": true|false, "usedSeconds": number, "remainingSeconds": number, "dailyLimitSeconds": 300|1200, "warningAfterSeconds": 180|null, "resetAt": "ISO UTC" }`, so the app can check availability and remaining transcription time when recording is requested.
* `POST /api/transcription/segment` (public; optional Bearer authentication), body = raw audio bytes, `Content-Type: audio/wav`, optional `?language=xx` (two-letter ISO 639-1) → `{ "text": "..." }`.

Every request requires `recordingId=<UUID>&segment=<0..4095>` and valid PCM WAV audio. Guests share five transcription minutes per effective client IP per UTC day; signed-in users receive twenty minutes per account per UTC day. Live and stored-recording recognition send only VAD-positive audio segments; wholly silent segments do not consume time. The server verifies submitted WAV duration rather than trusting client duration claims. Original recordings are retained in full, including silence and any audio not transcribed. There is no guest one-minute wall-clock cap or three-recording limit.

Cassandra compare-and-set reservations enforce the cumulative budget across replicas. Successful transcription commits duration; failed/cancelled requests release it. Retries preserve segment identity and do not charge again; changed bytes under the same identity are rejected. Pending reservations expire after five minutes for crash recovery, and each actor has a generous 4,096-distinct-segment daily safeguard against tiny-upload ledger growth. An invalid Bearer token returns 401 rather than falling back to guest access. Status and successful segment responses expose `usedSeconds`, `remainingSeconds`, `dailyLimitSeconds`, `warningAfterSeconds`, and `resetAt`; successful segment responses also contain `text`.

No quota copy appears on a fresh recording screen. After more than 180 committed transcription seconds, guests see a warning with an optional sign-in action. That action stops capture and saves the local story/audio before authentication. Hard quota responses retain original audio for later retry. The day resets at 00:00 UTC.

Audio and transcript text are never persisted on the server or included in logs. Anonymous successful results may remain in bounded volatile memory for 15 minutes to answer retries without repeating upstream recognition. Cassandra retains only a hashed IP-or-account/day key and recording/segment IDs, hashes, durations and retry metadata, with a two-day TTL. Client audio and photos remain local and are included in backups.

`ReverseProxy:KnownProxies` (indexed environment variables `ReverseProxy__KnownProxies__0`, etc.) must name only trusted ingress peers. The application accepts one overwritten `X-Forwarded-For` hop from those peers; without a configured list, it trusts no forwarding header. Fleet pins the verified nginx node and Cilium host addresses. Update this exact list if ingress node routing changes.

Error responses (all `{ "slug": "...", "message": "..." }`): `503 transcription_not_configured` (no `Transcription:BaseUrl`), `415` unsupported content type (PCM WAV is required), `400 invalid_language`, `429 too_many_requests` (per-user concurrency), `413 segment_too_large`, `502 transcription_failed` (upstream error or timeout), `429 anonymous_daily_limit` (sign in or wait until the next UTC day), `429 transcription_daily_limit` (signed-in daily allowance), `429 recording_segment_limit` (daily request-cardinality safeguard), and `503 recording_quota_unavailable` (retry later or sign in).

## Project Structure

* `/backend/RelationshipManager.Api/` - Source code for the REST backend.
  * `Controllers/` - Auth, Sync, Transcription and health API endpoints.
  * `Services/` - S3, sync, and transcription service logic.
  * `Data/` - Cassandra session/keyspace handling and the per-table stores (`IUserStore`, `ISyncStore`), kept behind interfaces so tests can substitute in-memory fakes.
  * `Auth/` - JWT issuing and Firebase token verification.
  * `Errors/` - The uniform `{slug, message}` error shape.
  * `Http/` - Small HTTP plumbing (e.g. the request-body size limiter used by transcription).
* `/backend/RelationshipManager.Api.Tests/` - NUnit test project; see "Running the Backend Tests" above.
* `/flutter_app/` - Source code for the Flutter mobile/web client.
  * `lib/models/` - Domain logic and classes (Events, Persons, Places, etc.).
  * `lib/screens/` - UI feature views.
  * `lib/services/` - Sub-services managing DB, Sync, Encryption, and HTTP routing.
* `docker-compose.yml` - Defines the orchestration of ScyllaDB, MinIO, and the API.

### Sign-in through ZITADEL

Setting `Oidc:Issuer` to `https://auth.coflnet.com` selects ZITADEL; every other
issuer keeps the Keycloak behaviour. ZITADEL also requires, or startup fails:

| Setting | Value |
| --- | --- |
| `Oidc:ClientId` | browser client, redirect `https://con.coflnet.com/` |
| `Oidc:NativeClientId` | mobile client, redirect `com.coflnet.con:/oauthredirect` |
| `Oidc:Audience` | numeric project ID |
| `Oidc:OrganizationId` | numeric organization ID |
| `Oidc:GoogleProviderId` | optional numeric ID of the Google provider; "Continue with Google" then goes straight to Google |

Remove `Oidc:IssuerMigrationStartedAt` at the same time. Both clients must issue
JWT access tokens. The API reads name and verified email from UserInfo. ZITADEL
logins create new users; Keycloak accounts stay stored but are never linked.
App versions without ZITADEL support cannot sign in after the switch.
A rollback to Keycloak must restore `Oidc:IssuerMigrationStartedAt` and
`Oidc:MaxAccessTokenLifetimeSeconds` with their original values. Otherwise
existing users get new, empty accounts.

### Explicit shared-issuer cutover

The existing authority remains configured until reviewed activation. Changing
`Oidc:Issuer` to `https://auth.coflnet.com/auth/realms/con` requires the recorded
UTC `Oidc:IssuerMigrationStartedAt` and verified
`Oidc:MaxAccessTokenLifetimeSeconds`. Only the exact old issuer is additionally
accepted during `start <= now < start + lifetime + 600 seconds`; signature,
audience, expiry, authorized party and verified subject remain mandatory.
Discovery itself must report the exact active issuer. Old tokens must verify
against retained keys from that trusted active discovery endpoint.

Keep these recorded migration settings after old-token acceptance expires. The
old issuer remains the permanent Cassandra account namespace, retaining user IDs
and encryption salts. Equal email addresses never join accounts. A different
existing old/new account for the same verified subject returns 409 without
updating either account. New logins still resolve the canonical account after
the compatibility deadline.

Con bounds machine completion (token exchange, API acceptance and account
verification) with one eight-second deadline, abortable web requests and no HTTP
redirect/code/refresh replay. Native AppAuth separates the human authorization
wait from token completion and passes the SDK nonce and PKCE verifier to its
one-use exchange. The plugin does not expose a native socket-abort API: a timed
out SDK request may finish internally, but its late result is never adopted or
replayed. Origin outage responses are separately bounded by the shared auth edge.
No physical Android/iOS interruption is claimed by the offline SDK tests.

Transient sign-in failure offers a manual retry in two minutes in DE/EN and
keeps local stories, pending changes, previous identity and encryption salt.
Logout clears local app credentials without waiting for an unreachable identity
provider. Tests cover real signed JWT migration/collision/expiry, stored-profile
and queue preservation, native nonce/verifier handoff and eight-second abort.
The real shared-Keycloak and rolling-node browser rehearsals remain deployment
gates rather than mocked-test deployment claims.

Repeat the local browser matrix after serving the built app on loopback:

```sh
PLAYWRIGHT_MODULE=/path/to/playwright/module node flutter_app/test/browser/auth_outage.cjs
```

`AUTH_TEST_BASE` selects the loopback build; `AUTH_TEST_OUTPUT` selects the
report directory. DE/EN desktop/mobile at 200% zoom use mocked auth responses;
requests outside the local build are blocked.

### Sync keys and backups

To add another device, sign in to the **same account** on both. On the
unlocked device open **Settings → Sharing & sync → Add device → Show pairing code**.
Choose **Scan QR code** there on the new device, or copy and paste the
pairing code. Compare the eight digits on both screens. Only send the key
if both devices are yours and the numbers match. Select **Sync now** on the
new device. A pairing works once and expires after five minutes. If you
cancel or lose the connection, start again with a fresh code.

If you open your own story invitation, choose **Add device** in the sender’s
invitation window and scan the new pairing code on the receiving device.
Only the device pairing code can be used to transfer a sync key.

Pairing gives a device access to all synced data. To invite someone with
their own account, choose **Invite someone** under **Sharing & sync**.
Show the QR code, share the link, or enter their email address. Sending by
email restricts that same invitation to the specified address. Recipients can
open the link directly or choose **Accept invitation** to scan the QR code
or paste the link. They then request access for you to approve.
Keep invitation links private. Camera access
is requested when scanning, and web scanning needs HTTPS or localhost.

```text
Sign in → check account and key
  First sync or matching device key → sync
  Missing or changed key → pair a device, use your password or restore a backup → sync
                         → forgot password → save encrypted cloud ZIP → type RESET
                           → upload this device with a new key → offer password recovery
```

The first device to sync an empty account generates a random key and stores it
locally. Signing out keeps the key on that device. Clearing app or browser data
can remove it. In Settings, you can optionally save a password-encrypted copy
of the key in your account for use on another device. Con never sends the
password to the server.

Create a backup while signed in with the key available. A plain ZIP contains
readable stories and the sync key in `sync-key.json`. Keep it private or choose
file encryption to create a password-protected `.conbackup` file. File
encryption and account key recovery are independent. Restore the file on the
new device and sync using the same account.

Earlier versions derived the key from a separate encryption password each
session. Enter it once to verify existing data and save the key locally. Old
ZIP files can recover their contents but contain no sync key. Without the
original password or a saved key, the server cannot recover encrypted stories.

**Forgot password? Start new sync** downloads the encrypted cloud archive before
you can confirm deletion. Keep that ZIP. If you later find the old password or
key, choose **Settings → Restore from backup**. Con can use a matching key still
on the device, or you can paste the `key` value from an old `sync-key.json`.
Restore merges live records, keeps newer local edits and checks recording bytes.
Choose **Sync now** to upload restored stories with the current key.

Reset requires a complete archive of current sync objects. If the account has
encrypted sharing keys or live shared records, Con keeps the current key to
protect access. Pair an unlocked device or restore a backup containing the key.

Reset removes the previous cloud sync history and sync objects. Uploads already
authorized for the old location can still finish for up to 15 minutes, but they
cannot be added to the new sync. Shared attachments are kept separately. Stories
and recordings on this device stay here and are queued for upload, including
those synced earlier. A device with the previous key pauses until you unlock
again or start over. If a cloud change arrives after export, download a fresh
archive and confirm again. Removing password recovery also requires an archive.
In a browser, check that the ZIP reached your downloads before confirming.
The browser holds the ZIP in memory and only reports that the download started.

The authenticated `GET /api/sync/key/export?language=de` streams a ZIP with
English and German recovery instructions (`en` for English only), key metadata,
the sync log, current object references and the original encrypted blobs and
packs. A signed receipt at the end binds the export to the account and snapshot.
`POST /api/sync/key/reset` checks that receipt and the previous fingerprint,
then atomically installs the fresh fingerprint in a separate storage namespace.
Interrupted cleanup resumes before sync can use the new key. The server never
receives the password or the plaintext key.

Update all devices before starting sync on an empty account. The server stores
the account's key fingerprint and checks the `X-Con-Sync-Key` header on
encrypted writes. A client without the header can continue writing only to an
existing password-based account. On a shared device, switching accounts pauses
sync until you confirm that the local data may be synced to the new account.
After a reset, sync reads also require the current fingerprint. Update older
clients if they receive `409 sync_key_conflict` while reconnecting.

### Packed encrypted synchronization

Sync collapses queued edits to each person, place, object or connection into one
upload of its latest captured snapshot. With `Sync:PackingEnabled=true`, clients
discover support in the existing updates response and send up to 128 records or
4 MiB of ciphertext per request. The server stores these independently encrypted
records in one immutable S3 object. Downloads group records from the same pack
into one storage read and return them in bounded batches. Oversized records use
the existing individual upload/download path. Events remain monthly blobs and
recordings retain their resumable 1 MiB v1 chunks.

Packing uses the existing encryption format and sync tables. Older clients
receive short-lived URLs for their exact encrypted slice; these URLs require a
canonical HTTP(S) origin in `jwt:issuer` and use a separate capability signature
derived from the existing JWT secret. They cannot authenticate as application
JWTs. Ordinary commits cannot supply pack references or another user's keys.

Packed writes default to off. First deploy this compatible reader to every
replica, then enable `Sync__PackingEnabled` through Fleet. Disabling the flag
stops new packed writes but continues reading existing packs. After activation,
rollbacks must retain a pack-capable backend; pre-packing releases cannot read
these objects. Capability-free servers continue using the legacy protocol.

Publication retains the existing per-record commit semantics: a failed batch can
commit a prefix. The client keeps all affected pending rows for retry, and only
acknowledges captured rows after the final index commit succeeds. Edits made
during an upload remain pending. Physical packs reduce S3 writes and client HTTP
requests; logical records still retain their separate database commits. Existing per-record
last-writer behavior and storage retention are unchanged; superseded packs are not
automatically compacted or garbage-collected.

### Transcription and Dia corrections

Con's recording client sends audio to its own `/api/transcription/segment` API,
which retains authentication, anonymous allowance and concurrency checks.
With `Transcription:Api=asr-webservice`, optional `Transcription:DialectBaseUrl`
selects Dia's `/api/Dialect/transcribe` GPU worker queue for German (`de`).
Other languages and automatic detection retain `Transcription:BaseUrl`.
Fleet configures the internal Dia service and exact Con-to-Tab TCP8000 policies;
ordinary transcription does not submit training contributions.

Recordings offer “Correct a sentence for Dia” both after capture and in saved
stories. Selecting a wrong word in the story also opens its sentence with that
exact word selected. The editor changes only this sentence; matching original
audio and unchanged neighboring transcript context stay together for training.
Older recordings are automatically re-transcribed through Con's normal speech
API and allowances; detected byte/time boundaries are saved for future reuse.
Cancellation or failed detection never saves partial boundaries. Existing audio
and story text are preserved.

Original segment text is saved with its byte boundaries as recognition completes,
including before a crash. Corrections reuse these marks without another speech
request; retries recognize only missing segments. Available earlier transcript
text supplies bounded Whisper context without serializing live requests.

The dialect region uses the story's selected map location when available.
For stories without a place, it uses the current device location if permission
has already been granted. Postcode and country remain editable, and previous
submissions do not carry over to other corrections.
Users explicitly agree to Dia's current training terms before contributing
anonymously. Clips are capped at 20 seconds so base64 JSON fits Dia's 1MiB public
gateway. Dia's recording reference is shown for deletion requests; the local
device proof and consent receipt persist.

### Story sharing preview

Use **Settings → Sharing & sync** to invite up to 49 people, approve requests,
manage recipients and story selections, or find stories shared with you.
Invitees sign in with a verified email and unlock personal sync. Link and QR
invites keep the secret in the URL fragment. Account-encrypted sharing keys and
search rules sync across devices. New invitations share the owner’s current and
future stories, including their recordings and photos. The recipient can check
**Also share my stories** on acceptance or enable it later in Settings. Each
direction has its own exclusions and can be revoked independently. Received
stories show their owner and are read-only. **Add a perspective** opens the
regular recorder and saves the response in the speaker’s own collection.

Without an SMTP relay, the email action opens a draft in the sender’s email app.
Configure `Sharing__Smtp__Host` and `Sharing__Smtp__From` to send directly.
Optional settings include `Sharing__Smtp__Port` (587),
`Sharing__Smtp__UseTls` (true), `Sharing__Smtp__Username`,
`Sharing__Smtp__Password`, and `Sharing__PublicOrigin`
(`https://con.coflnet.com`). The relay receives the full invitation URL.
Enable the existing S3 configuration for encrypted photos and recordings.
The preview records Premium interest without billing. See the
[sharing and sync plan](docs/sharing-and-sync-plan.md) for later phases.

Shared updates use owner generations to refresh changed entries without relying
on timestamps. Private monthly packs still carry their owner’s complete stories
for compatibility with older clients. Shared stories use separate encrypted
records and never expose the monthly pack to recipients.
