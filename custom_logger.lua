local logger = require("logger") -- Keep system logger for redundancy
local has_dbg, Dbg = pcall(require, "dbg")

local CustomLogger = {}

local function getPluginDir()
    local source = debug.getinfo(1, "S").source or ""
    if source:sub(1, 1) == "@" then
        source = source:sub(2)
    end
    return source:match("^(.*)/[^/]+$") or "."
end

local LOG_FILE = getPluginDir() .. "/notion_debug.log"
local MAX_LOG_SIZE = 256 * 1024  -- 256 KB
local ROTATE_CHECK_BYTES = 32 * 1024  -- re-check the size after this much output
local bytes_since_check = 0

local function rotate_if_needed()
    bytes_since_check = 0
    local f = io.open(LOG_FILE, "r")
    if not f then return end
    local size = f:seek("end")
    f:close()
    if size and size > MAX_LOG_SIZE then
        os.remove(LOG_FILE .. ".old")
        os.rename(LOG_FILE, LOG_FILE .. ".old")
    end
end

local function append_to_file(level, msg)
    local line = string.format("[%s] [%s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), level, tostring(msg))
    local f = io.open(LOG_FILE, "a")
    if f then
        f:write(line)
        f:close()
    end
    -- Rotate during long sessions too (a bulk sync can log a lot), not only
    -- when the plugin loads.
    bytes_since_check = bytes_since_check + #line
    if bytes_since_check >= ROTATE_CHECK_BYTES then
        rotate_if_needed()
    end
end

-- Debug output includes every request body. Only write it when KOReader's
-- debug logging is enabled; otherwise a sync would do a large flash write for
-- every highlight.
local function debug_enabled()
    return has_dbg and type(Dbg) == "table" and Dbg.is_on == true
end

function CustomLogger.info(msg)
    append_to_file("INFO", msg)
    -- Also print to standard log for now, just in case
    logger.info("[NotionSync] " .. tostring(msg))
end

function CustomLogger.warn(msg)
    append_to_file("WARN", msg)
    logger.warn("[NotionSync] " .. tostring(msg))
end

function CustomLogger.err(msg)
    append_to_file("ERROR", msg)
    logger.err("[NotionSync] " .. tostring(msg))
end

function CustomLogger.dbg(msg)
    if not debug_enabled() then return end
    append_to_file("DEBUG", msg)
    logger.dbg("[NotionSync] " .. tostring(msg))
end

-- Rotate and initialize with a separator
rotate_if_needed()
local f = io.open(LOG_FILE, "a")
if f then
    f:write("\n\n================= NEW SESSION =================\n")
    f:close()
end

return CustomLogger
