-- Text of the popup shown while syncing.

local SyncProgressDialog = {}

local MAX_NAME_LENGTH = 40

-- Shorten a name without cutting a multi-byte character in half.
local function shorten(name)
    if #name <= MAX_NAME_LENGTH then return name end
    return name:sub(1, MAX_NAME_LENGTH - 3):gsub("[\192-\255]?[\128-\191]*$", "") .. "..."
end

-- The file name without its folder and extension.
function SyncProgressDialog.bookName(file_path)
    return (((file_path or ""):match("([^/]+)$") or ""):gsub("%.[^%.]+$", ""))
end

-- info: { book, book_number, book_count, current, total, new, updated, failed }
function SyncProgressDialog.buildMessage(info)
    local lines = {}

    if (info.total or 0) > 0 then
        lines[#lines + 1] = "Syncing  " .. info.current .. " / " .. info.total
    else
        lines[#lines + 1] = "Syncing..."
    end

    local name = shorten(info.book or "")
    if info.book_count then
        name = "Book " .. info.book_number .. "/" .. info.book_count .. ": " .. name
    end
    lines[#lines + 1] = name

    local counts = {}
    if (info.new or 0) > 0 then counts[#counts + 1] = "New: " .. info.new end
    if (info.updated or 0) > 0 then counts[#counts + 1] = "Updated: " .. info.updated end
    if (info.failed or 0) > 0 then counts[#counts + 1] = "Failed: " .. info.failed end
    if #counts > 0 then lines[#lines + 1] = table.concat(counts, "  ") end

    lines[#lines + 1] = "\nTap to stop"
    return table.concat(lines, "\n")
end

return SyncProgressDialog
