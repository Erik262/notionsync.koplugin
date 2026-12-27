local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local json = require("json")
local NetworkMgr = require("ui/network/manager")
local Dispatcher = require("dispatcher")

-- Force-reload plugin-local modules so that Lua's global require() cache
-- cannot serve a stale or wrong version from another plugin.
for _, name in ipairs({
    "custom_logger", "file_utils", "background_task", "menus", "book_source",
    "get_highlights", "notion_client", "sync_manager", "sync_progress_dialog",
    "sync_state_store", "update_manager",
}) do
    package.loaded[name] = nil
end

local logger = require("custom_logger")
local BackgroundTask = require("background_task")
local BookSource = require("book_source")
local FileUtils = require("file_utils")
local GetHighlights = require("get_highlights")
local Menus = require("menus")
local NotionClient = require("notion_client")
local SyncManager = require("sync_manager")
local SyncProgressDialog = require("sync_progress_dialog")
local SyncStateStore = require("sync_state_store")
local UpdateManager = require("update_manager")

-- Installed plugin version. MUST be bumped to match each GitHub release tag
-- (here and in _meta.lua), otherwise the in-app updater cannot tell when a
-- newer release is available.
local PLUGIN_VERSION = "1.3.0"

local DEFAULT_NOTION_VERSION = "2022-06-28"
local UPDATE_CHECK_INTERVAL = 24 * 60 * 60

