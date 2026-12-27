# Changelog

All notable changes to NotionSync are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.3.0] - 2026-12-27

### Fixed
- **Duplicate rows** when Notion answered too slowly, when a sync was started
  twice, when a sync was cut short, or after closing and reopening a book.
  Existing exact duplicates are removed after **Reset Sync State**.
- **Highlights deleted by mistake:** two books with the same title removed each
  other's rows. Moved or renamed books now keep their rows.
- **Wi-Fi:** the plugin gave up before the device had connected.
- **Lost connection:** a sync could block the reader for many minutes. It now
  stops and continues the next time.
- **Missed edits** after a time zone or clock change, or after the sync state was
  lost. Notes deleted in KOReader are now also deleted in Notion.
- Books with several authors, a renamed title column, or deleted columns in the
  annotations table no longer break the sync.
- "Start Reading" is always the date of the first highlight.
- A damaged credentials file is kept instead of being overwritten.

### Changed
- The reader stays responsive during a sync, and tapping the popup stops it.
- The settings screen shows the current values and the installed version.
- Error messages stay on screen and say what went wrong, including Notion's
  limit for free workspaces.
- Secure connections are verified if your KOReader version supports it.
- If all highlights of a book are gone, the plugin asks before removing them from
  Notion.
- The database picker no longer lists the annotation tables of your books.
- After an update, the plugin offers to restart KOReader.

## [1.2.0] - 2026-09-23

A reliability and performance release: no functional changes to how highlights
appear in Notion, but syncing on a flaky connection is now safe, Sync All is
much faster, and several crashes are fixed.

### Fixed
- **Duplicate rows, pages and tables on unstable Wi-Fi.** A create whose
  response was lost is no longer retried blindly; the plugin checks Notion
  first. A sync also stops instead of creating anything when it can't tell
  whether something already exists — previously a failed lookup could re-create
  every highlight of a book or add a second Annotations table.
- **Lost edits.** An update that failed was never retried, because the sync
  moved past it. Failed updates are now retried on the next sync.
- **Highlights deleted in Notion** (moved to the trash) are recreated when they
  change; before, they failed on every sync.
- **Truncated and rejected text.** Text was cut at 2000 bytes, which dropped the
  rest of long highlights and could split a character (umlauts, CJK, emoji)
  into invalid text that Notion rejects. Long text is now stored in full.
- **Frozen reader on a bad connection.** Request timeouts were not applied, so a
  stalled connection could block KOReader for up to a minute per attempt. The
  startup update check had the same problem.
- **Crashes:** Sync All when `HOME` is unset; documents without metadata; a
  damaged `config.json` stopping the plugin from loading at all; one broken book
  aborting Sync All.
- **Highlights made in the same second** (or without a timestamp) shared an ID,
  so all but one were never synced.
- **Books last opened before KOReader's 2024 annotation update** sent empty
  rows; their highlights and notes are now converted correctly.
- **Sync All progress** showed "page 1" for books it had to open; it now uses
  the saved reading position.
- **"Success!" despite failures:** failed highlights are now reported, for
  single books and in the Sync All summary.
- **Update prompt:** tapping outside the dialog permanently skipped that
  version. There are now separate **Later** and **Skip this version** buttons.
- The database picker now lists all databases (Notion paginates at 100) and
  shows full titles.

### Changed
- **Sync All is much faster:** it reads book metadata from KOReader's saved book
  settings instead of opening and parsing every book, and skips books without
  local changes without contacting Notion.
- **Safer updates:** every downloaded file is checked against GitHub's checksum
  and every Lua file must compile before anything is replaced; files are staged
  and swapped in together. A release whose version wasn't bumped is refused, so
  it can't be offered in a loop.
- Settings and credentials are written atomically, so a power loss can't leave a
  truncated file. An unreadable sync cache is kept as `sync_state.lua.bad`
  instead of being overwritten.
