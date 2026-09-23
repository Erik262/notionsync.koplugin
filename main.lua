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
    "custom_logger", "menus", "get_highlights", "notion_client",
    "sync_manager", "sync_progress_dialog", "sync_state_store",
    "update_manager",
}) do
    package.loaded[name] = nil
end

local logger = require("custom_logger")
local Menus = require("menus")
local GetHighlights = require("get_highlights")
local NotionClient = require("notion_client")
local SyncManager = require("sync_manager")
local SyncProgressDialog = require("sync_progress_dialog")
local SyncStateStore = require("sync_state_store")
local UpdateManager = require("update_manager")

local function getPluginDir()
    local source = debug.getinfo(1, "S").source or ""
    if source:sub(1, 1) == "@" then
        source = source:sub(2)
    end
    return source:match("^(.*)/[^/]+$") or "."
end

local function joinPath(...)
    local parts = { ... }
    return table.concat(parts, "/")
end

-- Write a file so that a crash or power loss mid-write leaves either the old
-- or the new contents, never a truncated file.
local function writeFileAtomic(path, contents)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "w")
    if not f then return nil, err end
    local ok, write_err = f:write(contents)
    if ok then ok, write_err = f:flush() end
    f:close()
    if not ok then
        os.remove(tmp)
        return nil, write_err
    end
    local renamed, rename_err = os.rename(tmp, path)
    if not renamed then
        os.remove(tmp)
        return nil, rename_err
    end
    return true
end

local function loadLuaTable(path)
    local chunk, err = loadfile(path)
    if not chunk then
        return nil, err
    end

    local ok, result = pcall(chunk)
    if not ok then
        return nil, result
    end
    if type(result) ~= "table" then
        return nil, "Config must return a table"
    end

    return result
end

-- Installed plugin version. MUST be bumped to match each GitHub release tag,
-- otherwise the in-app updater cannot tell when a newer release is available.
local PLUGIN_VERSION = "1.2.0"

local NotionSync = WidgetContainer:new{
    name = "NotionSync",
    version = PLUGIN_VERSION,
    config = {
        notion_token = "",
        database_id = "",
        notion_version = "2022-06-28",
        metadata_sync = true,
        auto_update_check = true,
        skipped_version = "",
        last_update_check = 0,
    },
    client = nil,
    plugin_dir = nil,
    config_file = nil,
    credentials_file = nil,
    sync_state_file = nil,
    sync_state = nil,
}

function NotionSync:init()
    self.plugin_dir = getPluginDir()
    self.config_file = joinPath(self.plugin_dir, "config.json")
    self.legacy_credentials_file = joinPath(self.plugin_dir, "notion_credentials.lua")
    self.credentials_file = self:getCredentialsPath()
    self.sync_state_file = joinPath(self.plugin_dir, "sync_state.lua")

    self.ui.menu:registerToMainMenu(self)
    self:loadConfig()
    self:loadSyncState()

    Dispatcher:registerAction("notionsync_current_book", {
        category = "none",
        event = "NotionSyncTrigger",
        title = "NotionSync: Sync Current Book",
        general = true,
    })

    -- Quietly check for a newer release shortly after startup. This never turns
    -- Wi-Fi on by itself (it only checks when already online) and runs at most
    -- once per day, so it stays out of the way.
    if self.config.auto_update_check ~= false then
        UIManager:scheduleIn(8, function()
            local now = os.time()
            local last = self.config.last_update_check or 0
            if NetworkMgr:isOnline() and (now - last) > 86400 then
                self:checkForUpdates({ silent = true })
            end
        end)
    end
end

function NotionSync:addToMainMenu(menu_items)
    Menus.register(self, menu_items)
end

function NotionSync:onNotionSyncTrigger()
    self:onSyncRequested()
end

-- =========================================================
-- CONFIGURATION LOGIC
-- =========================================================

-- Credentials are stored OUTSIDE the plugin folder (in KOReader's settings
-- directory) so that updating or reinstalling the plugin never overwrites the
-- user's Notion token and database ID. Falls back to the old in-plugin
-- location only if the settings directory cannot be resolved.
function NotionSync:getCredentialsPath()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and DataStorage and DataStorage.getSettingsDir then
        local settings_dir = DataStorage:getSettingsDir()
        if settings_dir and settings_dir ~= "" then
            return joinPath(settings_dir, "notionsync_credentials.lua")
        end
    end
    return self.legacy_credentials_file
end

