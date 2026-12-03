# Release packaging

The release scripts build, smoke-test, and upload Linux release artifacts with
the bundled daemon, CLI, web client, and helpers. This directory contains these
scripts and launchers:

- [`build.sh`](build.sh) accepts an optional version, runs
  [`inside.sh`](inside.sh) in a container, and writes AppImage, deb, rpm, and
  Arch packages under `build/release/<version>`.
- [`smoke.sh`](smoke.sh) accepts an artifact and container image, installs the
  artifact, and checks CLI and daemon startup and shutdown.
- [`upload.sh`](upload.sh) accepts a release name and artifact paths and uploads
  them with `SHA256SUMS` using the configured S3 credentials.
- [`albedo-daemon`](albedo-daemon), [`packages/albedo`](packages/albedo), and
  [`appimage/AppRun`](appimage/AppRun) are the shipped launchers.

See [the release reference](../robot-docs/release.md).
