# NotionSync for KOReader

**NotionSync** is a plugin for **KOReader** that synchronizes your book highlights and notes to a **Notion database**. Each book gets its own page with an inline annotations table — sortable, filterable, and visible directly on the page.

## Features

- **Per-Book Annotations Table**: Each book page contains an inline Notion database with columns for Text, Chapter, Created, Note, and Page.
- **Efficient Incremental Sync**: Only new or changed highlights are synced. Re-syncing a book with no changes makes zero annotation API calls.
- **Full-Length Text in Any Language**: Long highlights and notes are split across Notion's 2000-character text blocks instead of being cut off, without ever breaking umlauts, CJK characters or emoji.
- **HighlightID Tracking**: Each annotation carries a unique ID for reliable matching. If local sync state is lost, the plugin recovers by reading IDs from Notion — no duplicates.
- **Orphan Cleanup**: Highlights deleted locally are moved to the trash in Notion on the next sync.
- **Self-Healing**: If a row is deleted in Notion manually, the plugin detects the 404 and recreates it. If a book page or annotations database is deleted, the plugin recreates them.
- **Rich Metadata Sync**: Automatically fills in Authors, ISBN, Progress, Language, Pages, and Start Reading date (if those columns exist in your books database). Metadata is only updated when values actually change.
- **Live Progress Display**: Shows progress during sync (e.g. "Syncing 10 / 115") with counters for new, updated, and failed highlights. Tap the popup to stop; the next sync continues from there.
- **Managed Wi-Fi**: If Wi-Fi is off, the plugin turns it on for the sync and off again afterward.
- **In-App Updates**: Update the plugin on-device over Wi-Fi — no computer needed. NotionSync checks GitHub for new releases and prompts you to update or skip.
- **Gesture Support**: Assign sync to a tap gesture for one-tap syncing.
- **Bulk Sync**: Sync all books from KOReader history without opening each one — metadata comes from KOReader's saved book settings. Pre-filters to books that actually have annotations, and skips books without changes without contacting Notion. Highlights from books not opened since KOReader's 2024 annotation format change are converted automatically.
- **Network Resilience**: Retries failed requests, waits when Notion asks to slow down, and stops cleanly when the connection is lost. Whatever is missing is synced next time, without creating duplicates.
- **Debug Logging**: API requests and errors are logged to `notion_debug.log` in the plugin folder (auto-rotates at 256 KB). Full request bodies are only logged when KOReader's debug logging is enabled.

## Notion Setup

### 1. Books Database

Create a Notion database for your books. Only the **Name** column is required. All metadata columns are optional — if you don't add them, the plugin skips them.

| Column | Type | Description |
|--------|------|-------------|
| **Name** | Title | **Required.** Book title. |
| Authors | Multi-select or Text | Author names (multiple separated by `;`). |
| ISBN | Text | The book's ISBN. |
| Progress | Number | Reading percentage (0.0 to 1.0). Format as `%` in Notion. |
| Language | Select or Text | Language code (e.g. `de-DE`, `en`). |
| Pages | Number | Total pages in the book. |
| Start Reading | Date | Date the first highlight was created. |

Column names are **case-insensitive** (e.g. "progress", "Progress", "PROGRESS" all work).

### 2. Annotations Table (Auto-Created)

When you sync a book for the first time, the plugin automatically creates an inline **Annotations** database on the book's page with these columns:

| Column | Type | Description |
|--------|------|-------------|
| Text | Title | The highlighted text (first column). |
| Chapter | Text | Chapter name, if available. |
| Created | Date | When the highlight was created. |
| Note | Text | Your note on the highlight, if any. |
| Page | Number | Page number. |
| HighlightID | Text | Unique ID for sync tracking. |

You can sort and filter this table in Notion however you like.

## Installation

1. Download the latest release or clone this repo.
2. Connect your KOReader device via USB.
3. Copy the `notionsync.koplugin` folder to the `plugins/` directory on your KOReader device:
   - **Kobo**: `/.adds/koreader/plugins` (the `.adds` folder is hidden — on macOS press **⌘ + Shift + .** in Finder to show it).
   - **Kindle**: `/koreader/plugins`
   - **Android**: `koreader/plugins` at the root of onboard storage.
4. Eject the device properly and restart KOReader.

## Setup

1. **Get a Notion Token**: Go to [Notion Integrations](https://www.notion.so/my-integrations), create a new integration, and copy the secret (`ntn_...`).
2. **Connect your database**: Open your Notion database page, click **...** (menu) > **Connect to** > select your integration.
3. **Configure on device**:
   - Open any book in KOReader.
   - Go to **Tools** > **NotionSync** > **Settings**.
   - Set your Notion token and select your database.
   - Toggle **Metadata Sync** on or off as needed.

Your credentials are saved to `notionsync_credentials.lua` in KOReader's
settings directory — **outside** the plugin folder — so updating or
reinstalling the plugin never overwrites them.

Alternatively, for a fresh install you can create `notion_credentials.lua`
inside the plugin folder and the plugin will import it on first launch (the
values are then migrated to the external settings file):

```lua
return {
    notion_token = "ntn_...",
    database_id = "your-database-id",
    notion_version = "2022-06-28",
}
```

## Updating

### From the device (auto-update)

From version 1.1.0 onward, NotionSync can update itself over Wi-Fi — no computer
needed:

- Tap **Tools > NotionSync > Check for Updates** (also available in Settings).
- If a newer release exists, you'll be prompted to **Update**, **Later** or
  **Skip this version**. Update downloads the new version and installs it in
  place; then fully close and reopen KOReader to apply it. Later (or tapping
  outside the dialog) asks again next time; Skip stops the startup reminder for
  that version.
- NotionSync also checks quietly on startup (at most once per day, and only when
  Wi-Fi is already on — it never turns Wi-Fi on by itself). Disable this under
  **Settings > Check for Updates on Startup**.

Your token, database ID, and sync state are never touched by an update, and a
failed download can't corrupt the plugin (files are verified before anything is
overwritten).

