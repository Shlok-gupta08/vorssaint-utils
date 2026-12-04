# Personal app updates

This fork checks `Shlok-gupta08/vorssaint-utils` for app updates. It checks on
launch, every five minutes, and when Settings opens if the last check is over
a minute old. Automatic checks also download an available update. The bottom
of the Settings sidebar shows download progress and **Install & Relaunch**.
Installation always requires that button or the existing update confirmation.

After this workflow is pushed, enable GitHub Actions for the fork if GitHub
has disabled them. `.github/workflows/personal-updates.yml` runs on pushes to
`main` and `dev/combined-features`, or manually from Actions. It runs the test
suite, builds separate Release and Developer apps, and publishes both DMGs
together. Source-only pushes cannot be installed until the workflow finishes
publishing its release. Until the first successful publication, there is no
downloadable update for the app to offer.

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
across machines, configure a stable signing identity for the fork's workflow.
