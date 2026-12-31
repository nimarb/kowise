# Developing Kowise

[User guide](README.md) | [Security](SECURITY.md) | [Releases](#releases)

[main.lua](kowise.koplugin/main.lua) selects the app at startup. [app.lua](kowise.koplugin/app.lua) handles KOReader events and connects the active profile to the library. The [Lua modules](kowise.koplugin/kowise/) implement browsing, SQLite storage, transfers, article conversion and sync. The Kindle runs the Lua plugin inside KOReader. Development tools stay on your computer.

## Build

Run commands from the repository root. Packaging needs Python 3.9+ and either `shasum` or `sha256sum`.

```sh
./build.sh
```

[build.sh](build.sh) runs [the packager](scripts/package.py) with Python 3, verifies the SHA-256 checksum and writes `dist/kowise.koplugin.zip` and its `.sha256` file. The archive contains the listed Lua files, [LICENSE](LICENSE), [NOTICE](NOTICE) and a token-only `kowise.koplugin/kowise.json`. The packager validates the placeholder in the [full settings example](kowise.json.example) and copies only the token so device defaults apply. Add new plugin modules to the packager's allowlist and test the extracted archive before installing. Keep local credentials, profiles and generated packages out of Git.

## Database migrations

[migrations.lua](kowise.koplugin/kowise/migrations.lua) declares the current schema version in `current`. Each numbered SQL block brings the catalog to that version. SQLite stores the installed version in `PRAGMA user_version`.

[db.lua](kowise.koplugin/kowise/db.lua) applies pending migrations in order when the catalog opens. A fresh catalog starts at version 0. The SQL and version update commit together. If a step fails, the catalog stays at its previous version and the next open retries the upgrade. A newer catalog requires a newer plugin.

**Migrations are forward-only.** Append the next numbered SQL block and increment `current`. Keep transaction statements and version updates in the runner. Never change a released migration or add a down migration. Ship fixes in a new migration.

## Releases

Everything runs on GitHub. No local signing command or secret input is needed.

Every PR targeting `main` must pass **Test packaged plugin** against the latest base. Resolve review threads before merging. The repository has one maintainer, so a separate approving PR review is optional. Review changes to the workflow, build scripts and test harness before approving a fork run or merging a PR.

1. Update the version in [the plugin metadata](kowise.koplugin/_meta.lua) in a PR. Let CI pass and merge it.
2. Open [Actions → Test and release](https://github.com/nimarb/kowise/actions/workflows/ci.yml), choose **Run workflow** on `main`. The workflow takes the tag from the rebuilt payload, which uses the packaged `_meta.lua` version. For example, `1.2.0` becomes `v1.2.0`.
3. Check the tag in the **Publish** job name, the commit and the artifact before approving. Within seven days, `nimarb` can select **Review deployments**, choose **release** and **Approve and deploy**. Reject unexpected requests.
4. Verify the ZIP, SHA-256 file and `kowise.update` on the [release page](https://github.com/nimarb/kowise/releases). Published assets are [immutable](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases). Ship corrections under a new version.

The [workflow](.github/workflows/ci.yml) tests the USB ZIP and app payload using a disposable test key. A second read-only runner checks out the same commit and runs only the packager. Both jobs hash the same list of SHA-256 checksums for the ZIP and payload. The second job uploads its build only if the fingerprints match. The approved signing job checks that fingerprint, the merged PR and the current `main` tip again. Only that job gets write access. If `main` advances, start a new run. If publication fails after tag creation, retry only at the same commit and check for a leftover draft first.

The GitHub `release` [environment](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments) must stay restricted to the `main` branch with `nimarb` as required reviewer and admin bypass disabled. Self-review is enabled so the sole maintainer can approve a manual run. These controls cover this workflow. Use it for every release and keep repository write access limited, since direct manual release creation is separate.

The environment secret `KOWISE_UPDATE_KEY` contains the base64-encoded PKCS#8 DER Ed25519 private key. The local `.env-sec` backup is an unencrypted owner-only file. Keep it private, outside commits, logs, artifacts and synced folders. Never run untrusted code in a checkout with the backup present. The repository contains only the 32-byte public key as hex in `kowise.koplugin/update.pub`. Only the signing step receives the secret. It signs the payload through OpenSSL, verifies against the public key in the tested ZIP, and creates the signed asset. The privileged job does not check out the repo or execute the app. Review changes to **all workflows** before approving a deployment. Any approved workflow targeting this environment could use the key.

### Update format and compatibility

[The packager](scripts/package.py) builds `kowise.payload` from the ZIP. The release job prepends a 64-byte Ed25519 signature. The signed file is limited to 1 MiB. The payload starts with the stable channel, loader format 1, catalog schema 3, minimum KOReader version and release tag. The Lua source that follows returns the [updater](kowise.koplugin/updater.lua) and a function that starts the app. Only the chosen app registers modules in `package.preload`.

1. [The bootstrap](kowise.koplugin/bootstrap.lua) reads `update.current`. A fresh ZIP contains the marker `base` and runs the bundled files. After an update, this file holds the signed release. The bootstrap verifies it before compiling any Lua.
2. The installed updater checks the download against the installed version. **Install** writes the approved bytes to `update.pending` through a temporary file.
3. On restart, the installed updater renames `update.pending` to `update.starting`, flushes the directory and verifies the file again. It then starts the new app with its own updater.
4. After initialization, the new updater checks the file digest and renames `update.starting` to `update.current`. A crash before this rename leaves the previous version selected. Startup ignores leftover `update.starting` files.

Users may skip releases. Keep settings, catalog data, pending transfers and unsynced edits compatible. Review the packager and workflow checks before changing the schema. Changes to `main.lua`, `bootstrap.lua`, `update.pub` or the static `_meta.lua` require a manual install. The KOWise menu shows the running version from the signed header after an update.

## Mac preview

Install a macOS [KOReader build](https://github.com/koreader/koreader/releases/tag/ota) in `.preview/KOReader.app` or `/Applications/KOReader.app`. Alternatively, set `KOREADER_APP` to the app path. The preview was tested on Apple Silicon with `v2026.07.2-411-g0fddd7f`.

```sh
./preview.command
./preview.command --fresh
```

The launcher rebuilds the ZIP and extracts it into an isolated KOReader profile. The first command reuses `.preview/profile-v1/`. The second creates a separate profile. [The preview patch](scripts/preview.lua) seeds 14 fictional articles and disables account access.

1. Open **The last train to the coast**. Its source contains oversized red text and an undersized heading. Check that the body size is consistent, then turn pages and highlight a passage.
2. Use **Navigation → Kowise → Edit tags → Search tags**. Type part of a tag in the inline field and check that results update as you type. Select a result, clear the search and check that selected tags appear first. Tap **Done** and reopen the menu to **Mark as read**. Verify the page stays open. Choose **Navigation → Return to KOWise** and check for 100% in the list. Try **••• → Archive article** and **Undo**. The article menu should stay open until you tap **Back**. Then select several articles across pages.
3. Choose **Sync → Try transfer demo**. Turn pages during eight simulated downloads. Pause from the library or the reader menu.
4. Resize the window and switch library tabs. Quit and reopen the same profile to check persistence.

## Running tests

Test what a setting changes, such as whether Airplane mode blocks requests. Exercise current behavior directly through the catalog, operations or action callbacks. Skip compatibility, migration, default-value and simple save-and-reload tests. Check layout, labels and typography in the [Mac preview](#mac-preview).

On Ubuntu 24.04 x86-64, run `bash scripts/ci.sh` to reproduce CI. It uses Bash, curl, tar, xz, unzip, sha256sum, Python 3 and OpenSSL. The script verifies pinned SHA-256 digests for KOReader Kindle and Linux v2026.07.1 before extraction. It runs the packaged tests, catalog stress case, loopback TLS and sync tests, and native image checks. The signed update test checks the payload version against the packaged metadata.

### Other hosts

Use LuaJIT, native SQLite, Python 3, `unzip` and an unpacked [KOReader v2026.07.1 Kindle release](https://github.com/koreader/koreader/releases/tag/v2026.07.1). Point `KOREADER_ROOT` at the directory containing `frontend/`, `common/` and `ffi/`. The settings tests use the host's Lua RapidJSON module. The runner finds it in the [Mac preview app](#mac-preview) or via `LUA_CPATH`. The automated tests run without a Readwise account.

```sh
export KOREADER_ROOT=/absolute/path/to/koreader
sh tests/run.sh
KOWISE_SUITE=operations sh tests/run.sh
KOWISE_STRESS=1 sh tests/package.sh
```

- [The test runner](tests/run.lua) exercises the released plugin loader, events, SQLite binding, JSON, SHA-256, and widget hierarchy. One gesture test draws the browser to check tap, hold, swipe and article targeting after rotation. Test doubles provide the host lifecycle, fonts, drawing, radios and Reader replies. Use a filename from [tests/suites](tests/suites/) without its extension to run one suite.
- [The package check](tests/package.sh) builds the ZIP, extracts it into a temporary directory and runs the tests there. Repeat with each target release directory.
- `KOWISE_STRESS=1` adds [the catalog stress test](tests/suites/catalog.lua). It imports 50,000 synthetic documents into SQLite, reopens the database, checks navigation, search and filtering, and verifies that a 25-item refresh needs one metadata request.

### Local TLS and sync

Use host-native LuaSocket and LuaSec modules compatible with the release and OpenSSL 3 or later. Point `LUA_CPATH` at the directory containing the native modules.

```sh
export LUA_CPATH="/absolute/path/to/native/?.so;;"
python3 tests/tls.py
KOWISE_TLS=1 KOWISE_STRESS=1 sh tests/package.sh
```

[The TLS tests](tests/tls.py) use a temporary certificate authority, dummy credentials and a loopback server. They check authentication, certificate trust, expiration, hostnames, blocked redirects and binary downloads without authorization headers. Full and limited sync cases download an article, restart with pending archive and progress edits, verify both updates separately and pull a later reading position. The last command also runs these checks against the packaged plugin, including the GitHub redirect chain.

[Signed update tests](tests/update.py) use a disposable key and the desktop KOReader LibreSSL build. They exercise [updater replacement](tests/update.lua), failed writes, interrupted startup, suspend, tampering and rejection of older or incompatible releases.

### Native image codecs

With the preview app installed, run [the image checks](tests/resize.lua) against KOReader's native libraries. They verify JPEG, transparent PNG and WebP resizing, proportions and white backgrounds.

```sh
(
    root=$PWD
    app=${KOREADER_APP:-"$root/.preview/KOReader.app"}
    if [ ! -d "$app" ]; then app=/Applications/KOReader.app; fi
    scratch=$(mktemp -d) || exit 1
    trap 'rmdir "$scratch"' EXIT
    cd "$app/Contents/koreader" || exit 1
    DYLD_LIBRARY_PATH="$PWD/libs" luajit "$root/tests/resize.lua" "$root" "$scratch"
)
```

## Verification results

- **Desktop tests** used components from the Kindle, KindlePW2 and KindleHF packages on macOS. Earlier layout checks covered 600 × 800, 758 × 1024, 1072 × 1448, 1236 × 1648 and 1264 × 1680 in both orientations using KOReader's framebuffer scaling and simulated drawing.
- **Portable settings** were checked offline in the macOS KOReader app. A 600 × 800 session saved a UI change to JSON. After a PC edit, a 1264 × 1680 session picked up the new sort order and preserved the saved view.
- **Read-only Reader test** authenticated and loaded 25 Inbox previews in one request. Reading fractions matched on all 25. None had tags, so the tag display and filter check used a temporary local tag. Native macOS KOReader reopened five downloaded articles offline and rendered 109 pages, 26 inline images and five covers. No account data was changed.
- **Open macOS issue**. One background worker exited in the system resolver during the first live preview request. A manual retry completed. Three subsequent local worker checks succeeded. The cause remains open.
- **Still pending** are live uploads and physical Kindle checks, including memory use, display refresh, suspend and connectivity changes. Desktop checks cannot measure those device behaviors.
