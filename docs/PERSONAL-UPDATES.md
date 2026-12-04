# Personal app updates

This app checks `Shlok-gupta08/vorssaint-utils` for app updates. It checks on
launch, every five minutes, and when Settings opens if the last check is over
a minute old. Automatic checks also download an available update. The bottom
of the Settings sidebar shows download progress and **Install & Relaunch**.
Installation always requires that button or the existing update confirmation.

App installations read the public static feed at
`https://raw.githubusercontent.com/Shlok-gupta08/vorssaint-utils/updates/releases.json`.
They do not call the GitHub Releases API, so shared-IP API rate limits cannot
block routine checks and no GitHub token is needed in the app. ETags avoid
downloading unchanged feeds. Temporary 403/429 responses respect retry times.

`.github/workflows/personal-updates.yml` is the single automatic pipeline for
pushes to `main`, and can also run manually from Actions. It runs the test
suite, builds separate Release and Developer apps, and publishes both DMGs
together. Source-only pushes cannot be installed until the workflow finishes
publishing its release. Until the first successful publication, there is no
downloadable update for the app to offer.

`main` is the publishing branch. Other source branches are saved work and do
not start push builds. The separate compatibility CI runs for pull requests
or manually; Build & Release DMG runs only for version tags or manually.
This avoids rebuilding the same source through three workflows on two branches.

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

CI builds do not use upstream's Apple signing identity. Without a consistent
signing certificate, macOS privacy permissions can require granting again
after a CI update even though settings are retained. To preserve those grants
across machines, configure a stable signing identity for this repository's workflow.
