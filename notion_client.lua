local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local json = require("json")
local logger = require("custom_logger")

-- LuaSec ignores a per-request `timeout` field (it only reads the module-level
-- https.TIMEOUT, 60 s by default), and requests block KOReader's UI thread.
-- socketutil enforces real per-operation and total timeouts. It is optional so
-- the client still works on builds that lack it.
local has_socketutil, socketutil = pcall(require, "socketutil")
if not has_socketutil then socketutil = nil end

local NotionClient = {}

local MAX_TEXT_UNITS = 2000      -- Notion's limit per text object
local MAX_RICH_TEXT_ITEMS = 100  -- Notion's limit per rich_text array
local MAX_OPTION_LENGTH = 100    -- Notion's limit for select / multi-select names
local MAX_ATTEMPTS = 5
local MAX_BACKOFF = 8            -- seconds
local MAX_RETRY_AFTER = 65       -- Notion's rate limit window is 60 seconds

local REPLACEMENT_CHAR = "\239\191\189"  -- U+FFFD

local function resolveNotionVersion(config)
    if config and config.notion_version and config.notion_version ~= "" then
        return config.notion_version
    end
    return "2022-06-28"
end

-- =========================================================
-- TEXT HELPERS
-- =========================================================

-- Length in bytes of the valid UTF-8 sequence starting at byte i, or nil if
-- the bytes there are not valid UTF-8 (overlong forms and surrogates rejected).
local function utf8SeqLen(s, i, len)
    local c = s:byte(i)
    if c < 0x80 then return 1 end
    local n, lo, hi
    if c >= 0xC2 and c <= 0xDF then n, lo, hi = 2, 0x80, 0xBF
    elseif c == 0xE0 then n, lo, hi = 3, 0xA0, 0xBF
    elseif c == 0xED then n, lo, hi = 3, 0x80, 0x9F
    elseif c >= 0xE1 and c <= 0xEF then n, lo, hi = 3, 0x80, 0xBF
    elseif c == 0xF0 then n, lo, hi = 4, 0x90, 0xBF
    elseif c >= 0xF1 and c <= 0xF3 then n, lo, hi = 4, 0x80, 0xBF
    elseif c == 0xF4 then n, lo, hi = 4, 0x80, 0x8F
    else return nil end
    if i + n - 1 > len then return nil end
    local c2 = s:byte(i + 1)
    if c2 < lo or c2 > hi then return nil end
    for k = 2, n - 1 do
        local ck = s:byte(i + k)
        if ck < 0x80 or ck > 0xBF then return nil end
    end
    return n
end

