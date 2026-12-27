-- Turns a book's metadata and annotations into the payload that is synced.

local md5 = require("ffi/sha2").md5

local GetHighlights = {}

-- A position description that is stable across sessions (PDF positions are
-- tables, which must not be stringified by address).
local function positionKey(item)
    local pos = item.pos0 or item.page
    if type(pos) == "table" then
        return string.format("%s:%s:%s", tostring(pos.page), tostring(pos.x), tostring(pos.y))
    end
    return tostring(pos or item.pageno or "")
end

local function nonEmpty(value)
    if type(value) == "string" and value:match("%S") then return value end
end

local function bookTitle(props, file_path)
    return nonEmpty(props.title)
        or nonEmpty((file_path:match("([^/]+)$") or ""):gsub("%.[^%.]+$", ""))
        or "Unknown Title"
end

-- Authors separated by "; ". KOReader puts each one on its own line.
local function bookAuthors(props)
    local authors = nonEmpty(props.authors)
    if not authors then return "Unknown Author" end
    return (authors:gsub("%s*[\r\n]+%s*", "; "):gsub(" & ", "; "):gsub(" and ", "; "))
end

-- Identifiers look like "google:...\nisbn:978...".
local function bookIsbn(props)
    local ids = nonEmpty(props.identifiers)
    return ids and ids:lower():match("isbn:(%d[%d%-]*x?)") or ""
end

-- Build the payload.
--   book.file         path of the file
--   book.props        its metadata as returned by KOReader's document:getProps()
--   book.pages        number of pages, if known
--   book.annotations  list of KOReader annotations
function GetHighlights.transform(book)
    local props = type(book.props) == "table" and book.props or {}
    local file_path = book.file or ""

    local highlights, used_ids = {}, {}
    local first_date

    for _, item in ipairs(book.annotations or {}) do
        if type(item) == "table" then
            local created_at = item.datetime or ""
            if created_at ~= "" and (not first_date or created_at < first_date) then
                first_date = created_at
            end

            -- The ID must be the same on every sync, so it comes from the file
            -- and the creation time. Highlights made in the same second (or
            -- without a timestamp) would share it, so further ones get an ID
            -- that also covers their text and position. The first keeps the
            -- plain ID, which rows synced earlier have.
            local id = md5(file_path .. created_at)
            if used_ids[id] then
                local base = id
                id = md5(file_path .. created_at .. "\0" .. tostring(item.text or "") .. "\0" .. positionKey(item))
                local n = 1
                while used_ids[id] do
                    n = n + 1
                    id = md5(base .. "\0" .. n)
                end
            end
            used_ids[id] = true

            highlights[#highlights + 1] = {
                id = id,
                text = item.text or "",
                note = item.note,
                chapter = item.chapter or "",
                page = item.pageno or item.page,
                created_at = created_at,
                updated_at = nonEmpty(item.datetime_updated) or created_at,
            }
        end
    end

    return {
        title = bookTitle(props, file_path),
        author = bookAuthors(props),
        isbn = bookIsbn(props),
        language = nonEmpty(props.language) or "Unknown",
        pages = tonumber(book.pages) or 0,
        start_date = first_date,
        progress = book.progress,
        highlights = highlights,
    }
end

return GetHighlights