function NotionSync:loadConfig()
    local loaded_anything = false

    local file = io.open(self.config_file, "r")
    if file then
        local content = file:read("*a")
        file:close()
        local ok, loaded = pcall(json.decode, content)
        if not ok or type(loaded) ~= "table" then
            -- A damaged config must not stop the plugin from loading; it is
            -- rewritten with defaults below.
            logger.warn("NotionSync: Ignoring unreadable config.json: " .. tostring(loaded))
            loaded = nil
        end
        if loaded then
            if loaded.database_id ~= nil then
                self.config.database_id = loaded.database_id or ""
            end
            if loaded.notion_version ~= nil and loaded.notion_version ~= "" then
                self.config.notion_version = loaded.notion_version
            end
            if loaded.metadata_sync ~= nil then
                self.config.metadata_sync = loaded.metadata_sync and true or false
            end
            if loaded.auto_update_check ~= nil then
                self.config.auto_update_check = loaded.auto_update_check and true or false
            end
            if loaded.skipped_version ~= nil then
                self.config.skipped_version = loaded.skipped_version or ""
            end
            if loaded.last_update_check ~= nil then
                self.config.last_update_check = tonumber(loaded.last_update_check) or 0
            end
            if loaded.notion_token ~= nil and loaded.notion_token ~= "" then
                self.config.notion_token = loaded.notion_token
            end
            loaded_anything = true
        end
    end

    local migrated = false
    local credentials, cred_err = loadLuaTable(self.credentials_file)
    if not credentials and self.credentials_file ~= self.legacy_credentials_file then
        -- One-time migration: pull credentials saved by older versions from
        -- inside the plugin folder into the new external location.
        local legacy = loadLuaTable(self.legacy_credentials_file)
        if legacy and ((legacy.notion_token and legacy.notion_token ~= "")
                or (legacy.database_id and legacy.database_id ~= "")) then
            credentials = legacy
            migrated = true
        end
    end

    if credentials then
        if credentials.notion_token ~= nil then
            self.config.notion_token = credentials.notion_token or ""
        end
        if credentials.database_id ~= nil then
            self.config.database_id = credentials.database_id or ""
        end
        if credentials.notion_version ~= nil and credentials.notion_version ~= "" then
            self.config.notion_version = credentials.notion_version
        end
        loaded_anything = true
    elseif cred_err and not tostring(cred_err):match("No such file") then
        logger.warn("NotionSync: Could not load credentials file: " .. tostring(cred_err))
    end

    -- Persist on first run (creates config) or after migrating credentials to
    -- the new external location.
    if not loaded_anything or migrated then
        self:saveConfig()
    end

    if self.config.notion_token and self.config.notion_token ~= "" then
        self.client = NotionClient:new(self.config)
    end
end

function NotionSync:saveConfig()
    local ok, err = writeFileAtomic(self.config_file, json.encode({
        notion_version = self.config.notion_version or "2022-06-28",
        metadata_sync = self.config.metadata_sync and true or false,
        auto_update_check = self.config.auto_update_check ~= false,
        skipped_version = self.config.skipped_version or "",
        last_update_check = self.config.last_update_check or 0
    }))
    if not ok then
        logger.err("NotionSync: Could not save config.json: " .. tostring(err))
        self:notify("Error saving config.json")
        return
    end

    ok, err = writeFileAtomic(self.credentials_file, string.format(
        "return {\n    notion_token = %q,\n    database_id = %q,\n    notion_version = %q,\n}\n",
        self.config.notion_token or "",
        self.config.database_id or "",
        self.config.notion_version or "2022-06-28"
    ))
    if not ok then
        logger.err("NotionSync: Could not save credentials: " .. tostring(err))
        self:notify("Error saving Notion credentials")
        return
    end

    if self.config.notion_token and self.config.notion_token ~= "" then
        self.client = NotionClient:new(self.config)
    else
        self.client = nil
    end
end

function NotionSync:loadSyncState()
    local state, err = SyncStateStore.load(self.sync_state_file)
    if not state then
        -- Set the unreadable file aside rather than overwriting it on the next
        -- save; the mappings are rebuilt from Notion on the next sync.
        local backup = self.sync_state_file .. ".bad"
        os.remove(backup)
        local moved = os.rename(self.sync_state_file, backup)
        logger.warn("NotionSync: Could not load sync state: " .. tostring(err)
            .. (moved and ("; moved it to " .. backup) or ""))
        self.sync_state = { books = {} }
        return
    end

    state.books = state.books or {}
    self.sync_state = state
end

function NotionSync:getBookSyncState(file_path)
    if not file_path or not self.sync_state or type(self.sync_state.books) ~= "table" then
        return nil
    end

    return self.sync_state.books[file_path]
end

function NotionSync:saveBookSyncState(file_path, book_state)
    if not file_path or not book_state then
        return
    end

    self.sync_state = self.sync_state or {}
    self.sync_state.books = self.sync_state.books or {}
    self.sync_state.books[file_path] = book_state

    local ok, err = SyncStateStore.save(self.sync_state_file, self.sync_state)
    if not ok then
        logger.warn("NotionSync: Could not save sync state: " .. tostring(err))
    end
end

