# Personal app updates

This app checks `Shlok-gupta08/vorssaint-utils` for app updates. It checks on
launch, every hour, and when Settings opens if the last check is over an hour
old. Background checks retry transient offline or network failures up to three
times silently (15 s, 45 s, 2 min) and otherwise ignore them without showing
errors to the user. Automatic checks also download an available update. The
bottom of the Settings sidebar shows download progress and **Install & Relaunch**.
Installation always requires that button or the existing update confirmation.

App installations read the public static feed at
`https://raw.githubusercontent.com/Shlok-gupta08/vorssaint-utils/updates/releases.json`.
They do not call the GitHub Releases API, so shared-IP API rate limits cannot
block routine checks and no GitHub token is needed in the app. ETags avoid
downloading unchanged feeds. Temporary 403/429 responses respect retry times.

`.github/workflows/personal-updates.yml` is the single automatic build pipeline.
On `main`, it runs the test suite, builds separate Release and Developer apps,
and publishes both DMGs together. Source-only pushes cannot be installed until the workflow finishes
publishing its release. Until the first successful publication, there is no
downloadable update for the app to offer.

## Release and testing branches

| Branch | Purpose | Automation |
| --- | --- | --- |
| `main` | Approved changes distributed to users | Tests, both app variants, verified artifacts, release and update feed |
| `develop` | Next changes being tested | Tests and a Developer DMG artifact; no user release or feed update |
| `feature/...`, `test/...`, `fix/...` | Temporary work based on `develop` | Checks when a pull request targets `develop` or `main` |
| `updates` | Generated public update feed | Maintained by the publishing job; never a source branch |

Start temporary work from `develop`. Open a pull request into `develop` when
ready for integration, and install its Developer DMG artifact or build locally
for testing. Artifacts are available on the Actions run for seven days.
After testing and user approval, open a pull request from `develop` to `main`.
That pull request checks both app variants. Merging it starts the user update
pipeline. A test push or pull request never publishes an update.

`main` requires a pull request and the `Validate & package` check, including for
admins. No second reviewer is required for solo maintenance. Force pushes and
branch deletion are disabled. The `production-updates` environment permits
only `main`, and only the publish job receives release write access.

The workflow can also run manually: selecting `develop` produces a test build;
selecting `main` publishes an approved build. Compatibility CI is manual only.
Package DMG is available for manual packaging, without publishing. These
workflows do not duplicate normal branch push tests.

## Verified installation

After publishing both assets, the workflow runs `Tools/publish-update-feed.py`.
This reads GitHub's release metadata using the workflow token and updates only
the separate `updates` branch. Draft releases, incomplete asset pairs, invalid
digests, and downloads outside this repository are excluded. The workflow
requires its new release to appear in the verified feed before reporting success.

Each release is tagged `v<version>+build.<UTC timestamp>`. The timestamp is also
the app's `CFBundleVersion`, so changes are offered even if the short version
has not changed. A Developer installation receives `Vorssaint-Developer.dmg`;
a Release installation receives `Vorssaint.dmg`.

The updater requires the GitHub asset's SHA-256 digest and verifies it before
mounting. It verifies the staged app's signature integrity, bundle identifier,
version, and build number, then replaces the app at its current path. A failed
copy or swap keeps or restores the previous app. Settings, enrollment data,
and Keychain items remain in their existing domains; an automatic settings
snapshot is saved before the installer starts.

Published `main` builds are signed in the protected `production-updates`
environment using the repository's stable `Vorssaint Utils Signing` identity
(`VORSSAINT_SIGNING_P12_BASE64` / `VORSSAINT_SIGNING_P12_PASSWORD`) so macOS
privacy permissions (Accessibility, Screen Recording, Camera, Microphone) stay
intact across updates for both Developer and Release installations. Development
and pull-request jobs never receive the signing key.

For public distribution, use a dedicated Apple Developer ID Application
certificate, notarize and staple releases, and keep that private key in a
protected release environment available only to approved `main` builds.
Development and pull-request jobs must not receive the production key. Keep
the local development key on the development Mac. Use signed update metadata
and verify the expected publisher before installation; a hash obtained from
the same release feed is an integrity check, not an independent publisher signature.
Public release signing and notarization require the maintainer's Apple
Developer credentials; they are not configured by the branch setup alone.

Background Antigravity identity reads suppress Keychain UI. Metadata timestamps
detect account switches immediately while the active Antigravity email is read
directly from `agy`'s per-run log without requesting Keychain access.

## Face Unlock credential storage

The app database uses a random 256-bit unlock secret stored in macOS Keychain,
with explicit trust for the app's signed identity. Application Support contains
no master secret or material from which it can be reconstructed. A readable
legacy Face Unlock credential can be copied without rewriting its permissions;
the original remains available during migration. Background and lock-screen
reads suppress all Keychain UI. Explicit Settings authorization may still need
macOS approval, particularly for self-signed builds. Zero prompts across every
future update cannot be promised without the platform's signing requirements.
