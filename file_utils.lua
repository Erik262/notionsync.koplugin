-- Small file helpers shared by the settings, the sync state and the updater.

local has_ffiutil, ffiutil = pcall(require, "ffi/util")

local FileUtils = {}

-- Write a file and make sure its contents reached the storage.
-- Returns true, or nil, err.
function FileUtils.write(path, contents)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    local ok, write_err = f:write(contents)
    if ok then ok, write_err = f:flush() end
    if ok and has_ffiutil and ffiutil.fsyncOpenedFile then
        pcall(ffiutil.fsyncOpenedFile, f)
    end
    f:close()
    if not ok then return nil, write_err end
    return true
end

-- Replace a file so that a crash or power loss leaves either the old or the
-- new contents, never a truncated file. Returns true, or nil, err.
function FileUtils.writeAtomic(path, contents)
    local tmp = path .. ".tmp"
    local ok, err = FileUtils.write(tmp, contents)
    if ok then ok, err = os.rename(tmp, path) end
    if not ok then
        os.remove(tmp)
        return nil, err
    end
    return true
end

-- Load a Lua file that returns a table.
-- Returns the table, or nil, err, missing (true if there is no such file).
function FileUtils.loadTable(path)
    local f, open_err, code = io.open(path, "r")
    if not f then
        return nil, open_err, code == 2 or tostring(open_err):find("No such file", 1, true) ~= nil
    end
    f:close()

    local chunk, err = loadfile(path)
    if not chunk then return nil, err end
    if setfenv then setfenv(chunk, {}) end  -- data only: no access to globals
    local ok, result = pcall(chunk)
    if not ok then return nil, result end
    if type(result) ~= "table" then return nil, "file does not return a table" end
    return result
end

-- Move an unreadable file out of the way instead of overwriting it.
-- Returns the new path, or nil.
function FileUtils.setAside(path)
    local backup = path .. ".bad"
    os.remove(backup)
    return os.rename(path, backup) and backup or nil
end

return FileUtils
