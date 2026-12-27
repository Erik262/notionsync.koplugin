-- Reads what syncing needs about a book: from the open book, or from the
-- settings KOReader keeps for every book ("sidecar" files).

local logger = require("custom_logger")

local BookSource = {}

local function openDocSettings(file_path)
    local ok, doc_settings = pcall(function()
        return require("docsettings"):open(file_path)
    end)
    return ok and doc_settings or nil
end

-- Reading progress between 0 and 1, rounded down to two decimals.
local function progress(fraction)
    fraction = tonumber(fraction)
    if not fraction or fraction ~= fraction then return 0 end
    fraction = math.max(0, math.min(1, fraction))
    return math.floor(fraction * 100 + 1e-6) / 100
end

-- True if a legacy bookmark's text is KOReader's automatic label rather than a
-- note the user wrote.
local function isAutoBookmarkText(text, highlighted_text)
    return text == highlighted_text or text:match("^Page %S+ .* @ %d%d%d%d%-%d%d%-%d%d") ~= nil
end

local function settingTable(doc_settings, key)
    local value = doc_settings:readSetting(key)
    return type(value) == "table" and value or {}
end

-- Current KOReader keeps one "annotations" list. Books not opened since the
-- 2024 migration still have the older "bookmarks" + "highlight" pair, converted
-- here the way KOReader converts them (text in bookmark.notes, the user's note
-- in .text).
local function readAnnotations(doc_settings)
    local annotations = settingTable(doc_settings, "annotations")
    if next(annotations) ~= nil then return annotations end

    -- Page number and text of each legacy highlight, by creation time.
    local by_datetime = {}
    for pageno, list in pairs(settingTable(doc_settings, "highlight")) do
        for _, hl in ipairs(type(list) == "table" and list or {}) do
            if type(hl) == "table" and hl.datetime then
                by_datetime[hl.datetime] = { pageno = tonumber(pageno), text = hl.text, chapter = hl.chapter }
            end
        end
    end

    local converted, seen = {}, {}
    for _, bm in ipairs(settingTable(doc_settings, "bookmarks")) do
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

-- The book open in the reader, or nil.
function BookSource.fromReader(ui)
    local doc = ui and ui.document
    if not (doc and doc.file) then return nil end

    local doc_settings = ui.doc_settings or openDocSettings(doc.file)
    local annotations
    if ui.annotation and ui.annotation.annotations then
        annotations = ui.annotation.annotations
    else
        annotations = doc_settings and readAnnotations(doc_settings) or {}
    end

    local ok_props, props = pcall(doc.getProps, doc)
    local ok_pages, pages = pcall(doc.getPageCount, doc)
    pages = ok_pages and tonumber(pages) or nil
    local ok_page, page = pcall(ui.getCurrentPage, ui)
    page = ok_page and tonumber(page) or nil

    local fraction
    if page and pages and pages > 0 then
        fraction = page / pages
    elseif doc_settings then
        fraction = doc_settings:readSetting("percent_finished")
    end

    return {
        file = doc.file,
        props = ok_props and props or {},
        pages = pages,
        progress = progress(fraction),
        annotations = annotations,
    }
end

-- Open a book just to read its metadata. Slow, so only done if KOReader hasn't
-- saved any for it.
local function readProps(file_path)
    local props, pages
    local ok, err = pcall(function()
        local doc = require("document/documentregistry"):openDocument(file_path)
        if not doc then return end
        pcall(function()
            if doc.loadDocument then doc:loadDocument(false) end
            props = doc:getProps()
            pages = doc.info and doc.info.number_of_pages
        end)
        doc:close()
    end)
    if not ok then
        logger.warn("Could not open " .. file_path .. ": " .. tostring(err))
    end
    return props, pages
end

-- A book that isn't open, from its sidecar file. Returns nil if it has no
-- annotations. KOReader saves doc_props as exactly what getProps() returns, so
-- titles are the same as for the open book.
function BookSource.fromSidecar(file_path)
    local doc_settings = openDocSettings(file_path)
    if not doc_settings then return nil end
    local annotations = readAnnotations(doc_settings)
    if next(annotations) == nil then return nil end

    local props = doc_settings:readSetting("doc_props")
    local pages = doc_settings:readSetting("doc_pages")
    return {
        file = file_path,
        props = type(props) == "table" and props or nil,
        pages = pages,
        progress = progress(doc_settings:readSetting("percent_finished")),
        annotations = annotations,
        -- Fill in the metadata right before syncing if there is none yet.
        prepare = function(book)
            if not book.props then
                local read_pages
                book.props, read_pages = readProps(file_path)
                book.pages = book.pages or read_pages
            end
        end,
    }
end

-- Paths of the books in KOReader's reading history, most recent first.
function BookSource.history()
    local books, seen = {}, {}
    local ok, err = pcall(function()
        local ReadHistory = require("readhistory")
        ReadHistory:reload()
        for _, item in ipairs(ReadHistory.hist) do
            if item.file and not seen[item.file] then
                seen[item.file] = true
                books[#books + 1] = item.file
            end
        end
    end)
    if not ok then
        logger.err("Could not read the reading history: " .. tostring(err))
    end
    return books
end

return BookSource
