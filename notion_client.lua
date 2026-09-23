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
local MAX_ATTEMPTS = 5
local MAX_BACKOFF = 8            -- seconds
local MAX_RETRY_AFTER = 10       -- cap on honoring a 429 Retry-After header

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
    text = tostring(text or "")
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

-- Normalize a page title: single line, trimmed, valid UTF-8, within limits.
local function sanitizeTitle(value)
    local text = tostring(value or "")
    text = text:gsub("[\r\n]+", " "):gsub("%s+", " ")
    text = text:match("^%s*(.-)%s*$") or ""
    if text == "" then text = "Unknown Title" end
    return NotionClient.splitText(text)[1]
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

-- Network errors that can only happen before the request reached Notion
-- (name resolution, refused/unreachable connection, TLS handshake). Retrying
-- these can never duplicate a write. Anything else — notably a timeout or a
-- dropped connection while waiting for the response — is ambiguous.
local PRE_SEND_ERRORS = {
    "host not found", "name or service not known", "no address associated",
    "temporary failure in name resolution", "name resolution",
    "connection refused", "network is unreachable", "no route to host",
    "wantread", "wantwrite", "handshake",
}

local function isPreSendError(err)
    local e = tostring(err or ""):lower()
    for _, pattern in ipairs(PRE_SEND_ERRORS) do
        if e:find(pattern, 1, true) then return true end
    end
    return false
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

-- Turn a Notion error response into a readable message.
-- Notion errors look like {"object":"error","status":400,"code":"...","message":"..."}.
local function describeHttpError(status, body, endpoint)
    local msg = "HTTP " .. tostring(status)
    local ok, decoded = pcall(json.decode, body)
    if ok and type(decoded) == "table" and decoded.message then
        if decoded.code then msg = msg .. " " .. tostring(decoded.code) end
        msg = msg .. ": " .. tostring(decoded.message)
    elseif body and body ~= "" then
        msg = msg .. ": " .. body:sub(1, 200)
    end
    if status == 401 then
        msg = msg .. " (check your Notion token)"
    elseif status == 404 and endpoint:find("^/databases/") then
        msg = msg .. " (is the database shared with your integration?)"
    end
    return msg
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
        cache = {
            databases = {},
            pages = {},
            missing_pages = {},
        }
    }
    setmetatable(o, self)
    self.__index = self
    return o
end

-- Send a request to the Notion API.
--   body: a Lua table (JSON-encoded here) or an already encoded JSON string.
-- Returns the decoded response on success, or nil, message, info where
--   info.status    HTTP status (nil for network errors)
--   info.ambiguous true if a non-idempotent request may have been applied
--                  even though no response was received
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
    local response_str, status, last_err = "", nil, nil

    for attempt = 1, MAX_ATTEMPTS do
        local chunks = {}
        local params = {
            url = url,
            method = method,
            headers = headers,
            sink = socketutil and socketutil.table_sink(chunks) or ltn12.sink.table(chunks),
            protocol = "any",
            options = {"all", "no_sslv2", "no_sslv3"},
            verify = "none",
        }
        if json_body then
            params.source = ltn12.source.string(json_body)
        end

        local code, resp_headers_or_err = performRequest(params)
        response_str = table.concat(chunks)
        status = code
        local is_last = (attempt == MAX_ATTEMPTS)

        if code == 200 then
            break
        elseif code == nil then
            last_err = resp_headers_or_err
            if not idempotent and not isPreSendError(last_err) then
                -- The request may have been applied; the caller must check
                -- before trying again.
                logger.warn("Network error on " .. method .. " " .. endpoint
                    .. " (not retried, may have been applied): " .. tostring(last_err))
                return nil, "Network error: " .. tostring(last_err), { ambiguous = true }
            end
            logger.warn("Network error (attempt " .. attempt .. "/" .. MAX_ATTEMPTS .. "): " .. tostring(last_err))
            if not is_last then socket.sleep(backoffDelay(attempt)) end
        elseif code == 429 then
            local retry_after = tonumber(resp_headers_or_err and resp_headers_or_err["retry-after"])
            local delay = math.min(retry_after or backoffDelay(attempt), MAX_RETRY_AFTER)
            logger.warn("Rate limited (attempt " .. attempt .. "/" .. MAX_ATTEMPTS .. "), waiting " .. delay .. "s")
            if not is_last then socket.sleep(delay) end
        elseif code >= 500 then
            if not idempotent then
                logger.warn("HTTP " .. code .. " on " .. method .. " " .. endpoint .. " (not retried, may have been applied)")
                return nil, describeHttpError(code, response_str, endpoint), { status = code, ambiguous = true }
            end
            logger.warn("HTTP " .. code .. " (attempt " .. attempt .. "/" .. MAX_ATTEMPTS .. ")")
            if not is_last then socket.sleep(backoffDelay(attempt)) end
        else
            break  -- other 4xx: the request itself is wrong, retrying won't help
        end
    end

    if status == nil then
        logger.err("Network error on " .. method .. " " .. endpoint .. ": " .. tostring(last_err))
        return nil, "Network error: " .. tostring(last_err), {}
    end

    if status ~= 200 then
        local message = describeHttpError(status, response_str, endpoint)
        logger.err(message .. " from " .. method .. " " .. endpoint)
        logger.err("RESPONSE: " .. response_str)
        if json_body then
            logger.err("SENT BODY: " .. json_body)
        end
        return nil, message, { status = status }
    end

    if response_str == "" then return {} end
    local ok, decoded = pcall(json.decode, response_str)
    if not ok or type(decoded) ~= "table" then
        logger.err("JSON decode failed: " .. tostring(decoded))
        logger.err("RAW RESPONSE: " .. response_str)
        return nil, "Could not read Notion's response", { status = status }
    end
    return decoded