function NotionSync:showConfigMenu()
    local db_info = "Not Configured"
    if self.config.database_id and self.config.database_id ~= "" then
        db_info = "Configured (" .. self.config.database_id:sub(1, 4) .. "...)"
    end

    local token_info = "Not Set"
    if self.config.notion_token and self.config.notion_token ~= "" then
        token_info = "Set (Ends in ..." .. self.config.notion_token:sub(-4) .. ")"
    end

    local metadata_info = self.config.metadata_sync and "Enabled" or "Disabled"
    local autoupdate_info = (self.config.auto_update_check ~= false) and "Enabled" or "Disabled"

    local settings_menu -- Forward declaration
    
    settings_menu = Menu:new{
        title = "NotionSync Settings",
        item_table = {
            {
                text = "Set Notion Token",
                sub_text = token_info,
                callback = function() 
                    self:promptForToken(settings_menu) 
                end
            },
            {
                text = "Select Database",
                sub_text = db_info,
                callback = function() 
                    self:promptForDatabase(settings_menu) 
                end
            },
            {
                text = "Metadata Sync",
                sub_text = metadata_info,
                callback = function()
                    self.config.metadata_sync = not self.config.metadata_sync
                    self:saveConfig()
                    self:notify("Metadata Sync " .. (self.config.metadata_sync and "Enabled" or "Disabled"))
                    if settings_menu then UIManager:close(settings_menu) end
                    self:showConfigMenu()
                end
            },
            {
                text = "Check for Updates",
                sub_text = "Installed: v" .. tostring(self.version),
                callback = function()
                    if settings_menu then UIManager:close(settings_menu) end
                    self:checkForUpdates({ silent = false })
                end,
            },
            {
                text = "Check for Updates on Startup",
                sub_text = autoupdate_info,
                callback = function()
                    self.config.auto_update_check = not (self.config.auto_update_check ~= false)
                    self:saveConfig()
                    self:notify("Startup update check "
                        .. ((self.config.auto_update_check ~= false) and "Enabled" or "Disabled"))
                    if settings_menu then UIManager:close(settings_menu) end
                    self:showConfigMenu()
                end,
            },
            {
                text = "Credentials File",
                sub_text = self.credentials_file,
                callback = function()
                    self:notify(self.credentials_file)
                end,
            }
        }
    }
    UIManager:show(settings_menu)
end

function NotionSync:promptForToken(parent_menu)
    local input_dialog
    input_dialog = InputDialog:new{
        title = "Enter Notion Integration Token",
        input = self.config.notion_token,
        buttons = {
            {
                {
                    text = "Cancel",
                    id = "close",
                    callback = function()
                        UIManager:close(input_dialog)
                    end
                },
                {
                    text = "Save",
                    callback = function()
                        local token = input_dialog:getInputValue()
                        if token and token ~= "" then
                            self.config.notion_token = token
                            self:saveConfig()
                            self:notify("Token Saved")
                            if parent_menu then UIManager:close(parent_menu) end
                            self:showConfigMenu()
                        end
                        UIManager:close(input_dialog)
                    end
                }
            }
        }
    }
    UIManager:show(input_dialog)
    input_dialog:onShowKeyboard()
end

