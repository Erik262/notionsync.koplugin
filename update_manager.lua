-- In-app updates: finds the latest GitHub release, downloads and verifies its
-- files, and installs them. (GitHub rejects requests without a User-Agent.)

local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local json = require("json")
local logger = require("custom_logger")
local FileUtils = require("file_utils")

-- Real timeouts (LuaSec ignores per-request ones; see notion_client.lua).
local has_socketutil, socketutil = pcall(require, "socketutil")
if not has_socketutil then socketutil = nil end
local has_sha2, sha2 = pcall(require, "ffi/sha2")
if not has_sha2 then sha2 = nil end

local API_URL = "https://api.github.com/repos/Erik262/notionsync.koplugin"
local USER_AGENT = "NotionSync-KOReader-Updater"
local MAX_ATTEMPTS = 4
local MAX_REDIRECTS = 5

local UpdateManager = {}

-- Perform a single HTTPS GET (following redirects), collecting the body.
-- Returns body on success, or nil, err, http_status (nil for network errors).
local function httpGetOnce(url, accept_json)
    local headers = { ["User-Agent"] = USER_AGENT }
    if accept_json then
        headers["Accept"] = "application/vnd.github+json"
    end

    for _ = 1, MAX_REDIRECTS do
        local chunks = {}
        if socketutil then
            socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        end
        local ok, res, code, resp_headers = pcall(https.request, {
            url = url,
            method = "GET",
            headers = headers,
            sink = socketutil and socketutil.table_sink(chunks) or ltn12.sink.table(chunks),
        })
        if socketutil then socketutil:reset_timeout() end

        if not ok then return nil, tostring(res) end
        if type(code) ~= "number" then return nil, tostring(code) end

        local body = table.concat(chunks)
        if code == 200 then
            return body
        elseif code == 301 or code == 302 or code == 303 or code == 307 or code == 308 then
            url = resp_headers and resp_headers.location
            if not url or not url:find("^https://") then
                return nil, "invalid redirect", code
            end
        elseif code == 403 and body:lower():find("rate limit", 1, true) then
            return nil, "GitHub's rate limit was reached; try again in an hour", code
        else
            return nil, "HTTP " .. code .. (body ~= "" and (": " .. body:sub(1, 160)) or ""), code
        end
    end
    return nil, "too many redirects"
end

-- GET with retries for transient failures.
--   opts.single_try  don't retry
--   opts.wait        function(seconds): how to wait between attempts
local function httpGet(url, accept_json, opts)
    opts = opts or {}
    local attempts = opts.single_try and 1 or MAX_ATTEMPTS
    local err, status
    for attempt = 1, attempts do
        local body
        body, err, status = httpGetOnce(url, accept_json)
        if body then return body end
        logger.warn("Update: GET " .. url .. " failed (attempt " .. attempt .. "): " .. tostring(err))
        -- A 4xx answer (not found, rate limited) won't change on retry.
        if status and status >= 400 and status < 500 then break end
        if attempt < attempts then (opts.wait or socket.sleep)(2) end
    end
    return nil, err
end

