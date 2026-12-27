-- Stores what is known about each book's last sync as a Lua file:
--   { books = { [file path] = <state, see sync_manager.lua> } }

local FileUtils = require("file_utils")

local SyncStateStore = {}

local lua_keywords = {
    ["and"] = true,
    ["break"] = true,
    ["do"] = true,
    ["else"] = true,
    ["elseif"] = true,
    ["end"] = true,
    ["false"] = true,
    ["for"] = true,
    ["function"] = true,
    ["goto"] = true,
    ["if"] = true,
    ["in"] = true,
    ["local"] = true,
    ["nil"] = true,
    ["not"] = true,
    ["or"] = true,
    ["repeat"] = true,
    ["return"] = true,
    ["then"] = true,
    ["true"] = true,
    ["until"] = true,
    ["while"] = true,
}

local function is_identifier(value)
    return type(value) == "string" and value:match("^[%a_][%w_]*$") and not lua_keywords[value]
end

local function serialize_string(value)
    return string.format("%q", value)
end

local function serialize_value(value)
    local value_type = type(value)
    if value_type == "string" then
        return serialize_string(value)
    elseif value_type == "boolean" then
        return tostring(value)
    elseif value_type == "number" then
        -- NaN and infinity have no Lua literal ("nan"/"-nan" would make the
        -- whole file fail to load, losing every book's state).
        if value ~= value or value == math.huge or value == -math.huge then
            return "nil"
        end
        if value == math.floor(value) and math.abs(value) < 2^53 then
            return string.format("%d", value)
        end
        -- tostring() keeps only 14 significant digits; make sure the value
        -- reads back exactly.
        local text = string.format("%.14g", value)
        if tonumber(text) ~= value then
            text = string.format("%.17g", value)
        end
        return text
    elseif value_type == "table" then
        local keys = {}
        for key in pairs(value) do
            keys[#keys + 1] = key
        end
        table.sort(keys, function(left, right)
            return tostring(left) < tostring(right)
        end)

        local parts = {}
        for _, key in ipairs(keys) do
            local serialized_key
            if is_identifier(key) then
                serialized_key = key
            else
                serialized_key = "[" .. serialize_value(key) .. "]"
            end
            parts[#parts + 1] = serialized_key .. " = " .. serialize_value(value[key])
        end
        return "{ " .. table.concat(parts, ", ") .. " }"
    end

    error("unsupported sync state value type: " .. value_type)
end

-- Returns true, or nil, err.
function SyncStateStore.save(path, state)
    local ok, serialized_or_err = pcall(serialize_value, state)
    if not ok then
        return nil, serialized_or_err
    end
    return FileUtils.writeAtomic(path, "return " .. serialized_or_err .. "\n")
end

-- Returns the state (empty if there is none yet), or nil, err.
function SyncStateStore.load(path)
    local state, err, missing = FileUtils.loadTable(path)
    if missing then
        return {}
    elseif not state then
        return nil, err
    end
    if state.books ~= nil and type(state.books) ~= "table" then
        return nil, "sync state books must be a table"
    end
    return state
end

return SyncStateStore