function NotionSync:promptForDatabase(parent_menu)
    if not NetworkMgr:isOnline() then self:notify("Enable Wi-Fi first") return end
    if not self.client then self:notify("Set Token first!") return end

    -- 1. Show Persistent Loading Popup
    local loading_popup = InfoMessage:new{
        text = "Fetching Databases...",
        timeout = nil, -- Persistent
    }
    UIManager:show(loading_popup)

    -- 2. Create Coroutine
    local co = coroutine.create(function()
        -- IMPORTANT: Yield immediately to allow the popup to draw on screen
        coroutine.yield()

        -- Now perform the blocking network request
        local res, err = self.client:listDatabases()
        
        -- Close the loading popup immediately after data returns
        if loading_popup then UIManager:close(loading_popup) end

        if not res or not res.results then
            self:notify("Error: " .. tostring(err))
            return
        end

        local db_list = {}
        local db_menu -- Forward declaration

        for _, item in ipairs(res.results) do
            local parts = {}
            for _, segment in ipairs(item.title or {}) do
                parts[#parts + 1] = segment.plain_text or ""
            end
            local title = table.concat(parts)
            if title == "" then title = "Untitled" end
            
            table.insert(db_list, {
                text = title,
                callback = function()
                    self.config.database_id = item.id
                    self:saveConfig()
                    
                    if db_menu then UIManager:close(db_menu) end
                    self:notify("Selected: " .. title)
                    
                    if parent_menu then UIManager:close(parent_menu) end
                    self:showConfigMenu()
                end
            })
        end

        if #db_list == 0 then
            self:notify("No databases found accessible by this token.")
        else
            -- Show the Menu (Yielding first ensures cleanup of previous popup)
            coroutine.yield()
            local show_menu = function()
                db_menu = Menu:new{
                    title = "Select Target Database",
                    item_table = db_list
                }
                UIManager:show(db_menu)
            end
            UIManager:nextTick(show_menu)
        end
    end)

    -- 3. Pump the coroutine
    local function pump()
        if coroutine.status(co) == "suspended" then
            local status, res = coroutine.resume(co)
            if not status then
                if loading_popup then UIManager:close(loading_popup) end
                logger.err("NotionSync DB List Crash: " .. tostring(res))
                self:notify("Crash: " .. tostring(res))
            else
                UIManager:nextTick(pump)
            end
        end
    end
    UIManager:nextTick(pump)
end

-- =========================================================
-- SYNC LOGIC
-- =========================================================

function NotionSync:notify(msg)
    UIManager:nextTick(function()
        UIManager:show(InfoMessage:new{
            text = msg,
            timeout = 3
        })
    end)
end

function NotionSync:updateProgressPopup(dialog_ref, dialog_input)
    if dialog_ref[1] then
        UIManager:close(dialog_ref[1])
    end

    dialog_ref[1] = InfoMessage:new{
        text = SyncProgressDialog.buildMessage(dialog_input),
        timeout = nil,
    }
    UIManager:show(dialog_ref[1])
end

function NotionSync:closeProgressPopup(dialog_ref)
    if dialog_ref[1] then
        UIManager:close(dialog_ref[1])
        dialog_ref[1] = nil
    end
end

-- =========================================================
-- IN-APP UPDATER
-- =========================================================

function NotionSync:disableWifiIfEnabled(enabled)
    if not enabled then return end
    pcall(function()
        if NetworkMgr.disableWifi then
            NetworkMgr:disableWifi()
        elseif NetworkMgr.turnOffWifi then
            NetworkMgr:turnOffWifi()
        elseif NetworkMgr.setWifiState then
            NetworkMgr:setWifiState(false)
        end
    end)
end

-- Ensure Wi-Fi is online, then call callback(enabled_by_us). enabled_by_us is
-- true if we had to turn Wi-Fi on (so the caller knows to turn it back off).
function NotionSync:ensureWifi(callback)
    if NetworkMgr:isOnline() then
        callback(false)
        return
    end

    local ok = pcall(function() NetworkMgr:enableWifi() end)
    if not ok then
        self:notify("Failed to turn Wi-Fi on")
        return
    end

    local waiting = InfoMessage:new{ text = "Turning Wi-Fi on...", timeout = nil }
    UIManager:show(waiting)

    local attempts = 0
    local function poll()
        if NetworkMgr:isOnline() then
            UIManager:close(waiting)
            callback(true)
            return
        end
        attempts = attempts + 1
        if attempts > 40 then
            UIManager:close(waiting)
            self:disableWifiIfEnabled(true)
            self:notify("Wi-Fi did not come online")
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    UIManager:scheduleIn(0.5, poll)
end

-- Check GitHub for a newer release. opts.silent suppresses "up to date" /
-- failure messages and never turns Wi-Fi on by itself.
function NotionSync:checkForUpdates(opts)
    opts = opts or {}
    local silent = opts.silent and true or false

    local function doCheck(enabled_by_us)
        local checking
        if not silent then
            checking = InfoMessage:new{ text = "Checking for updates...", timeout = nil }
            UIManager:show(checking)
        end

        local latest, err = UpdateManager.getLatestRelease(silent)

        if checking then UIManager:close(checking) end

        -- Remember when we last checked so the daily silent check backs off.
        self.config.last_update_check = os.time()
        self:saveConfig()

        if not latest then
            self:disableWifiIfEnabled(enabled_by_us)
            if silent then
                logger.warn("NotionSync: silent update check failed: " .. tostring(err))
            else
                self:notify("Update check failed: " .. tostring(err))
            end
            return
        end

        if not UpdateManager.isNewer(latest.tag, self.version) then
            self:disableWifiIfEnabled(enabled_by_us)
            if not silent then
                self:notify("You're up to date (v" .. tostring(self.version) .. ")")
            end
            return
        end

        if silent and self.config.skipped_version == latest.tag then
            self:disableWifiIfEnabled(enabled_by_us)
            return
        end

        self:promptUpdate(latest, enabled_by_us)
    end

    if NetworkMgr:isOnline() then
        UIManager:nextTick(function() doCheck(false) end)
    elseif silent then
        return  -- never enable Wi-Fi for a background check
    else
        self:ensureWifi(doCheck)
    end
end

-- Ask the user whether to install the newer release.
function NotionSync:promptUpdate(latest, enabled_by_us)
    local text = "A new version of NotionSync is available.\n\n"
        .. "Installed: v" .. tostring(self.version) .. "\n"
        .. "Available: " .. tostring(latest.tag) .. "\n\n"
        .. "Update now over Wi-Fi?"

    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = "Update",
        ok_callback = function()
            self:performUpdate(latest, enabled_by_us)
        end,
        -- Tapping outside the dialog also ends up here, so this must not skip
        -- the version.
        cancel_text = "Later",
        cancel_callback = function()
            self:disableWifiIfEnabled(enabled_by_us)
        end,
        other_buttons = {{
            {
                text = "Skip this version",
                callback = function()
                    self.config.skipped_version = latest.tag
                    self:saveConfig()
                    self:disableWifiIfEnabled(enabled_by_us)
                    self:notify("Skipped " .. tostring(latest.tag) .. ". You won't be reminded about it again.")
                end,
            },
        }},
    })
end

-- Check a downloaded file before it is installed.
local function verifyDownload(name, data, expected_sha)
    if expected_sha then
        local actual = UpdateManager.gitBlobSha(data)
        if actual and actual ~= expected_sha:lower() then
            return nil, name .. " was corrupted in transit"
        end
    end
    if name:match("%.lua$") then
        local chunk, err = (loadstring or load)(data, "=" .. name)
        if not chunk then
            return nil, name .. " does not compile: " .. tostring(err)
        end
    end
    return true
end

local function writeFile(path, data)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    local ok, write_err = f:write(data)
    if ok then ok, write_err = f:flush() end
    f:close()
    if not ok then return nil, write_err end
    return true
end

