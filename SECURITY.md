# Security

Security is absolutely crucial to me. Please reach out if you notice anything!

Report suspected issues through [GitHub private vulnerability reporting](https://github.com/nimarb/kowise/security/advisories/new). Include the KOWise version, KOReader build, device and steps using synthetic data. Omit tokens, signed URLs, personal documents, exports, screenshots of private material and live databases. Revoke any disclosed token through Readwise.

## On your device

- KOWise stores your Readwise token in plain text in `settings/kowise.json`. Prefer entering it in the plugin. File permissions depend on the device and filesystem. Treat anyone with storage access as able to read the token, offline library and notes.
- Sync uploads local edits and highlights by default. Reading position is opt-in. Replacing an existing token through KOWise switches profiles and disables uploads. If you edit JSON directly, review both sync settings yourself.
- External downloads are enabled by default. Image servers and publishers may see your IP address and infer what you read. Turn off **Allow external downloads** to skip images, covers and publisher PDF fallback. Reader-provided original PDF and EPUB URLs can still use third-party storage. Use **Airplane mode** to block all KOWise requests.
- Only download documents you trust. Keep KOReader updated. File type and size checks cannot ensure a PDF, EPUB or image is safe to open.

## Releases

Get the ZIP and checksum from the same [GitHub release](https://github.com/nimarb/kowise/releases). In the download directory, run `shasum -a 256 -c kowise.koplugin.zip.sha256` on macOS or `sha256sum -c kowise.koplugin.zip.sha256` on Linux. Stop if the check fails. The checksum detects corruption. It relies on the integrity of the release page.

The first manual ZIP installs the trusted loader and Ed25519 public key. If you have GitHub CLI you can also check the [immutable release attestation](https://cli.github.com/manual/gh_release_verify-asset) with `gh release verify-asset v1.2.0 kowise.koplugin.zip --repo nimarb/kowise`, substituting your actual tag.

**On-device updates** use a separate credential-free HTTPS request to GitHub and its release asset host. GitHub sees your IP address and KOWise version. KOWise checks the signature over the header, updater and app before compiling Lua. Checks run only when you request them.

KOWise installs only compatible releases newer than the installed version. It remembers no declined or failed offers. For example, if you skip 1.3.0 while running 1.2.0, you could still be offered a signed 1.2.1. A host can withhold the newest release.

The signing key lives in the protected GitHub `release` environment with a private maintainer backup. Someone who can approve malicious signing workflows, change the environment protections, or read the backup could publish trusted code. Plugins run with KOReader’s permissions, including access to the Readwise token. Local storage access, another malicious plugin or an untrusted initial ZIP can bypass the loader.

### Recovery

If a download fails, the current app keeps running. If KOWise reports an uncertain write, the update may already be pending. Restart KOReader and check the version in the Kowise menu. If KOReader crashes while starting a new version, restart it again. The previous version loads without a rollback notice if initialization never finished. Recovery cannot detect bugs that appear after startup.

If `update.current` is missing or fails verification, KOWise stops before opening the library, even if an update is waiting. Close KOReader, preserve any unimported starter token, then replace just `plugins/kowise.koplugin/` with a fresh, verified release directory. Merging folders can reset the installed version and leave stale updates behind. Keep `settings/kowise.json`, `settings/kowise/` and `kowise-library/` intact. Use the same or a newer compatible release. Never restore an old catalog over unsynced edits.

If a signing key is compromised, stop releases and revoke the environment secret. Notify users independently and distribute a trusted replacement loader and public key by manual install. A signature made with the compromised key cannot establish a replacement key’s authenticity.
