# KOWise for KOReader

KOWise is a [KOReader](https://koreader.rocks) client for the [Readwise Reader](https://reader.readwise.com). It requires a paid Readwise subscription.

In KOWise, you can browse, read, save offline, tag, highlight etc. your articles/books/epubs/pdfs saved to readwise directly from your Kindle or other KOReader capable devices.

<p align="center">
  <img src="screenshots/kowise-inbox.png" alt="KOWise Inbox" width="49%">
  <img src="screenshots/kowise-reading.png" alt="KOWise article menu in KOReader" width="49%">
</p>

## Install

1. Install a [compatible KOReader build](https://github.com/koreader/koreader/wiki/Installation-on-Kindle-devices). Kowise targets [v2026.07.1](https://github.com/koreader/koreader/releases/tag/v2026.07.1) or later but should also run on earlier versions.
2. Download the latest [`kowise.koplugin.zip`](https://github.com/nimarb/kowise/releases) on your computer. Verify the ZIP against `kowise.koplugin.zip.sha256` from the same release before extracting it. Copy the entire `kowise.koplugin` folder into `koreader/plugins/` on your device. Check for `koreader/plugins/kowise.koplugin/main.lua` with no extra folder level.
3. Before opening Kowise for the first time, [paste your Readwise access token](https://readwise.io/access_token) into the `kowise.json` on the device. Keep the quotes. You can also enter it later in Kowise.
4. Eject the Kindle and start KOReader. Open **Kowise → Open library**. If Kowise is missing, enable it in plugin management and restart KOReader.


## Development

From the repository root, run `./build.sh` with Python 3.9+ and either `shasum` or `sha256sum` installed. It creates and verifies `dist/kowise.koplugin.zip`. Only KOReader and the extracted plugin are needed on the Kindle.

### Mac preview

With [KOReader.app in place](DEVELOPMENT.md#mac-preview), double-click [preview.command](preview.command) to try the library, reading view and transfer bar with fictional articles. The preview runs offline with sign-in disabled.

## Configuration

KOWise moves the starter file to `koreader/settings/kowise.json` on first use. Your token is stored in plain text. Keep this file and your library private. Settings files are limited to 1 MiB. Set `downloads.external` to `false` to skip publisher images, covers and fallback PDFs. See [Security](SECURITY.md) for details.

| [kowise.json](kowise.json.example) option | Default | Description |
|---|---|---|
| `token` | Unset | Your [Readwise access token](https://readwise.io/access_token). Changing it in KOWise disables all three upload options. |
| `library.preview_limit` | `100` | Previews per batch for Library and separately for Feed when selected. `0` loads the full inventory. |
| `library.locations` | `["inbox"]` | Locations to preview. Combine `inbox`, `later`, `archive`, `shortlist` and `feed`. |
| `library.layout` | `"triage"` | `triage` shows Inbox, Feed, Later, Archive and All. `classic` shows Later, Feed, Archive and All. `shortlist` adds Shortlist after Feed in the classic layout. |
| `library.feed_mode` | `"triage"` | Tap a Feed article for actions (`triage`) or to download and open it (`read`). |
| `library.index_article_text` | `false` | Store article text locally for offline search. |
| `library.saved_views` | `{}` | Named views with saved filters, searches and sorting. |
| `library.sort_orders` | `{}` | Sort field and direction per view, e.g. `{"inbox":{"sort":"saved","reverse":false}}`. |
| `downloads.per_sync` | `null` | New files per sync. `null` uses 5 if the shorter screen edge is ≤1080 px, otherwise 10. `0` downloads all selected files within the preview limit. |
| `downloads.selection` | `"active"` | Download from `active` (Inbox, Later, Shortlist and eligible Feed previews in Read mode), `library` (also Archive), `shortlist` or `manual` (queued and pinned items). |
| `downloads.storage_mb` | `0` | Total space for downloaded files and covers in MiB. `0` means unlimited. |
| `downloads.article_mb` | `7.5` | Maximum HTML size per article, including embedded images (1–16 MiB). |
| `downloads.images_mb` | `6` | Image budget per article, including the cover (0–8 MiB). `0` skips images. |
| `downloads.original_mb` | `32` | Maximum size per PDF or EPUB (1–128 MiB). |
| `downloads.covers` | `true` | Save covers for new downloads. |
| `downloads.inline_images` | `true` | Embed images in newly downloaded articles. |
| `downloads.external` | `true` | Allow requests to publishers and image hosts for images, covers and PDFs missing from Reader. |
| `reading.simplify_formatting` | `true` | Use consistent text size and color in newly downloaded articles. |
| `reading.auto_archive` | `false` | Archive articles when KOReader marks them finished. Keep the local copy. |
| `reading.finish_tag` | `""` | Tag to add when an article is finished. Leave empty to disable. |
| `reading.compact` | `false` | Hide covers to fit more titles on each library page. |
| `reading.large_text` | `false` | Enlarge library text and show fewer items per page. |
| `reading.continue_reading` | `true` | Show a shortcut to the most recent unfinished article. |
| `reading.swipe_left` | `"page"` | Left swipe on a library item. Choose `page`, `archive`, `later` or `download`. |
| `reading.swipe_right` | `"page"` | Right swipe on a library item. Choose `page`, `archive`, `later` or `download`. |
| `sync.offline` | `false` | Block KOWise network requests without changing Wi-Fi settings. |
| `sync.upload_edits` | `false` | Send moves, seen status, tags and article notes to Reader on sync. |
| `sync.upload_highlights` | `false` | Send highlights and their notes to Readwise on sync. |
| `sync.reading_position` | `false` | Sync the furthest reading position both ways for articles and EPUBs. PDF progress stays local. |

### Filtering the library

Tap **Menu** to open Settings. Tap **Filter** to narrow the current tab by reading time, progress, Shortlist, recent saves, pins, highlights or pending changes. You can combine one of these with **Downloaded**, a tag, a document type and a search.

Tap the active filter to change it or choose **Clear filters** to reset the tab. Use **Save this view** to remember the filters and sort order, then reopen them from **Filter → My views**.

### Reading your Feed

Sync once, open the **Feed** tab and tap to load it. You can also add `"feed"` to `library.locations`. Use `["feed"]` to load only your Feed.

Choose **Menu → Library → Feed mode**.

- **Triage** (default) loads previews. Tap any article, including a downloaded one, to see actions. Choose **Download now** to save a copy or **Read article** to open a saved copy.
- **Read** opens a saved copy immediately or downloads the article and opens it when ready. If a download can't start, you get the actions menu. Active library and Active + Archive sync also download selected Feed previews within your limits. Full inventory skips automatic Feed downloads.

In either mode, tap **•••** to move an article to **Inbox**, **Later** or **Archive**, mark it seen or unseen, or edit tags.

## Thank you

* `endle` for maintaining the excellent [readwisereader](https://github.com/Endle/readwisereader.koplugin) KOReader plugin
* `tomtom800` for starting the [readwisereader](https://github.com/tomtom800/readwisereader) KOReader plugin!
* And of courese, [KOReader](https://koreader.rocks/) for being amazing software!

## Links

[Development and tests](DEVELOPMENT.md), [Security](SECURITY.md), [AGPL v3](LICENSE), [Attribution](NOTICE)