-- Download the release, verify every file, then install it. Nothing in the
-- plugin folder changes unless every file downloaded, verified and was staged.
function NotionSync:performUpdate(latest, enabled_by_us)
    local popup = { nil }
    local function show(text)
        if popup[1] then UIManager:close(popup[1]) end
        popup[1] = InfoMessage:new{ text = text, timeout = nil }
        UIManager:show(popup[1])
    end
    local function closePopup()
        if popup[1] then UIManager:close(popup[1]); popup[1] = nil end
    end
    local function releaseWifi()
        if enabled_by_us then
            self:disableWifiIfEnabled(true)
            enabled_by_us = false
        end
    end
    local function fail(msg)
        closePopup()
        releaseWifi()
        logger.err("NotionSync update failed: " .. tostring(msg))
        self:notify("Update failed: " .. tostring(msg))
    end

    local co = coroutine.create(function()
        show("Preparing update...")
        coroutine.yield()

        local files, err = UpdateManager.listReleaseFiles(latest.tag)
        if not files then
            return fail(err)
        end

        local contents, has = {}, {}
        for i, f in ipairs(files) do
            if f.name:find("[/\\]") or f.name:find("..", 1, true) then
                return fail("unexpected file name in release: " .. f.name)
            end
            show("Downloading " .. tostring(latest.tag) .. "\n"
                .. i .. " / " .. #files .. "  (" .. f.name .. ")")
            coroutine.yield()
            local data, derr = UpdateManager.fetchFile(f.url)
            if not data then
                return fail("could not download " .. f.name .. ": " .. tostring(derr))
            end
            local ok, verr = verifyDownload(f.name, data, f.sha)
            if not ok then
                return fail(verr)
            end
            contents[#contents + 1] = { name = f.name, data = data }
            has[f.name] = data
        end
        releaseWifi()  -- everything is in memory now

        if not (has["main.lua"] and has["_meta.lua"]) then
            return fail(tostring(latest.tag) .. " does not look like a NotionSync release")
        end
        -- A release whose main.lua wasn't bumped would be offered again after
        -- installing it, forever.
        local declared = UpdateManager.declaredVersion(has["main.lua"])
        if not declared or not UpdateManager.isNewer(declared, self.version) then
            return fail(tostring(latest.tag) .. " contains version " .. tostring(declared)
                .. ", which is not newer than " .. tostring(self.version))
        end

        show("Installing update...")
        coroutine.yield()

        -- Stage all files first, so a failed write (e.g. full storage) can't
        -- leave a mix of old and new files behind.
        for i, file in ipairs(contents) do
            file.path = joinPath(self.plugin_dir, file.name)
            file.staged = file.path .. ".new"
            local ok, werr = writeFile(file.staged, file.data)
            if not ok then
                for j = 1, i do os.remove(contents[j].staged) end
                return fail("could not write " .. file.name .. ": " .. tostring(werr))
            end
        end
        -- Swap them in, main.lua last.
        table.sort(contents, function(a, b)
            return (a.name == "main.lua" and 1 or 0) < (b.name == "main.lua" and 1 or 0)
        end)
        for _, file in ipairs(contents) do
            local ok, rerr = os.rename(file.staged, file.path)
            if not ok then
                for _, other in ipairs(contents) do os.remove(other.staged) end
                return fail("could not replace " .. file.name .. " (" .. tostring(rerr)
                    .. "). Please reinstall the plugin manually.")
            end
        end

        closePopup()
        self.config.skipped_version = ""
        self:saveConfig()

        UIManager:show(InfoMessage:new{
            text = "NotionSync " .. tostring(latest.tag) .. " installed.\n\n"
                .. "Please fully close and reopen KOReader to finish updating.",
            timeout = nil,
        })
    end)

    local function pump()
        if coroutine.status(co) == "suspended" then
            local ok, res = coroutine.resume(co)
            if not ok then
                fail("crash: " .. tostring(res))
            else
                UIManager:nextTick(pump)
            end
        end
    end
    UIManager:nextTick(pump)
end

function NotionSync:withManagedWifi(sync_mode, sync_func)
    if type(sync_mode) == "function" then
        sync_func = sync_mode
        sync_mode = "bulk"
    end

    local dialog_ref = { nil }
    local wifi_enabled_by_plugin = false

    local co = coroutine.create(function()
        if not NetworkMgr:isOnline() then
            self:updateProgressPopup(dialog_ref, {
                mode = sync_mode,
                stage = "enabling_wifi",
            })
            coroutine.yield()
            wifi_enabled_by_plugin = true
            local ok = pcall(function()
                NetworkMgr:enableWifi()
            end)
            if not ok then
                self:closeProgressPopup(dialog_ref)
                self:notify("Failed to turn Wi-Fi on")
                return
            end

            local attempts = 0
            while not NetworkMgr:isOnline() and attempts < 30 do
                attempts = attempts + 1
                self:updateProgressPopup(dialog_ref, {
                    mode = sync_mode,
                    stage = "waiting_for_wifi",
                })
                coroutine.yield()
            end

            if not NetworkMgr:isOnline() then
                self:closeProgressPopup(dialog_ref)
                self:notify("Wi-Fi did not come online")
                return
            end
        end

        self:updateProgressPopup(dialog_ref, {
            mode = sync_mode,
            stage = "preparing",
        })
        coroutine.yield()

        local ok, err = pcall(sync_func, dialog_ref)

        if wifi_enabled_by_plugin then
            self:updateProgressPopup(dialog_ref, {
                mode = sync_mode,
                stage = "disabling_wifi",
            })
            coroutine.yield()
            pcall(function()
                if NetworkMgr.disableWifi then
                    NetworkMgr:disableWifi()
                elseif NetworkMgr.turnOffWifi then
                    NetworkMgr:turnOffWifi()
                elseif NetworkMgr.setWifiState then
                    NetworkMgr:setWifiState(false)
                end
            end)
        end

        self:closeProgressPopup(dialog_ref)

        if not ok then
            logger.err("NotionSync Managed Sync Crash: " .. tostring(err))
            self:notify("Crash: " .. tostring(err))
        end
    end)

    local function pump()
        if coroutine.status(co) == "suspended" then
            local status, res = coroutine.resume(co)
            if not status then
                self:closeProgressPopup(dialog_ref)
                logger.err("NotionSync Pump Crash: " .. tostring(res))
                self:notify("Crash: " .. tostring(res))
            else
                UIManager:nextTick(pump)
            end
        end
    end

    UIManager:nextTick(pump)
end

-- Helper function to calculate progress from document
local function openDocSettings(file_path)
    local ok, doc_settings = pcall(function()
        return require("docsettings"):open(file_path)
    end)
    return ok and doc_settings or nil
end

-- Reading progress between 0 and 1, rounded down to two decimals.
-- A book opened only for syncing sits on its first page, so for those only the
-- saved reading position is meaningful (from_saved_position).
local function calculateProgress(doc, from_saved_position)
    local progress

    if not from_saved_position then
        pcall(function()
            local current_page, total_pages = 0, 0
            if doc.info and doc.info.summary then
                current_page = tonumber(doc.info.summary.curr_page) or 0
                total_pages = tonumber(doc.info.summary.num_pages) or 0
            end
            if total_pages == 0 and doc.getTotalPages then
                total_pages = tonumber(doc:getTotalPages()) or 0
            elseif total_pages == 0 and doc.info and doc.info.number_of_pages then
                total_pages = tonumber(doc.info.number_of_pages) or 0
            end
            if current_page == 0 and doc.getCurrentPage then
                current_page = tonumber(doc:getCurrentPage()) or 0
            end
            if total_pages > 0 and current_page > 0 then
                progress = current_page / total_pages
            end
        end)
    end

    if not progress then
        local pf = (doc.settings and doc.settings.percent_finished)
            or doc.percent_finished
            or (doc.props and doc.props.percent_finished)
        if not pf and doc.file then
            -- DocSettings knows where the sidecar file lives (next to the book,
            -- or in KOReader's central metadata folder, depending on settings).
            local doc_settings = openDocSettings(doc.file)
            pf = doc_settings and doc_settings:readSetting("percent_finished")
        end
        progress = tonumber(pf)
    end

    if not progress or progress ~= progress then return 0 end
    progress = math.max(0, math.min(1, progress))
    return math.floor(progress * 100) / 100
end

-- True if a legacy bookmark's text is KOReader's automatic label rather than a
-- note the user wrote.
local function isAutoBookmarkText(text, highlighted_text)
    return text == highlighted_text or text:match("^Page %S+ .* @ %d%d%d%d%-%d%d%-%d%d") ~= nil
end

-- A book's annotations as stored in its sidecar settings. Current KOReader
-- keeps one "annotations" list. Books not opened since the 2024 migration
-- still have the older "bookmarks" + "highlight" pair, converted here the way
-- KOReader converts them (text in bookmark.notes, the user's note in .text).
local function readAnnotations(doc_settings)
    local annotations = doc_settings:readSetting("annotations")
    if type(annotations) == "table" and next(annotations) ~= nil then
        return annotations
    end

    local bookmarks = doc_settings:readSetting("bookmarks")
    local highlights = doc_settings:readSetting("highlight")
    bookmarks = type(bookmarks) == "table" and bookmarks or {}
    highlights = type(highlights) == "table" and highlights or {}

    -- Page number and text of each legacy highlight, by creation time.
    local by_datetime = {}
    for pageno, list in pairs(highlights) do
        if type(list) == "table" then
            for _, hl in ipairs(list) do
                if type(hl) == "table" and hl.datetime then
                    by_datetime[hl.datetime] = { pageno = tonumber(pageno), text = hl.text, chapter = hl.chapter }
                end
            end
        end
    end

    local converted, seen = {}, {}
    for _, bm in ipairs(bookmarks) do
        if type(bm) == "table" and bm.highlighted and bm.datetime then
            local hl = by_datetime[bm.datetime] or {}
            local note
            if type(bm.text) == "string" and bm.text ~= "" and not isAutoBookmarkText(bm.text, bm.notes) then
                note = bm.text
            end
            converted[#converted + 1] = {
                datetime = bm.datetime,
                text = bm.notes or hl.text,
                note = note,
                chapter = bm.chapter or hl.chapter,
                pageno = hl.pageno or (type(bm.page) == "number" and bm.page or nil),
            }
            seen[bm.datetime] = true
        end
    end
    -- Very old highlights that were never added to the bookmarks list.
    for datetime, hl in pairs(by_datetime) do
        if not seen[datetime] then
            converted[#converted + 1] = { datetime = datetime, text = hl.text, chapter = hl.chapter, pageno = hl.pageno }
        end
    end
    table.sort(converted, function(a, b) return a.datetime < b.datetime end)
    return converted
end

local function loadAnnotationsForPath(file_path)
    if not file_path then return nil end
    local doc_settings = openDocSettings(file_path)
    if not doc_settings then return nil end
    return readAnnotations(doc_settings)
end

-- Everything syncing needs from a book, read from its sidecar settings instead
-- of opening the book: opening and parsing every book made Sync All slow and
-- memory-hungry. KOReader stores doc_props as exactly document:getProps() when
-- a book is opened, so titles match a single-book sync of the same file.
local function docFromSettings(file_path, doc_settings)
    local props = doc_settings:readSetting("doc_props")
    if type(props) ~= "table" or type(props.title) ~= "string" or props.title == "" then
        return nil
    end
    local summary = doc_settings:readSetting("summary")
    return {
        file = file_path,
        getProps = function() return props end,
        info = {
            number_of_pages = doc_settings:readSetting("doc_pages"),
            summary = type(summary) == "table" and summary or nil,
        },
        settings = { percent_finished = doc_settings:readSetting("percent_finished") },
    }
end

-- Returns a document-like object for syncing, and whether a real document was
-- opened (which the caller must close).
local function loadBookForSync(file_path)
    local lfs = require("libs/libkoreader-lfs")
    if not lfs.attributes(file_path, "mode") then
        logger.warn("NotionSync: File does not exist: " .. tostring(file_path))
        return nil, false
    end

    local doc_settings = openDocSettings(file_path)
    local doc = doc_settings and docFromSettings(file_path, doc_settings)
    if doc then return doc, false end

    -- No saved metadata: open the book itself (slow, but only for these).
    pcall(function()
        doc = require("document/documentregistry"):openDocument(file_path)
        if doc and doc.loadDocument then
            pcall(doc.loadDocument, doc)
        end
        if doc and not doc.file then
            doc.file = file_path
        end
    end)
    return doc, doc ~= nil
end

-- Sync one book. opts.skip_unchanged / opts.from_saved_position are used by
-- Sync All (see SyncManager.sync and calculateProgress).
function NotionSync:syncOneBook(doc, annotations, yield_func, opts)
    opts = opts or {}
    if not doc then
        return { success = false, msg = "No document" }
    end

    local payload, err = GetHighlights.transform(doc, annotations)
    if not payload then
        return { success = false, msg = err or "Error extracting highlights" }
    end

    payload.progress = calculateProgress(doc, opts.from_saved_position)

    local result = SyncManager.sync(
        self.client,
        payload,
        nil,
        yield_func,
        self:getBookSyncState(doc.file),
        { skip_unchanged = opts.skip_unchanged }
    )

    if result and result.success and result.next_state and not result.unchanged then
        self:saveBookSyncState(doc.file, result.next_state)
    end

    return result
end

-- Files in KOReader's reading history, most recent first.
function NotionSync:getAllBooks()
    local entries
    pcall(function()
        local ReadHistory = require("readhistory")
        if ReadHistory.reload then ReadHistory:reload() end
        entries = ReadHistory.hist
    end)

    if type(entries) ~= "table" or next(entries) == nil then
        entries = nil
        local paths = {}
        pcall(function()
            paths[#paths + 1] = require("datastorage"):getDataDir() .. "/history.lua"
        end)
        paths[#paths + 1] = "./history.lua"
        local home = os.getenv("HOME")
        if home and home ~= "" then
            paths[#paths + 1] = home .. "/.local/share/koreader/history.lua"
        end
        for _, path in ipairs(paths) do
            local chunk = loadfile(path)
            if chunk then
                local ok, result = pcall(chunk)
                if ok and type(result) == "table" then
                    entries = result
                    break
                end
            end
        end
    end

    local books, seen = {}, {}
    local iterate = (entries and #entries > 0) and ipairs or pairs
    for _, item in iterate(entries or {}) do
        local file_path = type(item) == "table" and (item.file or item.path or item.filename) or item
        if type(file_path) == "string" and file_path ~= "" and not seen[file_path] then
            seen[file_path] = true
            books[#books + 1] = file_path
        end
    end
    return books
end

local function bookName(file_path)
    return file_path and (file_path:match("([^/]+)$") or file_path) or ""
end

-- Sync current book to notion
function NotionSync:onSyncRequested()
    if not self.client or not self.config.database_id or self.config.database_id == "" then
        self:notify("Plugin not configured. Check settings.")
        self:showConfigMenu()
        return
    end

    local doc = self.ui.document
    local annotations = self.ui.annotation and self.ui.annotation.annotations

    if not doc then
        self:notify("No document open")
        return
    end

    if (not annotations or next(annotations) == nil) and doc.file then
        annotations = loadAnnotationsForPath(doc.file)
    end

    if not annotations or next(annotations) == nil then
        self:notify("No annotations found in current book")
        return
    end

    self:withManagedWifi("single", function(dialog_ref)
        local book_name = bookName(doc.file)

        self:updateProgressPopup(dialog_ref, {
            mode = "single",
            stage = "syncing_changes",
            current_book = book_name,
        })
        coroutine.yield()

        local yield_func = function(progress)
            local info = {
                mode = "single",
                stage = "syncing_changes",
                current_book = book_name,
            }
            if progress then
                info.progress_current = progress.current
                info.progress_total = progress.total
                info.new_count = progress.new
                info.updated_count = progress.updated
                info.failed_count = progress.failed
            end
            self:updateProgressPopup(dialog_ref, info)
            coroutine.yield()
        end

        local result = self:syncOneBook(doc, annotations, yield_func)

        if result.success then
            local failed = result.failed or 0
            self:updateProgressPopup(dialog_ref, {
                mode = "single",
                stage = "complete",
                current_book = book_name,
                new_count = result.new or 0,
                updated_count = result.updated or 0,
                failed_count = failed,
            })
            coroutine.yield()
            local parts = {}
            if (result.new or 0) > 0 then table.insert(parts, "New: " .. result.new) end
            if (result.updated or 0) > 0 then table.insert(parts, "Updated: " .. result.updated) end
            if (result.removed or 0) > 0 then table.insert(parts, "Removed: " .. result.removed) end
            if failed > 0 then
                table.insert(parts, "Failed: " .. failed)
                self:notify("Synced with errors. " .. table.concat(parts, ", ")
                    .. "\nFailed highlights are retried on the next sync.")
            else
                if #parts == 0 then table.insert(parts, "Already up to date") end
                self:notify("Success! " .. table.concat(parts, ", "))
            end
        else
            self:updateProgressPopup(dialog_ref, {
                mode = "single",
                stage = "failed",
                current_book = book_name,
                failed_count = 1,
            })
            coroutine.yield()
            self:notify("Failed: " .. tostring(result.msg))
        end
    end)
end

-- Sync all books from the reading history that have highlights.
function NotionSync:onSyncAllBooksRequested()
    if not self.client or not self.config.database_id or self.config.database_id == "" then
        self:notify("Plugin not configured. Check settings.")
        self:showConfigMenu()
        return
    end

    -- Keep each book's annotations so its sidecar file is only read once.
    local books = {}
    for _, book_path in ipairs(self:getAllBooks()) do
        local annotations = loadAnnotationsForPath(book_path)
        if annotations and next(annotations) ~= nil then
            books[#books + 1] = { path = book_path, annotations = annotations }
        end
    end

    if #books == 0 then
        self:notify("No books found to sync")
        return
    end

    self:withManagedWifi("bulk", function(dialog_ref)
        local count_synced, count_unchanged, count_failed_books = 0, 0, 0
        local total_new, total_updated, total_failed = 0, 0, 0

        for i, book in ipairs(books) do
            local book_name = bookName(book.path)
            local function progressInfo(progress)
                local info = {
                    mode = "bulk",
                    stage = "syncing_changes",
                    completed_books = i - 1,
                    total_books = #books,
                    current_book = book_name,
                    new_count = total_new,
                    updated_count = total_updated,
                    failed_count = total_failed,
                }
                if progress then
                    info.progress_current = progress.current
                    info.progress_total = progress.total
                    info.new_count = total_new + (progress.new or 0)
                    info.updated_count = total_updated + (progress.updated or 0)
                    info.failed_count = total_failed + (progress.failed or 0)
                end
                return info
            end

            self:updateProgressPopup(dialog_ref, progressInfo())
            coroutine.yield()

            local doc, opened = loadBookForSync(book.path)
            local result
            if doc then
                local yield_func = function(progress)
                    self:updateProgressPopup(dialog_ref, progressInfo(progress))
                    coroutine.yield()
                end
                -- One broken book must not stop the rest of the sync.
                local ok, res = pcall(self.syncOneBook, self, doc, book.annotations, yield_func,
                    { skip_unchanged = true, from_saved_position = true })
                result = ok and res or { success = false, msg = "Crash: " .. tostring(res) }
            else
                result = { success = false, msg = "Could not open book" }
            end
            if opened then
                pcall(function() doc:close() end)
            end

            if result.success then
                if result.unchanged then
                    count_unchanged = count_unchanged + 1
                else
                    count_synced = count_synced + 1
                end
                total_new = total_new + (result.new or 0)
                total_updated = total_updated + (result.updated or 0)
                total_failed = total_failed + (result.failed or 0)
            else
                count_failed_books = count_failed_books + 1
                logger.warn("NotionSync: Failed to sync " .. book_name .. ": " .. tostring(result.msg))
            end
        end

        local lines = {
            "Sync complete!",
            string.format("Books: %d synced, %d already up to date", count_synced, count_unchanged),
            string.format("New: %d, Updated: %d", total_new, total_updated),
        }
        if total_failed > 0 then
            lines[#lines + 1] = string.format("Failed highlights: %d (retried next sync)", total_failed)
        end
        if count_failed_books > 0 then
            lines[#lines + 1] = string.format("Failed books: %d (see notion_debug.log)", count_failed_books)
        end

        self:updateProgressPopup(dialog_ref, {
            mode = "bulk",
            stage = "complete",
            completed_books = #books,
            total_books = #books,
            current_book = "",
            new_count = total_new,
            updated_count = total_updated,
            failed_count = total_failed,
        })
        coroutine.yield()
        self:notify(table.concat(lines, "\n"))
    end)
end

return NotionSync
