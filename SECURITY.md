# Security

## What Swiftology protects

- **NAS credentials** (the Drive session, and the DSM account used to recover deleted items) are stored in the macOS
  Keychain, never in files or logs.
- **The NAS certificate** is trusted on first use: Swiftology shows its SHA-256 fingerprint and sends the password only
  after you accept it. Later connections, Drive (port 6690) and DSM (port 5001), are pinned to that fingerprint; a changed
  certificate is refused until you accept the new one.
- **Network**: Swiftology talks only to the NAS you configure. It has no telemetry, analytics or update check.
- **Your files**: the engine never writes NAS-only content to the Mac, writes on the NAS only inside each backup's
  folder, and asks before deleting or overwriting more than the backup's threshold. Restores write only inside the
  backup's folder, after your confirmation.

## Reporting a vulnerability

Report it privately through GitHub's **Report a vulnerability** button on the
[Security tab](https://github.com/ParalaXEngineering/swiftology/security) of this repository. Do not open a public issue.
Include the Swiftology version, the macOS, DSM and Drive Server versions, and the steps to reproduce.
