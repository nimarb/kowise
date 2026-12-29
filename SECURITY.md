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