end

-- True if an error from updating/archiving a page means the page is gone
-- (deleted, or moved to the trash in Notion, which the API reports as a 400).
function NotionClient.isGoneError(err, info)
    local status = info and info.status
    if status == 404 then return true end
    if status == 400 and tostring(err):lower():find("archived", 1, true) then return true end
    return false
end

-- =========================================================
-- API
-- =========================================================

-- All databases shared with the integration (Notion's search is paginated).
function NotionClient:listDatabases()
    local results, cursor = {}, nil
    repeat
        local body = { filter = { value = "database", property = "object" }, page_size = 100 }
        if cursor then body.start_cursor = cursor end
        local res, err, info = self:request("POST", "/search", body)
        if not res then return nil, err, info end
        for _, item in ipairs(res.results or {}) do
            results[#results + 1] = item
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

function NotionClient:findPage(title)
    if not self.database_id then return nil, "No Database Selected" end
    local safe_title = sanitizeTitle(title)
    if self.cache.pages[safe_title] ~= nil then
        return self.cache.pages[safe_title]
    end
    if self.cache.missing_pages[safe_title] then
        return nil
    end

    local query = { filter = { property = "Name", title = { equals = safe_title } } }
    local res, err, info = self:request("POST", "/databases/" .. self.database_id .. "/query", query)
    if not res then return nil, err, info end
    if res.results and #res.results > 0 then
        self.cache.pages[safe_title] = res.results[1]
        self.cache.missing_pages[safe_title] = nil
        return res.results[1]
    end
    self.cache.missing_pages[safe_title] = true
    return nil
end

function NotionClient:clearPageCache(title)
    if title then
        local safe_title = sanitizeTitle(title)
        self.cache.pages[safe_title] = nil
        self.cache.missing_pages[safe_title] = nil
    end
end

function NotionClient:createPage(title, extra_props)
    if not self.database_id then return nil, "No Database Selected" end
    local safe_title = sanitizeTitle(title)
    local properties = {
        Name = { title = {{ text = { content = safe_title } }} }
    }

    if extra_props then
        for k, v in pairs(extra_props) do
            properties[k] = v
        end
    end

    local body = {
        parent = { database_id = self.database_id },
        properties = properties
    }
    local res, err, info = self:request("POST", "/pages", body)
    if res then
        self.cache.pages[safe_title] = res
        self.cache.missing_pages[safe_title] = nil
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
    return self:request("POST", "/databases", body_json)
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