local PLUGIN_DIR = (debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$")) or "."

-- Files left behind by earlier versions: updates don't delete anything.
for _, name in ipairs({ "sync_decision.lua", "LOADED_OK" }) do
    os.remove(PLUGIN_DIR .. "/" .. name)
end

local NotionSync = WidgetContainer:new{
    name = "NotionSync",
    config = {
        notion_token = "",
        database_id = "",
        notion_version = DEFAULT_NOTION_VERSION,
        metadata_sync = true,
        auto_update_check = true,
        skipped_version = "",
        last_update_check = 0,
    },
}

function NotionSync:init()
    self.version = PLUGIN_VERSION
    self.plugin_dir = PLUGIN_DIR
    self.config_file = PLUGIN_DIR .. "/config.json"
    self.sync_state_file = PLUGIN_DIR .. "/sync_state.lua"
    self.legacy_credentials_file = PLUGIN_DIR .. "/notion_credentials.lua"
    self.credentials_file = self:getCredentialsPath()

    self.ui.menu:registerToMainMenu(self)
    self:loadConfig()

    Dispatcher:registerAction("notionsync_current_book", {
        category = "none",
        event = "NotionSyncTrigger",
        title = "NotionSync: Sync Current Book",
        general = true,
    })

    -- Quietly check for a newer release shortly after startup, at most once a
    -- day and only if Wi-Fi is on already.
    self.startup_update_check = function()
        local last = self.config.last_update_check
        local now = os.time()
        -- (A date in the future means that the clock was wrong back then.)
        if self.config.auto_update_check and (now - last > UPDATE_CHECK_INTERVAL or last > now)
                and NetworkMgr:isConnected() and NetworkMgr:isOnline() then
            self:checkForUpdates({ silent = true })
        end
    end
    UIManager:scheduleIn(8, self.startup_update_check)
end

function NotionSync:onCloseWidget()
    UIManager:unschedule(self.startup_update_check)
end

function NotionSync:addToMainMenu(menu_items)
    Menus.register(self, menu_items)
end

function NotionSync:onNotionSyncTrigger()
    self:onSyncRequested()
end

-- =========================================================
-- MESSAGES
-- =========================================================

-- Show a widget once the current step is done. While a job is running online,
-- that is after it has finished and turned Wi-Fi off again.
function NotionSync:showLater(widget)
    if self.waiting_widgets then
        table.insert(self.waiting_widgets, widget)
    else
        UIManager:nextTick(function() UIManager:show(widget) end)
    end
end

function NotionSync:notify(msg)
    self:showLater(InfoMessage:new{ text = msg, timeout = 3 })
end

-- Stays on screen until it is tapped, so there is time to read it.
function NotionSync:notifyError(msg)
    self:showLater(InfoMessage:new{ text = msg, icon = "notice-warning" })
end

-- =========================================================
-- CONFIGURATION
-- =========================================================

-- Credentials are stored OUTSIDE the plugin folder (in KOReader's settings
-- directory) so that updating or reinstalling the plugin never overwrites the
-- user's Notion token and database ID. Falls back to the old in-plugin
-- location only if the settings directory cannot be resolved.
function NotionSync:getCredentialsPath()
    local ok, settings_dir = pcall(function()
        return require("datastorage"):getSettingsDir()
    end)
    if ok and settings_dir and settings_dir ~= "" then
        return settings_dir .. "/notionsync_credentials.lua"
    end
    return self.legacy_credentials_file
end

local function hasCredentials(t)
    return t ~= nil and ((t.notion_token or "") ~= "" or (t.database_id or "") ~= "")
end

function NotionSync:loadConfig()
    local config = self.config

    local file = io.open(self.config_file, "r")
    if file then
        local ok, loaded = pcall(json.decode, file:read("*a"))
        file:close()
        if ok and type(loaded) == "table" then
            for _, key in ipairs({ "metadata_sync", "auto_update_check" }) do
                if type(loaded[key]) == "boolean" then config[key] = loaded[key] end
            end
            for _, key in ipairs({ "notion_version", "notion_token", "database_id" }) do
                if type(loaded[key]) == "string" and loaded[key] ~= "" then config[key] = loaded[key] end
            end
            if type(loaded.skipped_version) == "string" then config.skipped_version = loaded.skipped_version end
            config.last_update_check = tonumber(loaded.last_update_check) or 0
        else
            -- A damaged file must not stop the plugin from loading.
            logger.warn("Ignoring unreadable config.json: " .. tostring(loaded))
        end
    end

    local credentials, err, missing = FileUtils.loadTable(self.credentials_file)
    if not credentials and not missing then
        -- Don't let the next save replace the token with an empty one.
        local backup = FileUtils.setAside(self.credentials_file)
        logger.err("Could not read the credentials file: " .. tostring(err))
        self:notifyError("NotionSync could not read its credentials file. Please enter your Notion token again."
            .. (backup and ("\n\nThe damaged file was kept as " .. backup) or ""))
    end

    -- Import credentials that versions before 1.0 kept in the plugin folder, or
    -- that the user put there by hand.
    local import = false
    if not credentials then
        credentials = FileUtils.loadTable(self.legacy_credentials_file)
        import = hasCredentials(credentials) and self.credentials_file ~= self.legacy_credentials_file
    end
    if credentials then
        for _, key in ipairs({ "notion_token", "database_id", "notion_version" }) do
            if type(credentials[key]) == "string" and (credentials[key] ~= "" or key ~= "notion_version") then
                config[key] = credentials[key]
            end
        end
    end
    if import then self:saveCredentials() end

    self:refreshClient()
end

function NotionSync:refreshClient()
    if self.config.notion_token ~= "" then
        self.client = NotionClient:new(self.config)
    else
        self.client = nil
    end
end

function NotionSync:saveConfig()
    local ok, err = FileUtils.writeAtomic(self.config_file, json.encode({
        notion_version = self.config.notion_version,
        metadata_sync = self.config.metadata_sync,
        auto_update_check = self.config.auto_update_check,
        skipped_version = self.config.skipped_version,
        last_update_check = self.config.last_update_check,
    }))
    if not ok then
        logger.err("Could not save config.json: " .. tostring(err))
        self:notifyError("Could not save the settings:\n" .. tostring(err))
    end
end

function NotionSync:saveCredentials()
    local ok, err = FileUtils.writeAtomic(self.credentials_file, string.format(
        "return {\n    notion_token = %q,\n    database_id = %q,\n    notion_version = %q,\n}\n",
        self.config.notion_token, self.config.database_id, self.config.notion_version
    ))
    if not ok then
        logger.err("Could not save the credentials: " .. tostring(err))
        self:notifyError("Could not save the Notion credentials:\n" .. tostring(err))
    end
    self:refreshClient()
end

-- =========================================================
-- SYNC STATE
-- =========================================================

-- Read the state from disk. Done before every use: the file browser and each
-- opened book have their own plugin instance, and an outdated copy would lead
-- to duplicate rows.
function NotionSync:loadSyncState()
    local state, err = SyncStateStore.load(self.sync_state_file)
    if not state then
        local backup = FileUtils.setAside(self.sync_state_file)
        logger.warn("Could not load sync state: " .. tostring(err)
            .. (backup and ("; moved it to " .. backup) or ""))
        state = {}
    end
    state.books = state.books or {}
    self.sync_state = state
end

function NotionSync:saveBookSyncState(file_path, book_state)
    self.sync_state.books[file_path] = book_state
    local ok, err = SyncStateStore.save(self.sync_state_file, self.sync_state)
    if not ok then
        logger.err("Could not save sync state: " .. tostring(err))
    end
end

function NotionSync:resetSyncState()
    if BackgroundTask.isBusy() then
        self:notify("NotionSync is still working. Please try again when it is done.")
        return
    end
    local ok, err = SyncStateStore.save(self.sync_state_file, { books = {} })
    if ok then
        self:notify("Sync state cleared. The next sync matches your highlights with the rows in Notion again.")
    else
        self:notifyError("Could not clear the sync state:\n" .. tostring(err))
    end
end

-- =========================================================
-- SETTINGS SCREEN
-- =========================================================

function NotionSync:showConfigMenu()
    local settings_menu

    local function toggle(key)
        return function()
            self.config[key] = not self.config[key]
            self:saveConfig()
            UIManager:close(settings_menu)
            self:showConfigMenu()
        end
    end
    local function onOff(value)
        return value and "on" or "off"
    end

    local token, database_id = self.config.notion_token, self.config.database_id
    settings_menu = Menu:new{
        title = "NotionSync Settings",
        item_table = {
            {
                text = "Set Notion Token",
                mandatory = token ~= "" and ("ends in " .. token:sub(-4)) or "not set",
                callback = function() self:promptForToken(settings_menu) end,
            },
            {
                text = "Select Database",
                mandatory = database_id ~= "" and (database_id:sub(1, 4) .. "...") or "not set",
                callback = function() self:promptForDatabase(settings_menu) end,
            },
            {
                text = "Metadata Sync",
                mandatory = onOff(self.config.metadata_sync),
                callback = toggle("metadata_sync"),
            },
            {
                text = "Check for Updates on Startup",
                mandatory = onOff(self.config.auto_update_check),
                callback = toggle("auto_update_check"),
            },
            {
                text = "Check for Updates",
                mandatory = "installed: v" .. self.version,
                callback = function()
                    UIManager:close(settings_menu)
                    self:checkForUpdates()
                end,
            },
            {
                text = "Show Location of Credentials File",
                callback = function()
                    UIManager:show(InfoMessage:new{ text = self.credentials_file })
                end,
            },
        },
    }
    UIManager:show(settings_menu)
end

function NotionSync:promptForToken(parent_menu)
    local input_dialog
    input_dialog = InputDialog:new{
        title = "Enter Notion Integration Token",
        input = self.config.notion_token,
        buttons = {{
            {
                text = "Cancel",
                id = "close",
                callback = function() UIManager:close(input_dialog) end,
            },
            {
                text = "Save",
                callback = function()
                    -- Pasted tokens often come with a space or line break.
                    local token = (input_dialog:getInputValue() or ""):gsub("%s+", "")
                    UIManager:close(input_dialog)
                    if token == "" then return end
                    self.config.notion_token = token
                    self:saveCredentials()
                    self:notify("Token saved")
                    UIManager:close(parent_menu)
                    self:showConfigMenu()
                end,
            },
        }},
    }
    UIManager:show(input_dialog)
    input_dialog:onShowKeyboard()
end

function NotionSync:promptForDatabase(parent_menu)
    if not self.client then
        self:notify("Set your Notion token first")
        return
    end

    self:runOnline(function(task)
        task:step("Fetching databases...")
        local res, err = self.client:listDatabases()
        if not res then
            self:notifyError("Could not list your databases:\n" .. tostring(err))
            return
        elseif #res.results == 0 then
            self:notifyError("No databases found. Open your books database in Notion and connect it to your integration (... menu > Connections).")
            return
        end

        local db_menu
        local items = {}
        for _, db in ipairs(res.results) do
            local title = NotionClient.plainText(db.title)
            if title == "" then title = "Untitled" end
            items[#items + 1] = {
                text = title,
                callback = function()
                    self.config.database_id = db.id
                    self:saveCredentials()
                    UIManager:close(db_menu)
                    UIManager:close(parent_menu)
                    self:showConfigMenu()
                    self:notify("Selected: " .. title)
                end,
            }
        end
        db_menu = Menu:new{ title = "Select Target Database", item_table = items }
        self:showLater(db_menu)
    end)
end

-- =========================================================
-- BACKGROUND JOBS
-- =========================================================

-- Run job(task) in the background with Wi-Fi on. If Wi-Fi had to be turned on
-- for it, it is turned off again afterwards. If connecting fails, KOReader
-- tells the user and the job doesn't run.
function NotionSync:runOnline(job)
    if BackgroundTask.isBusy() then
        self:notify("NotionSync is still working. Please try again when it is done.")
        return
    end

    local function start(wifi_turned_on)
        local started = BackgroundTask.run(function(task)
            local client = self.client
            if client then
                client:clearCaches()
                client:setWaiter(function(seconds) return task:wait(seconds) end)
            end
            self.waiting_widgets = {}
            local ok, err = xpcall(function() job(task) end, function(e)
                return debug.traceback(tostring(e))
            end)
            if client then client:setWaiter(nil) end
            if wifi_turned_on then
                task:step("Turning Wi-Fi off...", true)
                pcall(NetworkMgr.disableWifi, NetworkMgr)
            end
            local widgets = self.waiting_widgets
            self.waiting_widgets = nil
            for _, widget in ipairs(widgets) do self:showLater(widget) end
            if not ok then error(err, 0) end
        end, function(err)
            self:notifyError("NotionSync ran into an unexpected error:\n" .. tostring(err):match("^[^\n]*"))
        end)
        if not started then
            self:notify("NotionSync is still working. Please try again when it is done.")
        end
    end

    if NetworkMgr:isOnline() then
        start(false)
    else
        local wifi_was_on = NetworkMgr:isWifiOn()
        NetworkMgr:turnOnWifiAndWaitForConnection(function() start(not wifi_was_on) end)
    end
end

-- =========================================================
-- SYNC
-- =========================================================

function NotionSync:isConfigured()
    if self.client and self.config.database_id ~= "" then return true end
    self:notify("Please set your Notion token and select a database first")
    self:showConfigMenu()
    return false
end

-- Sync one book. progress_info holds the fixed part of the progress popup.
function NotionSync:syncBook(task, book, progress_info, skip_unchanged)
    progress_info.book = SyncProgressDialog.bookName(book.file)
    return SyncManager.sync(self.client, GetHighlights.transform(book), {
        state = self.sync_state.books[book.file],
        skip_unchanged = skip_unchanged,
        save_checkpoint = function(state)
            self:saveBookSyncState(book.file, state)
        end,
        on_progress = function(progress)
            for _, key in ipairs({ "current", "total", "new", "updated", "failed" }) do
                progress_info[key] = progress and progress[key]
            end
            return task:step(SyncProgressDialog.buildMessage(progress_info))
        end,
    })
end

function NotionSync:onSyncRequested()
    if not self:isConfigured() then return end

    local book = BookSource.fromReader(self.ui)
    if not book then
        self:notify("No document open")
        return
    end

    if next(book.annotations) ~= nil then
        self:syncCurrentBook(book)
        return
    end

    -- All highlights are gone. They may have been deleted on purpose, but also
    -- got lost with the book's settings, so don't just remove them from Notion.
    self:loadSyncState()
    local state = self.sync_state.books[book.file]
    if not (state and type(state.known_highlight_ids) == "table" and next(state.known_highlight_ids)) then
        self:notify("No annotations found in current book")
        return
    end
    UIManager:show(ConfirmBox:new{
        text = "This book has no highlights anymore, but there are still some in Notion.\n\nMove them to the trash in Notion?",
        ok_text = "Move to trash",
        ok_callback = function() self:syncCurrentBook(book) end,
    })
end

function NotionSync:syncCurrentBook(book)
    self:runOnline(function(task)
        task.stop_question = "Stop syncing?\n\nThe next sync continues from here."
        self:loadSyncState()
        local result = self:syncBook(task, book, {})
        if result.next_state then
            self:saveBookSyncState(book.file, result.next_state)
        end

        if not result.success then
            if task.stopped then
                self:notify("Sync stopped")
            else
                self:notifyError("Sync failed.\n\n" .. result.msg)
            end
            return
        end

        local counts = {}
        if result.new > 0 then counts[#counts + 1] = "New: " .. result.new end
        if result.updated > 0 then counts[#counts + 1] = "Updated: " .. result.updated end
        if result.removed > 0 then counts[#counts + 1] = "Removed: " .. result.removed end
        if result.failed > 0 then counts[#counts + 1] = "Failed: " .. result.failed end
        if result.remaining > 0 then counts[#counts + 1] = "Not synced yet: " .. result.remaining end
        local summary = table.concat(counts, "\n")

        if task.stopped then
            self:notify("Sync stopped\n" .. summary)
        elseif result.stopped or result.failed > 0 then
            self:notifyError((result.stopped and "Sync interrupted" or "Synced with errors") .. "\n" .. summary
                .. "\n\n" .. (result.last_error or result.stopped)
                .. "\n\nThe next sync tries again.")
        elseif #counts == 0 then
            self:notify("Already up to date")
        else
            self:notify("Sync complete\n" .. summary)
        end
    end)
end

-- Sync all books from the reading history that have highlights.
function NotionSync:onSyncAllBooksRequested()
    if not self:isConfigured() then return end
    self:runOnline(function(task)
        task.stop_question = "Stop syncing?\n\nThe next sync continues from here."
        task:step("Looking for highlights...", true)
        self:loadSyncState()

        -- The open book's latest highlights may not have been saved yet.
        local open_book = BookSource.fromReader(self.ui)

        local books = {}
        for i, path in ipairs(BookSource.history()) do
            local book
            if open_book and open_book.file == path then
                book = next(open_book.annotations) ~= nil and open_book or nil
            else
                book = BookSource.fromSidecar(path)
            end
            books[#books + 1] = book
            if i % 20 == 0 and not task:step() then
                self:notify("Sync stopped")
                return
            end
        end
        if #books == 0 then
            self:notify("No books with highlights found")
            return
        end

        local synced, up_to_date, failed_books, done = 0, 0, 0, 0
        local new, updated, removed, failed = 0, 0, 0, 0
        local last_error, interrupted

        for i, book in ipairs(books) do
            -- One broken book must not stop the rest of the sync.
            local ok, result = xpcall(function()
                if book.prepare then book:prepare() end
                return self:syncBook(task, book, { book_number = i, book_count = #books }, true)
            end, function(e) return debug.traceback(tostring(e)) end)
            if not ok then
                logger.err("Crash while syncing " .. book.file .. ": " .. result)
                result = { success = false, msg = result:match("^[^\n]*") }
            end
            books[i] = false  -- no longer needed
            if result.next_state then
                self:saveBookSyncState(book.file, result.next_state)
            end

            if not result.success then
                failed_books = failed_books + 1
                last_error = SyncProgressDialog.bookName(book.file) .. ": " .. result.msg
                logger.warn("Failed to sync " .. book.file .. ": " .. result.msg)
            else
                new, updated = new + result.new, updated + result.updated
                removed, failed = removed + result.removed, failed + result.failed
                last_error = result.last_error or result.stopped or last_error
                if result.unchanged then
                    up_to_date = up_to_date + 1
                elseif not result.stopped then
                    synced = synced + 1
                end
            end
            if result.fatal or task.stopped then
                interrupted = true
                break
            end
            done = i
        end

        local lines = {
            task.stopped and "Sync stopped" or interrupted and "Sync interrupted"
                or (failed + failed_books > 0) and "Synced with errors" or "Sync complete",
            string.format("Books: %d synced, %d already up to date", synced, up_to_date),
            string.format("Highlights: %d new, %d updated, %d removed", new, updated, removed),
        }
        if failed > 0 then lines[#lines + 1] = "Failed highlights: " .. failed end
        if interrupted then
            lines[#lines + 1] = "Books not synced yet: " .. (#books - done)
        elseif failed_books > 0 then
            lines[#lines + 1] = "Failed books: " .. failed_books
        end

        if last_error and not task.stopped then
            lines[#lines + 1] = "\n" .. last_error .. "\n\nThe next sync tries again."
            self:notifyError(table.concat(lines, "\n"))
        else
            self:notify(table.concat(lines, "\n"))
        end
    end)
end

-- =========================================================
-- IN-APP UPDATES
-- =========================================================

-- Check GitHub for a newer release. opts.silent: only speak up if there is one,
-- and never turn Wi-Fi on.
function NotionSync:checkForUpdates(opts)
    local silent = opts and opts.silent

    local function check(task)
        if not silent then task:step("Checking for updates...", true) end
        local tag, err = UpdateManager.getLatestTag({
            single_try = silent,
            wait = function(seconds) task:wait(seconds) end,
        })
        self.config.last_update_check = os.time()
        self:saveConfig()

        if not tag then
            if not silent then self:notifyError("Could not check for updates:\n" .. tostring(err)) end
        elseif not UpdateManager.isNewer(tag, self.version) then
            if not silent then self:notify("You're up to date (v" .. self.version .. ")") end
        elseif not (silent and self.config.skipped_version == tag) then
            self:promptUpdate(tag)
        end
    end

    if silent then
        BackgroundTask.run(check)
    else
        self:runOnline(check)
    end
end

-- Ask the user whether to install the newer release.
function NotionSync:promptUpdate(tag)
    self:showLater(ConfirmBox:new{
        text = "A new version of NotionSync is available.\n\n"
            .. "Installed: v" .. self.version .. "\n"
            .. "Available: " .. tag .. "\n\n"
            .. "Update now over Wi-Fi?",
        ok_text = "Update",
        ok_callback = function() self:performUpdate(tag) end,
        cancel_text = "Later",
        other_buttons = {{
            {
                text = "Skip this version",
                callback = function()
                    self.config.skipped_version = tag
                    self:saveConfig()
                    self:notify("Skipped " .. tag .. ". You won't be reminded about it again.")
                end,
            },
        }},
    })
end

function NotionSync:performUpdate(tag)
    self:runOnline(function(task)
        task:step("Preparing update...", true)
        local files, err = UpdateManager.download(tag, {
            installed_version = self.version,
            wait = function(seconds) task:wait(seconds) end,
            on_progress = function(i, count, name)
                task:step("Downloading " .. tag .. "\n" .. i .. " / " .. count .. "  (" .. name .. ")")
            end,
        })
        local ok = files ~= nil
        if ok then
            task:step("Installing update...", true)
            ok, err = UpdateManager.install(files, self.plugin_dir)
        end
        if not ok then
            logger.err("Update failed: " .. tostring(err))
            self:notifyError("Update failed:\n" .. tostring(err))
            return
        end

        self.config.skipped_version = ""
        self:saveConfig()
        local message = "NotionSync " .. tag .. " was installed. KOReader needs to be restarted to use it."
        UIManager:askForRestart(message)
    end)
end

return NotionSync