> First time on auto-update? Install 1.1.0 manually once (see below); after that,
> future releases can be installed straight from the device.

### Manually (USB)

Copy the new `notionsync.koplugin` folder over the existing one (or download
the latest release and extract it in place). Your token, database ID, and sync
state are preserved across updates because they are not part of the release.

### Migrating from a pre-1.0 install

Versions before 1.0 stored credentials in `notion_credentials.lua` **inside**
the plugin folder. Version 1.0 moves them to `notionsync_credentials.lua` in
KOReader's settings directory (e.g. `…/koreader/settings/`), outside the plugin
folder, so future updates can't overwrite them. The migration is automatic, but
it runs *the first time the new code starts*, so your old credentials file must
be in place at that moment:

1. **Update without deleting the folder.** Copy the new files *over* the
   existing `notionsync.koplugin` folder. The release does not contain
   `notion_credentials.lua`, so your existing one is left untouched.
2. **Restart KOReader.** On launch the plugin reads your in-plugin
   `notion_credentials.lua` and writes the token + database ID to
   `…/koreader/settings/notionsync_credentials.lua`.
3. **Verify.** Open **Tools > NotionSync > Settings** — the token should show
   "Set (Ends in …)" and the database "Configured (…)". Or check that
   `notionsync_credentials.lua` in the settings folder contains your values.
4. **Clean up (optional).** Once migrated, the in-plugin `notion_credentials.lua`
   is unused; you can delete it (good hygiene, since it holds your token in
   plain text).

If you prefer a clean install (delete the folder, then drop in the new one),
the old credentials file goes with it and there's nothing to migrate — just
re-enter your token and database via **Tools > NotionSync > Settings** after
restarting. That writes straight to the new external location.

## Usage

### Sync Current Book

1. Open a book with highlights.
2. Go to **Tools** > **NotionSync** > **Sync Highlights to Notion**.

The progress popup shows: `Syncing 10 / 115` with live New/Updated counters.

### Sync All Books

1. Go to **Tools** > **NotionSync** > **Sync All Highlights to Notion**.
2. The popup shows per-highlight progress within each book, plus which book is being synced (e.g. "Book 2/8: My Book Title").

### Gesture Sync

Assign **NotionSync: Sync Current Book** to a tap gesture in **Settings** > **Taps and gestures** > **Gesture manager**. This syncs only the currently open book.

### Reset Sync State

If sync gets into a bad state, use **Tools** > **NotionSync** > **Reset Sync State**. The next sync will rebuild its tracking data from Notion using HighlightIDs — no duplicates will be created.

## Config Files

| File | Location | Purpose |
|------|----------|---------|
| `notionsync_credentials.lua` | KOReader settings dir | Notion token, database ID, API version. Stored outside the plugin folder so updates don't overwrite it. |
| `config.json` | Plugin folder | Runtime settings (metadata sync toggle). |
| `sync_state.lua` | Plugin folder | Local per-book sync cache (page IDs, highlight mappings, last sync time). |
| `notion_debug.log` | Plugin folder | Debug log with all API requests and errors. Auto-rotates at 256 KB. |

## Troubleshooting

- **"Plugin not configured"**: Set your Notion token and select a database in Settings.
- **"Could not reach Notion"**: Make sure the Wi-Fi signal is stable. If the message mentions a certificate, check that the date and time on your device are correct.
- **"This workspace has used all of its free blocks"**: Notion limits free workspaces. New highlights can only be added after upgrading the plan or removing members from the workspace.
- **"Synced with errors" / "Sync interrupted"**: Some highlights couldn't be written to Notion. The message shows the reason, and the next sync tries them again. Details are in `notion_debug.log`.
- **`sync_state.lua.bad` in the plugin folder**: The local sync cache was unreadable, so it was set aside. The next sync rebuilds it from Notion without creating duplicates; the `.bad` file can be deleted.
- **Duplicates after reset**: Should not happen — the plugin recovers row mappings from HighlightID. If it does, check `notion_debug.log` for errors.
- **Missing columns in Notion**: The plugin only populates columns that exist in your database. Add the columns from the table above if you want metadata filled in.

## Credits

Originally based on [notionsync.koplugin](https://github.com/CezaryPukownik/notionsync.koplugin) by Cezary Pukownik. Now developed independently.
