# Releasing hottest

Pushing a tag like `v0.3.0` releases hottest.
[`.github/workflows/release.yml`](.github/workflows/release.yml) then does the rest:
- It builds the native executables for macOS, Linux and Windows, and runs a package's tests with each.
- It publishes them with `install.sh` and `install.ps1` as a GitHub release.
- It publishes the package to [pub.dev](https://pub.dev/packages/hottest).
- It installs the release the way the README says, on every platform.

## Steps

1. On an up-to-date `main`, set the version in `pubspec.yaml`.
2. Run `dart run tool/embed_sources.dart`, which writes the version into `lib/src/embedded_sources.dart` for `hottest --version`.
3. In `CHANGELOG.md`, rename `## Unreleased` to `## 0.3.0`, and keep each entry short.
   pub.dev keeps a version's changelog as it was published, so it cannot be fixed later.
4. Commit the three files as "Release 0.3.0", then tag and push:
   ```sh
   git tag -s v0.3.0 -m "hottest 0.3.0"
   git push origin main v0.3.0
   ```
5. Watch the [Release workflow](https://github.com/passsy/hottest/actions/workflows/release.yml) finish.
   If it fails, `gh run rerun <run-id> --failed` reruns only the jobs that failed. Use it once the cause is fixed outside the repo.

The workflow refuses a tag that is not the version in `pubspec.yaml`, and an outdated `embedded_sources.dart`.
Running the workflow by hand builds and tests the executables without releasing anything.

## pub.dev

pub.dev trusts the workflow's GitHub OIDC token, so no secret is needed.
That relies on the [admin page](https://pub.dev/packages/hottest/admin) having "Enable publishing from `push` events" ticked for `passsy/hottest`, with the tag pattern `v{{version}}`.
Without it, the `publish` job fails while the GitHub release succeeds. Tick it, then rerun the failed job.

The `publish` job skips a version that pub.dev already has.