- Rate limits: Notion's `Retry-After` is honored; GitHub's rate limit gives a
  clear message instead of repeated retries. Server errors are retried with
  increasing delays.
- Readable error messages from Notion, with hints for an invalid token or a
  database that isn't shared with the integration.
- Full request bodies are only written to `notion_debug.log` when KOReader's
  debug logging is on, and the log is rotated during long sessions too.

## [1.1.1] - 2026-08-23

### Fixed
- **Restored the required `_meta.lua` plugin manifest.** It had been removed in an
  earlier commit, so releases up to and including 1.1.0 shipped without it.
  KOReader requires this file: when a plugin is disabled — or when
  "disable external plugins" is set, which some builds default to — KOReader loads
  `_meta.lua` in place of `main.lua`, so a missing file produced
  `Error when loading .../_meta.lua` and the plugin could not be listed or
  enabled in **Plugin management**. It also supplies the name and description
  shown there.

## [1.1.0] - 2026-06-02

### Added
- **In-app updater.** NotionSync can now update itself on-device over Wi-Fi — no
  computer needed. It checks GitHub for the latest release; when a newer version
  is available it prompts **Update** or **Skip**, and on confirmation downloads
  and installs the new files in place. Available via **Tools > NotionSync >
  Check for Updates** and from the Settings screen.
  - A quiet startup check runs at most once per day and only when Wi-Fi is
    already on — it never turns Wi-Fi on by itself. Toggle it under
    **Settings > Check for Updates on Startup**.
  - Downloads are verified entirely into memory before any file is overwritten,
    so a failed or interrupted download can't corrupt the installed plugin.
  - Credentials are untouched by updates (they live outside the plugin folder
    as of 1.0.0).

### Notes
- To use auto-update, install 1.1.0 once (manually), then future releases can be
  installed from the device. The updater compares your installed version against
  the latest GitHub release tag, so each release must bump the version.

## [1.0.0] - 2026-05-31

First public release.

### Added
- Per-book annotations table in Notion with columns for Text, Chapter, Created, Note, and Page.
- Efficient incremental sync — only new or changed highlights are sent; re-syncing an unchanged book makes zero annotation API calls.
- HighlightID tracking for reliable matching, with recovery from Notion if local sync state is lost (no duplicates).
- Orphan cleanup: highlights deleted locally are archived in Notion on the next sync.
- Self-healing: recreates rows, book pages, or annotation databases that were deleted manually in Notion.
- Rich metadata sync (Authors, ISBN, Progress, Language, Pages, Start Reading date), updated only when values change.
- Live progress display during sync with running counters for new, updated, and failed highlights.
- Managed Wi-Fi: turns Wi-Fi on for the sync and back off afterward.
- Gesture support and a "Sync Current Book" dispatcher action.
- Bulk sync of all books from KOReader history, pre-filtered to books that actually have annotations.
- Network resilience with retries and `Connection: close` to handle the Kobo's limited network stack.
- Debug logging to `notion_debug.log`, auto-rotating at 256 KB.

### Changed
- **Credentials are now stored outside the plugin folder** (in KOReader's settings
  directory, as `notionsync_credentials.lua`) so that updating or reinstalling the
  plugin no longer overwrites your Notion token and database ID. Credentials saved
  by older versions inside the plugin folder are migrated automatically on first launch.
- `config.json` and `notion_credentials.lua` are no longer shipped in the release
  archive, so installing an update over an existing installation preserves your settings.

[1.3.0]: https://github.com/Erik262/notionsync.koplugin/releases/tag/v1.3.0
[1.2.0]: https://github.com/Erik262/notionsync.koplugin/releases/tag/v1.2.0
[1.1.1]: https://github.com/Erik262/notionsync.koplugin/releases/tag/v1.1.1
[1.1.0]: https://github.com/Erik262/notionsync.koplugin/releases/tag/v1.1.0
[1.0.0]: https://github.com/Erik262/notionsync.koplugin/releases/tag/v1.0.0