-- Split text into pieces of at most max_units characters without ever cutting
-- a multi-byte character. Characters are counted as UTF-16 code units (so an
-- emoji counts as 2), which is the most conservative reading of Notion's
-- 2000-character limit. Invalid byte sequences become U+FFFD, because Notion
-- rejects request bodies that are not valid UTF-8.
function NotionClient.splitText(text, max_units)
    max_units = max_units or MAX_TEXT_UNITS
    -- Control characters (some PDFs contain them) are not valid Notion text.
    text = tostring(text or ""):gsub("\r\n?", "\n"):gsub("[%z\1-\8\11\12\14-\31\127]", "")
    local chunks, parts, units = {}, {}, 0
    local len = #text
    local i = 1

    local function flush()
        chunks[#chunks + 1] = table.concat(parts)
        parts, units = {}, 0
    end

    while i <= len do
        -- Fast path: copy runs of ASCII in bulk.
        local next_multi = text:find("[\128-\255]", i) or (len + 1)
        while i < next_multi do
            if units == max_units then flush() end
            local take = math.min(max_units - units, next_multi - i)
            parts[#parts + 1] = text:sub(i, i + take - 1)
            units = units + take
            i = i + take
        end
        if i > len then break end

        local n = utf8SeqLen(text, i, len)
        local ch, width
        if n then
            ch, width = text:sub(i, i + n - 1), (n == 4) and 2 or 1
        else
            ch, width, n = REPLACEMENT_CHAR, 1, 1
        end
        if units + width > max_units then flush() end
        parts[#parts + 1] = ch
        units = units + width
        i = i + n
    end
    if #parts > 0 then flush() end
    return chunks
end

-- Build a Notion rich_text / title array. Text longer than one object's limit
-- is spread over several objects instead of being cut off.
function NotionClient.richText(text)
    local chunks = NotionClient.splitText(text)
    if #chunks == 0 then
        return {{ text = { content = "" } }}
    end
    local items = {}
    for idx, chunk in ipairs(chunks) do
        if idx > MAX_RICH_TEXT_ITEMS then
            logger.warn("Text longer than " .. MAX_RICH_TEXT_ITEMS .. " rich text objects was truncated")
            break
        end
        items[idx] = { text = { content = chunk } }
    end
    return items
end

-- Collapse whitespace so the text fits on a single line.
local function singleLine(value)
    return (tostring(value or ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

-- Normalize a page title: single line, valid UTF-8, within limits.
local function sanitizeTitle(value)
    return NotionClient.splitText(singleLine(value))[1] or "Unknown Title"
end

-- A valid name for a select or multi-select option, or nil. Notion doesn't
-- allow commas in them.
function NotionClient.optionName(value)
    return NotionClient.splitText(singleLine(tostring(value or ""):gsub(",", "")), MAX_OPTION_LENGTH)[1]
end

-- The text of a rich_text or title array as returned by Notion.
function NotionClient.plainText(items)
    if type(items) ~= "table" then return "" end
    local parts = {}
    for _, item in ipairs(items) do
        if type(item.plain_text) == "string" then
            parts[#parts + 1] = item.plain_text
        end
    end
    return table.concat(parts)
end

-- Encode a Lua string as a JSON string literal. Used where the request body is
-- assembled by hand, so it doesn't depend on the JSON library encoding scalars.
local function jsonString(s)
    s = tostring(s):gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' end
        if c == "\\" then return "\\\\" end
        if c == "\n" then return "\\n" end
        if c == "\r" then return "\\r" end
        if c == "\t" then return "\\t" end
        return string.format("\\u%04x", c:byte())
    end)
    return '"' .. s .. '"'
end

-- =========================================================
-- HTTP
-- =========================================================

-- Network errors that can only happen before the request reached Notion, so
-- retrying can never apply a write twice. Anything else is ambiguous. That
-- includes "wantread": LuaSec reports it for a timeout during the handshake
-- but also for one while waiting for the response to a request already sent.
local PRE_SEND_ERRORS = {
    "host not found", "name or service not known", "no address associated",
    "name resolution", "connection refused", "network is unreachable",
    "no route to host",
}

local function isPreSendError(err)
    local e = tostring(err or ""):lower()
    for _, pattern in ipairs(PRE_SEND_ERRORS) do
        if e:find(pattern, 1, true) then return true end
    end
    return false
end

-- Newer KOReader versions verify certificates. Retrying doesn't help.
local function isCertificateError(err)
    return tostring(err or ""):lower():find("certificate", 1, true) ~= nil
end

-- Whether repeating the request is harmless. Creates (POST /pages,
-- POST /databases) are not: a retry after a lost response makes a duplicate.
local function isIdempotent(method, endpoint)
    if method ~= "POST" then return true end
    return endpoint:find("/query", 1, true) ~= nil
        or endpoint:find("/search", 1, true) == 1
end

local function backoffDelay(attempt)
    return math.min(2 ^ (attempt - 1), MAX_BACKOFF)
end

-- Read a Notion error response. Returns a readable message and an info table
-- (see NotionClient:request).
local function parseHttpError(status, body, endpoint)
    local info = { status = status }
    local msg = "HTTP " .. status

    local ok, decoded = pcall(json.decode, body)
    if ok and type(decoded) == "table" then
        if type(decoded.code) == "string" then info.code = decoded.code end
        if type(decoded.message) == "string" then msg = decoded.message .. " (" .. msg .. ")" end
        local extra = decoded.additional_data
        if type(extra) == "table" then
            info.block_limit = type(extra.block_limit) == "string"
            info.blocked = extra.rate_limit_reason == "public_api_request_blocked"
            if type(extra.committed_resource_id) == "string" then
                info.committed_id = extra.committed_resource_id
            end
            info.retry_after = tonumber(extra.retry_after)
        end
    elseif body ~= "" then
        msg = msg .. ": " .. body:sub(1, 200)
    end

    if status == 401 then
        msg = msg .. "\nCheck your Notion token."
    elseif status == 404 and endpoint:find("^/databases/") then
        msg = msg .. "\nIs the database shared with your integration?"
    end
    return msg, info
end

-- One HTTPS round trip with KOReader's timeouts applied.
-- Returns status (number) and headers, or nil and a network error string.
local function performRequest(params)
    if socketutil then
        socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    end
    -- https.request returns 1, status, headers — or nil, error_message.
    local ok, result, status, headers = pcall(https.request, params)
    if socketutil then socketutil:reset_timeout() end
    if not ok then
        return nil, tostring(result)  -- Lua error raised inside the request
    end
    if type(status) ~= "number" then
        return nil, tostring(status)
    end
    return status, headers
end

function NotionClient:new(config)
    local o = {
        token = config.notion_token,
        database_id = config.database_id,
        version = resolveNotionVersion(config),
        api_url = "https://api.notion.com/v1",
        config = config,
    }
    setmetatable(o, self)
    self.__index = self
    o:clearCaches()
    return o
end

-- Forget everything read from Notion, so changes made there are picked up.
function NotionClient:clearCaches()
    self.cache = { databases = {}, pages = {} }
end

-- Set how to wait between attempts: wait_func(seconds) returns false if the
-- user wants to stop. Without one, waiting blocks the UI.
function NotionClient:setWaiter(wait_func)
    self.wait_func = wait_func
end

function NotionClient:wait(seconds)
    if self.wait_func then
        return self.wait_func(seconds) ~= false
    end
    socket.sleep(seconds)
    return true
end

-- Send a request to the Notion API.
--   body: a Lua table (JSON-encoded here) or an already encoded JSON string.
-- Returns the decoded response on success, or nil, message, info where
--   info.status       HTTP status (nil if there was no response)
--   info.code         Notion's error code
--   info.network      true if Notion could not be reached
--   info.ambiguous    true if a create may have been applied even though it
--                     was not confirmed; check before trying again
--   info.committed_id ID of an object that was created despite the error
--   info.block_limit  true if the workspace has used up its free blocks
--   info.stopped      true if the user stopped the job
function NotionClient:request(method, endpoint, body)
    local url = self.api_url .. endpoint
    local headers = {
        ["Authorization"] = "Bearer " .. tostring(self.token),
        ["Notion-Version"] = self.version,
        ["Connection"] = "close",
    }

    local json_body
    if type(body) == "string" then
        json_body = body
    elseif body ~= nil then
        local ok, encoded = pcall(json.encode, body)
        if not ok then
            logger.err("JSON encode failed for " .. method .. " " .. endpoint .. ": " .. tostring(encoded))
            return nil, "Could not encode request: " .. tostring(encoded), {}
        end
        json_body = encoded
    end
    if json_body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#json_body)
    end

    logger.info("REQUEST: " .. method .. " " .. url)
    if json_body then
        logger.dbg("REQUEST BODY: " .. json_body)
    end

    local idempotent = isIdempotent(method, endpoint)
    local message, info

    for attempt = 1, MAX_ATTEMPTS do
        local chunks = {}
        -- TLS settings are left to KOReader, which knows whether the device
        -- has the certificates needed to verify the connection.
        local params = {
            url = url,
            method = method,
            headers = headers,
            sink = socketutil and socketutil.table_sink(chunks) or ltn12.sink.table(chunks),
        }
        if json_body then
            params.source = ltn12.source.string(json_body)
        end

        local status, headers_or_err = performRequest(params)
        local response = table.concat(chunks)
        local retry, delay = false, backoffDelay(attempt)

        if status == 200 then
            if response == "" then return {} end
            local ok, decoded = pcall(json.decode, response)
            if ok and type(decoded) == "table" then return decoded end
            logger.err("Unreadable response: " .. tostring(decoded) .. "\n" .. response)
            -- The request itself succeeded, so a create has been applied.
            return nil, "Could not read Notion's response", { status = status, ambiguous = not idempotent }
        elseif not status then
            message, info = "Could not reach Notion: " .. headers_or_err, { network = true }
            if isCertificateError(headers_or_err) then
                message = message .. "\nCheck that the date and time on your device are correct."
            elseif idempotent or isPreSendError(headers_or_err) then
                retry = true
            else
                info.ambiguous = true
            end
        else
            message, info = parseHttpError(status, response, endpoint)
            if status == 429 or status == 529 then
                -- Not processed, so any request can be repeated.
                delay = tonumber(headers_or_err and headers_or_err["retry-after"]) or info.retry_after or delay
                retry = not info.blocked and delay <= MAX_RETRY_AFTER
            elseif status == 409 then
                retry = true  -- conflict: nothing was saved
            elseif status >= 500 then
                retry = idempotent
                info.ambiguous = not idempotent
            end
        end

        logger.warn(string.format("%s %s failed (attempt %d/%d): %s",
            method, endpoint, attempt, MAX_ATTEMPTS, message))
        if not retry or attempt == MAX_ATTEMPTS then break end
        if not self:wait(delay) then
            info.stopped = true
            break
        end
    end

    if info.status and info.status >= 400 and info.status < 500 and json_body then
        logger.err("SENT BODY: " .. json_body)
    end
    return nil, message, info
end

-- True if an error from updating/archiving a page means the page is gone
-- (deleted, or moved to the trash in Notion, which the API reports as a 400).
function NotionClient.isGoneError(err, info)
    local status = info and info.status
    if status == 404 then return true end
    local text = tostring(err):lower()
    return status == 400 and (text:find("archived", 1, true) or text:find("in trash", 1, true)) ~= nil
end

-- True if the object was moved to the trash in Notion.
function NotionClient.isTrashed(object)
    return object.archived == true or object.in_trash == true
end

-- =========================================================
-- API
-- =========================================================

-- All databases shared with the integration, except the annotation tables that
-- this plugin creates on every book page. (Notion's search is paginated.)
function NotionClient:listDatabases()
    local results, cursor = {}, nil
    repeat
        local body = { filter = { value = "database", property = "object" }, page_size = 100 }
        if cursor then body.start_cursor = cursor end
        local res, err, info = self:request("POST", "/search", body)
        if not res then return nil, err, info end
        for _, item in ipairs(res.results or {}) do
            if not (type(item.properties) == "table" and item.properties.HighlightID) then
                results[#results + 1] = item
            end
        end
        cursor = res.has_more and res.next_cursor or nil
    until not cursor
    return { results = results }
end

function NotionClient:getDatabase(database_id)
    if self.cache.databases[database_id] then
        return self.cache.databases[database_id]
    end

    local res, err, info = self:request("GET", "/databases/" .. database_id)
    if res then
        self.cache.databases[database_id] = res
    end
    return res, err, info
end

function NotionClient:clearDatabaseCache(database_id)
    if database_id then
        self.cache.databases[database_id] = nil
    end
end

-- Fetch a page without caching. Returns page, or nil, err, info.
function NotionClient:getPage(page_id)
    return self:request("GET", "/pages/" .. page_id)
end

-- The name of the books database's title column ("Name" unless renamed).
function NotionClient:getTitleColumn()
    local db = self:getDatabase(self.database_id)
    for name, prop in pairs(db and db.properties or {}) do
        if prop.type == "title" then return name end
    end
    return "Name"
end

function NotionClient:findPage(title)
    if not self.database_id then return nil, "No Database Selected" end
    local safe_title = sanitizeTitle(title)
    if self.cache.pages[safe_title] then
        return self.cache.pages[safe_title]
    end

    local query = { filter = { property = self:getTitleColumn(), title = { equals = safe_title } } }
    local res, err, info = self:request("POST", "/databases/" .. self.database_id .. "/query", query)
    if not res then return nil, err, info end
    local page = res.results and res.results[1]
    self.cache.pages[safe_title] = page
    return page
end

function NotionClient:clearPageCache(title)
    self.cache.pages[sanitizeTitle(title)] = nil
end

function NotionClient:createPage(title, extra_props)
    if not self.database_id then return nil, "No Database Selected" end
    local safe_title = sanitizeTitle(title)
    local properties = {}
    for k, v in pairs(extra_props or {}) do
        properties[k] = v
    end
    properties[self:getTitleColumn()] = { title = {{ text = { content = safe_title } }} }

    local res, err, info = self:request("POST", "/pages", {
        parent = { database_id = self.database_id },
        properties = properties,
    })
    if res then
        self.cache.pages[safe_title] = res
    end
    return res, err, info
end

function NotionClient:updatePageProperties(page_id, properties)
    local body = { properties = properties }
    return self:request("PATCH", "/pages/" .. page_id, body)
end

function NotionClient:getBlockChildren(block_id)
    local all_results = {}
    local cursor = nil
    repeat
        local endpoint = "/blocks/" .. block_id .. "/children?page_size=100"
        if cursor then endpoint = endpoint .. "&start_cursor=" .. cursor end
        local res, err, info = self:request("GET", endpoint)
        if not res then return nil, err, info end
        for _, block in ipairs(res.results or {}) do table.insert(all_results, block) end
        if res.has_more then cursor = res.next_cursor else cursor = nil end
    until not cursor
    return all_results
end

function NotionClient:createInlineDatabase(parent_page_id, title)
    -- The body is assembled by hand: Notion creates columns in the order they
    -- appear in the request, and Lua tables have no key order.
    local prop_json = '{'
        .. '"Text":{"title":{}},'
        .. '"Chapter":{"rich_text":{}},'
        .. '"Created":{"date":{}},'
        .. '"Note":{"rich_text":{}},'
        .. '"Page":{"number":{"format":"number"}},'
        .. '"HighlightID":{"rich_text":{}}'
        .. '}'

    local body_json = '{'
        .. '"parent":{"type":"page_id","page_id":' .. jsonString(parent_page_id) .. '},'
        .. '"is_inline":true,'
        .. '"title":[{"type":"text","text":{"content":' .. jsonString(title) .. '}}],'
        .. '"properties":' .. prop_json
        .. '}'

    logger.info("Creating inline DB on page " .. parent_page_id .. " with title '" .. title .. "'")
    local res, err, info = self:request("POST", "/databases", body_json)
    if res and res.id then
        self.cache.databases[res.id] = res
    end
    return res, err, info
end

-- Add a text column to a database. Returns the updated database.
function NotionClient:addTextColumn(database_id, name)
    -- Encoded by hand: the JSON library can't tell an empty object from an
    -- empty array.
    local res, err, info = self:request("PATCH", "/databases/" .. database_id,
        '{"properties":{' .. jsonString(name) .. ':{"rich_text":{}}}}')
    if res then
        self.cache.databases[database_id] = res
    end
    return res, err, info
end

function NotionClient:queryDatabaseRows(database_id, options)
    options = options or {}
    local all_results = {}
    local cursor = nil
    repeat
        local body = { page_size = 100 }
        if options.sorts then body.sorts = options.sorts end
        if options.filter then body.filter = options.filter end
        if cursor then body.start_cursor = cursor end

        local res, err, info = self:request("POST", "/databases/" .. database_id .. "/query", body)
        if not res then return nil, err, info end
        for _, row in ipairs(res.results or {}) do
            table.insert(all_results, row)
        end
        if res.has_more then cursor = res.next_cursor else cursor = nil end
    until not cursor
    return all_results
end

function NotionClient:createRow(database_id, properties)
    local body = {
        parent = { database_id = database_id },
        properties = properties
    }
    return self:request("POST", "/pages", body)
end

function NotionClient:archivePage(page_id)
    local body = { archived = true }
    return self:request("PATCH", "/pages/" .. page_id, body)
end

return NotionClient