-- Parse a version string like "v1.2.3-beta.4" into release numbers { 1, 2, 3 }
-- and a prerelease string ("beta.4") or nil. Leading "v" is ignored.
function UpdateManager.parseVersion(v)
    v = tostring(v or ""):gsub("^[vV]", "")
    local main, pre = v:match("^([^%-]*)%-?(.*)$")
    local release = {}
    for n in (main or ""):gmatch("%d+") do
        release[#release + 1] = tonumber(n)
    end
    if pre == "" then pre = nil end
    return release, pre
end

local function split_identifiers(s)
    local ids = {}
    for id in s:gmatch("[^%.]+") do
        ids[#ids + 1] = id
    end
    return ids
end

-- Returns -1 if a < b, 0 if equal, 1 if a > b (semantic version compare,
-- including prerelease precedence: 1.1.0-beta.1 < 1.1.0).
function UpdateManager.compareVersions(a, b)
    local ra, pa = UpdateManager.parseVersion(a)
    local rb, pb = UpdateManager.parseVersion(b)

    -- Compare release numbers first.
    for i = 1, math.max(#ra, #rb) do
        local x = ra[i] or 0
        local y = rb[i] or 0
        if x ~= y then
            return x < y and -1 or 1
        end
    end

    -- Release numbers equal: a version WITH a prerelease tag is lower than one
    -- without (1.1.0-beta < 1.1.0).
    if pa and not pb then return -1 end
    if pb and not pa then return 1 end
    if not pa and not pb then return 0 end

    -- Both have prerelease tags: compare dot-separated identifiers.
    local ia = split_identifiers(pa)
    local ib = split_identifiers(pb)
    for i = 1, math.max(#ia, #ib) do
        local xa = ia[i]
        local xb = ib[i]
        if xa == nil then return -1 end  -- fewer identifiers = lower precedence
        if xb == nil then return 1 end
        local na = tonumber(xa)
        local nb = tonumber(xb)
        if na and nb then
            if na ~= nb then return na < nb and -1 or 1 end
        elseif na and not nb then
            return -1  -- numeric identifiers are lower than alphanumeric
        elseif nb and not na then
            return 1
        elseif xa ~= xb then
            return xa < xb and -1 or 1
        end
    end
    return 0
end

-- True if release tag `latest` is newer than installed version `current`.
function UpdateManager.isNewer(latest, current)
    return UpdateManager.compareVersions(latest, current) > 0
end

-- Fetch the tag of the latest published release (prereleases are ignored).
-- Returns tag, or nil, err. opts: see httpGet.
function UpdateManager.getLatestTag(opts)
    local body, err = httpGet(API_URL .. "/releases/latest", true, opts)
    if not body then return nil, err end
    local ok, data = pcall(json.decode, body)
    if not ok or type(data) ~= "table" or type(data.tag_name) ~= "string" then
        return nil, "could not read the release information"
    end
    return data.tag_name
end

-- Git's ID for a file's contents: SHA-1 of "blob <size>\0<content>". GitHub
-- reports it for every file, so each download can be checked for truncation or
-- corruption. Returns nil if SHA-1 is not available on this KOReader build.
function UpdateManager.gitBlobSha(content)
    if not (sha2 and sha2.sha1) then return nil end
    return tostring(sha2.sha1("blob " .. #content .. "\0" .. content)):lower()
end

-- The PLUGIN_VERSION a downloaded main.lua declares, or nil.
function UpdateManager.declaredVersion(main_lua)
    return ("\n" .. main_lua):match('[\r\n]local PLUGIN_VERSION%s*=%s*"([^"]+)"')
end

local function verify(name, data, expected_sha)
    local actual_sha = UpdateManager.gitBlobSha(data)
    if actual_sha and type(expected_sha) == "string" and actual_sha ~= expected_sha:lower() then
        return nil, name .. " was corrupted in transit"
    end
    if name:find("%.lua$") then
        local chunk, err = loadstring(data, "=" .. name)
        if not chunk then return nil, name .. " does not compile: " .. tostring(err) end
    end
    return true
end

-- Download and verify all files of a release into memory.
--   opts.installed_version  refuse a release that is not newer than this
--   opts.on_progress        function(index, count, name)
--   opts.wait               see httpGet
-- Returns a list of { name, data }, or nil, err.
function UpdateManager.download(tag, opts)
    local body, err = httpGet(API_URL .. "/contents?ref=" .. tag, true, opts)
    if not body then return nil, err end
    local ok, listing = pcall(json.decode, body)
    if not ok or type(listing) ~= "table" then
        return nil, "could not read the list of files"
    end

    local entries = {}
    for _, item in ipairs(listing) do
        if type(item) == "table" and item.type == "file" and type(item.download_url) == "string" then
            if not tostring(item.name):find("^[%w_.][%w_.-]*$") or item.name:find("..", 1, true) then
                return nil, "unexpected file name in release: " .. tostring(item.name)
            end
            entries[#entries + 1] = item
        end
    end

    local files, by_name = {}, {}
    for i, item in ipairs(entries) do
        if opts.on_progress then opts.on_progress(i, #entries, item.name) end
        local data, get_err = httpGet(item.download_url, false, opts)
        if not data then
            return nil, "could not download " .. item.name .. ": " .. tostring(get_err)
        end
        local valid, verify_err = verify(item.name, data, item.sha)
        if not valid then return nil, verify_err end
        files[i] = { name = item.name, data = data }
        by_name[item.name] = data
    end

    if not (by_name["main.lua"] and by_name["_meta.lua"]) then
        return nil, tag .. " does not look like a NotionSync release"
    end
    -- A release whose main.lua wasn't bumped would be offered again after
    -- installing it, forever.
    local declared = UpdateManager.declaredVersion(by_name["main.lua"])
    if not declared or not UpdateManager.isNewer(declared, opts.installed_version) then
        return nil, tag .. " contains version " .. tostring(declared)
            .. ", which is not newer than " .. tostring(opts.installed_version)
    end
    return files
end

-- Install downloaded files. All of them are written next to the current ones
-- first, so a failed write (e.g. full storage) changes nothing.
-- Returns true, or nil, err.
function UpdateManager.install(files, plugin_dir)
    local function discardStaged()
        for _, file in ipairs(files) do os.remove(plugin_dir .. "/" .. file.name .. ".new") end
    end

    for _, file in ipairs(files) do
        local ok, err = FileUtils.write(plugin_dir .. "/" .. file.name .. ".new", file.data)
        if not ok then
            discardStaged()
            return nil, "could not write " .. file.name .. ": " .. tostring(err)
        end
    end

    -- main.lua goes last: it is the file that needs all the others.
    table.sort(files, function(a, b)
        return a.name ~= "main.lua" and b.name == "main.lua"
    end)
    for _, file in ipairs(files) do
        local path = plugin_dir .. "/" .. file.name
        local ok, err = os.rename(path .. ".new", path)
        if not ok then
            discardStaged()
            return nil, "could not replace " .. file.name .. " (" .. tostring(err)
                .. "). Please reinstall the plugin manually."
        end
    end
    return true
end

return UpdateManager
