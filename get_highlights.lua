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

-- The annotation entries, in a stable order: KOReader keeps them in a list,
-- and a stable order keeps disambiguated highlight IDs (see below) the same on
-- every sync.
local function orderedItems(raw)
    local items = {}
    if #raw > 0 then
        for _, v in ipairs(raw) do
            if type(v) == "table" then items[#items + 1] = v end
        end
        return items
    end
    for _, v in pairs(raw) do
        if type(v) == "table" then items[#items + 1] = v end
    end
    table.sort(items, function(a, b) return tostring(a.datetime or "") < tostring(b.datetime or "") end)
    return items
end

-- Process the document and return a payload of book metadata and highlights
function GetHighlights.transform(doc, raw_annotations)
    if not doc then return nil, "No document" end
    if type(raw_annotations) ~= "table" or next(raw_annotations) == nil then return nil, "No annotations" end

    -- 1. Get Book Metadata
    local ok_props, props = pcall(function() return doc:getProps() end)
    if not ok_props or type(props) ~= "table" then
        props = {}
    end

    local book_title = nil
    
    -- Try to get title from props
    if props.title then
        book_title = props.title
    end
    
    -- Fallback 1: Try doc.info
    if (not book_title or book_title == "") and doc.info then
        if doc.info.title then
            book_title = doc.info.title
        elseif doc.info.summary and doc.info.summary.title then
            book_title = doc.info.summary.title
        end
    end
    
    -- Fallback 2: Try to get from docsettings
    if not book_title or book_title == "" then
        local file_path = doc.file or ""
        if file_path ~= "" then
            pcall(function()
                local DocSettings = require("docsettings")
                local doc_settings = DocSettings:open(file_path)
                if doc_settings then
                    -- Try various metadata locations in docsettings
                    local metadata = doc_settings:readSetting("doc_props") 
                        or doc_settings:readSetting("metadata")
                        or doc_settings:readSetting("props")
                    
                    if metadata then
                        if type(metadata) == "table" and metadata.title then
                            book_title = metadata.title
                        end
                    end
                end
            end)
        end
    end
    
    -- Fallback 3: Extract from filename
    if (not book_title or book_title == "") and doc.file then
        local filename = doc.file:match("([^/]+)$")
        if filename then
            -- Remove extension
            book_title = filename:gsub("%.[^%.]+$", "")
        end
    end
    
    book_title = book_title or "Unknown Title"
    
    -- Try multiple casing/plural variations for safety
    local raw_author = props.authors or props.author or props.Authors or props.Author
    local book_author = "Unknown Author"
    
    if type(raw_author) == "table" then
        book_author = table.concat(raw_author, "; ")
    elseif type(raw_author) == "string" and raw_author ~= "" then
        -- Normalize separators: " & " -> "; "
        book_author = raw_author:gsub(" & ", "; "):gsub(" and ", "; ")
    end
    
    -- Extract ISBN robustly
    -- Log shows: identifiers=google:...\nisbn:978...
    local book_isbn = props.isbn
    if not book_isbn and type(props.identifiers) == "string" then
        -- Lowercase and look for "isbn:" anywhere (handling newlines)
        local ids = props.identifiers:lower()
        -- Match isbn: followed by digits/dashes/x, possibly after a newline or start
        book_isbn = ids:match("isbn:(%d[%d%-]*[xX]?)")
    end
    book_isbn = book_isbn and tostring(book_isbn) or ""

    -- Extract Language
    -- Log shows: language=en
    local book_language = props.language
    if not book_language and doc.info and doc.info.language then
        book_language = doc.info.language
    end
    if not book_language and props.lang then book_language = props.lang end
    book_language = book_language or "Unknown"

    -- Extract Extra Stats
    local total_pages = 0
    -- Priority based on logs: doc.info.number_of_pages
    if doc.info and doc.info.number_of_pages then
        total_pages = doc.info.number_of_pages
    elseif doc.info and doc.info.summary and doc.info.summary.num_pages then
        total_pages = doc.info.summary.num_pages
    elseif props.doc_pages then 
        total_pages = props.doc_pages
    elseif props.pages then
        total_pages = props.pages
    end
    total_pages = tonumber(total_pages) or 0

    -- Start Reading Date
    -- If doc.info.summary is missing, we try fallback to 'created_at' of the first highlight
    local start_date = ""
    if doc.info and doc.info.summary and doc.info.summary.modified then
        start_date = doc.info.summary.modified
    end
    
    local file_path = doc.file or ""

    -- 2. Transform Data
    local clean_highlights = {}
    
    local first_highlight_date = nil
    
    local used_ids = {}
    for _, item in ipairs(orderedItems(raw_annotations)) do
        local created_at = item.datetime or ""
        
        -- Capture first highlight date as fallback for start_reading
        if created_at ~= "" then
             if not first_highlight_date or created_at < first_highlight_date then
                 first_highlight_date = created_at
             end
        end

        -- The ID must be the same on every sync, so it comes from the file and
        -- the creation time. Two highlights made in the same second (or without
        -- a timestamp) would share it, and all but one would never reach
        -- Notion; those get an ID that also covers their text and position.
        -- The first keeps the plain ID so it still matches its existing row.
        local unique_id = md5(file_path .. created_at)
        if used_ids[unique_id] then
            local base = unique_id
            unique_id = md5(file_path .. created_at .. "\0" .. tostring(item.text or "") .. "\0" .. positionKey(item))
            local n = 1
            while used_ids[unique_id] do
                n = n + 1
                unique_id = md5(base .. "\0" .. n)
            end
        end
        used_ids[unique_id] = true

        -- Handle Updated At logic
        local updated_at = item.datetime_updated
        if not updated_at or updated_at == "" then
            updated_at = created_at
        end

        local entry = {
            id = unique_id,
            chapter = item.chapter or "",
            text = item.text or "",
            page = item.pageno or item.page,
            note = item.note, -- Lua ignores if nil
            created_at = created_at,
            updated_at = updated_at
        }

        table.insert(clean_highlights, entry)
    end
    
    -- Fallback Start Date
    if start_date == "" and first_highlight_date then
        start_date = first_highlight_date
    end

    -- 3. Return Final Payload
    return {
        author = book_author,
        title = book_title,
        isbn = book_isbn,
        language = book_language,
        pages = total_pages,
        start_date = start_date,
        highlights = clean_highlights
    }
end

return GetHighlights