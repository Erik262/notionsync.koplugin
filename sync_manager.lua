-- Syncs one book to Notion: a page in the books database holding an inline
-- table with one row per highlight.

local logger = require("custom_logger")
local NotionClient = require("notion_client")

local SyncManager = {}

local ANNOTATIONS_DB_TITLE = "Annotations"
local MAX_CONSECUTIVE_FAILURES = 3

-- Columns of the annotations table besides its title column. Users may delete
-- those they don't need, except HighlightID, which is added back.
local COLUMN_TYPES = {
    Page = "number",
    Created = "date",
    Note = "rich_text",
    Chapter = "rich_text",
    HighlightID = "rich_text",
}

local richText = NotionClient.richText

local function tableOrEmpty(value)
    return type(value) == "table" and value or {}
end

-- "2026-01-31 10:20:30" from KOReader's or Notion's notation, or nil.
local function cleanDate(date_str)
    if type(date_str) ~= "string" then return nil end
    local date, time = date_str:match("^(%d%d%d%d%-%d%d%-%d%d)[ T]?(%d?%d?:?%d?%d?:?%d?%d?)")
    if not date then return nil end
    return date .. " " .. (#time == 8 and time or "00:00:00")
end

local function deepEqual(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for k, v in pairs(a) do
        if not deepEqual(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

-- =========================================================
-- METADATA
-- =========================================================

local function formatMetadataValue(val_type, value)
    if value == nil or value == "" then return nil end
    if val_type == "rich_text" then
        return { rich_text = richText(value) }
    elseif val_type == "number" then
        local n = tonumber(value)
        if not n or n ~= n or n == math.huge or n == -math.huge then return nil end
        return { number = n }
    elseif val_type == "select" then
        local name = NotionClient.optionName(value)
        return name and { select = { name = name } }
    elseif val_type == "multi_select" then
        local tags, seen = {}, {}
        for part in tostring(value):gmatch("[^;]+") do
            local name = NotionClient.optionName(part)
            if name and not seen[name] then
                seen[name] = true
                tags[#tags + 1] = { name = name }
            end
        end
        return #tags > 0 and { multi_select = tags } or nil
    elseif val_type == "date" then
        local date = tostring(value):match("^%d%d%d%d%-%d%d%-%d%d")
        return date and { date = { start = date } }
    elseif val_type == "url" then
        return { url = tostring(value) }
    end
    -- "title" is deliberately not mapped: it would overwrite the book's name.
    return nil
end

-- Build the book page's metadata properties for whichever of the optional
-- columns exist in the user's books database (matched case-insensitively).
local function buildMetadataProps(client, payload)
    if client.config and client.config.metadata_sync == false then return {} end

    local schema, schema_err = client:getDatabase(client.database_id)
    if not (schema and schema.properties) then
        logger.warn("Could not fetch parent DB schema: " .. tostring(schema_err))
        return {}
    end

    local by_lower = {}
    for name, prop in pairs(schema.properties) do
        by_lower[name:lower()] = { name = name, type = prop.type }
    end

    local pages = tonumber(payload.pages)
    local mappings = {
        { targets = {"authors", "author"}, value = payload.author },
        { targets = {"isbn"}, value = payload.isbn },
        { targets = {"progress"}, value = payload.progress },
        { targets = {"language"}, value = payload.language },
        { targets = {"pages"}, value = (pages and pages > 0) and pages or nil },
        { targets = {"start reading"}, value = payload.start_date },
    }

    local props = {}
    for _, m in ipairs(mappings) do
        for _, target in ipairs(m.targets) do
            local column = by_lower[target]
            if column then
                props[column.name] = formatMetadataValue(column.type, m.value) or nil
                break
            end
        end
    end
    return props
end

-- =========================================================
-- RESOLVING THE BOOK PAGE AND ITS ANNOTATIONS DATABASE
-- =========================================================

-- Whether a request for an object that was cached earlier shows that it still
-- exists: true, or false if it is gone (deleted, or in Notion's trash), or
-- nil, err, info if that could not be determined — in which case the caller
-- must stop rather than risk creating a duplicate.
local function stillExists(object, err, info)
    if object then return not NotionClient.isTrashed(object) end
    if info and info.status == 404 then return false end
    return nil, err, info
end

-- Look for the annotations table on a book page.
-- Returns its ID, or nil if there is none, or nil, err, info.
local function findAnnotationsDb(client, page_id)
    local children, err, info = client:getBlockChildren(page_id)
    if not children then return nil, err, info end

    local others = {}
    for _, block in ipairs(children) do
        if block.type == "child_database" and block.child_database then
            if block.child_database.title == ANNOTATIONS_DB_TITLE then
                return block.id
            end
            others[#others + 1] = block.id
        end
    end
    -- The user may have renamed it; it is still the one with a HighlightID.
    for _, id in ipairs(others) do
        local db, db_err, db_info = client:getDatabase(id)
        if db and db.properties and db.properties.HighlightID then
            return id
        elseif not db and not (db_info and db_info.status) then
            return nil, db_err, db_info
        end
    end
    return nil
end

-- Returns db_id, is_new — or nil, err, info.
local function resolveAnnotationsDb(client, page_id, cached_db_id)
    if cached_db_id and cached_db_id ~= "" then
        client:clearDatabaseCache(cached_db_id)
        local exists, err, info = stillExists(client:getDatabase(cached_db_id))
        if exists then return cached_db_id, false end
        if exists == nil then return nil, err, info end
        logger.warn("Cached annotations DB is gone")
    end

    local db_id, scan_err, scan_info = findAnnotationsDb(client, page_id)
    if db_id then
        logger.info("Found existing annotations DB: " .. db_id)
        return db_id, false
    elseif scan_err then
        -- Don't create a table we can't prove is missing: it could end up
        -- next to the existing one.
        return nil, scan_err, scan_info
    end

    local new_db, err, info = client:createInlineDatabase(page_id, ANNOTATIONS_DB_TITLE)
    if new_db and new_db.id then
        logger.info("Created annotations DB: " .. new_db.id)
        return new_db.id, true
    end
    if info and info.ambiguous then
        db_id = info.committed_id or findAnnotationsDb(client, page_id)
        if db_id then return db_id, true end
    end
    logger.err("Failed to create annotations DB: " .. tostring(err))
    return nil, err or "No id in response", info
end

-- Returns page_id, metadata_written — or nil, err, info.
local function resolveBookPage(client, title, cached_page_id, metadata)
    if cached_page_id and cached_page_id ~= "" then
        local exists, err, info = stillExists(client:getPage(cached_page_id))
        if exists then return cached_page_id, false end
        if exists == nil then return nil, err, info end
        logger.warn("Cached page is gone, searching by title")
        client:clearPageCache(title)
    end

    local page, search_err, search_info = client:findPage(title)
    if page then
        logger.info("Found page by title: " .. page.id)
        return page.id, false
    elseif search_err then
        return nil, search_err, search_info
    end

    local metadata_written = true
    local new_page, err, info = client:createPage(title, metadata)
    if not new_page and info and info.status == 400 and next(metadata) ~= nil then
        -- Don't lose the highlights over a column Notion doesn't accept.
        logger.warn("Page was rejected with its metadata, creating it without: " .. tostring(err))
        metadata_written = false
        new_page, err, info = client:createPage(title)
    end
    if new_page and new_page.id then
        logger.info("Created page: " .. new_page.id)
        return new_page.id, metadata_written
    end
    if info and info.ambiguous then
        local id = info.committed_id
        if not id then
            page = client:findPage(title)
            id = page and page.id
        end
        if id then return id, metadata_written end
    end
    logger.err("Failed to create page: " .. tostring(err))
    return nil, err or "No id in response", info
end

-- Map our columns to the table's actual ones: { Text = <title column>,
-- Page = "Page", ... }, without those the user has deleted.
-- Returns the map, or nil, err, info.
local function resolveColumns(client, db_id)
    local db, err, info = client:getDatabase(db_id)
    if not db then return nil, err, info end

    local columns = {}
    for name, prop in pairs(tableOrEmpty(db.properties)) do
        if prop.type == "title" then
            columns.Text = name
        elseif COLUMN_TYPES[name] and COLUMN_TYPES[name] == prop.type then
            columns[name] = name
        end
    end
    if not columns.HighlightID then
        logger.warn("HighlightID column is missing, adding it back")
        local ok, add_err, add_info = client:addTextColumn(db_id, "HighlightID")
        if not ok then
            return nil, "Could not restore the HighlightID column: " .. tostring(add_err), add_info
        end
        columns.HighlightID = "HighlightID"
    end
    return columns
end

-- =========================================================
-- ROWS
-- =========================================================

local function hasNote(h)
    return type(h.note) == "string" and h.note ~= ""
end

-- Identifies the state of a highlight, to tell whether it changed since it was
-- last sent. KOReader updates the date on every edit. Comparing for equality
-- (not "newer than") still works after a clock or time zone change.
local function versionOf(h)
    return (h.updated_at or "") .. (hasNote(h) and "|n" or "")
end

-- clear_note: also remove a note that was sent earlier. (Only then: the user
-- may have written one in Notion.)
local function buildRow(h, columns, clear_note)
    local values = {
        Text = { title = richText(h.text) },
        Page = { number = tonumber(h.page) or 0 },
        HighlightID = { rich_text = richText(h.id) },
    }
    local created = cleanDate(h.created_at)
    if created then
        values.Created = { date = { start = (created:gsub(" ", "T")) } }
    end
    if hasNote(h) or clear_note then
        values.Note = { rich_text = richText(h.note) }
    end
    if h.chapter and h.chapter ~= "" then
        values.Chapter = { rich_text = richText(h.chapter) }
    end

    local props = {}
    for role, value in pairs(values) do
        if columns[role] then props[columns[role]] = value end
    end
    return props
end

-- The essential part of a row, in case Notion rejects the rest of it.
local function essentialRow(props, columns)
    local essential = {}
    for _, role in ipairs({ "Text", "Note", "HighlightID" }) do
        local column = columns[role]
        if column then essential[column] = props[column] end
    end
    return essential
end

local function updateRow(client, row_id, props, columns)
    local ok, err, info = client:updatePageProperties(row_id, props)
    if not ok and info and info.status == 400 and not NotionClient.isGoneError(err, info) then
        ok, err, info = client:updatePageProperties(row_id, essentialRow(props, columns))
    end
    return ok, err, info
end

-- Create a row. If the request may have been applied even though it wasn't
-- confirmed, look for the row before trying again, so a flaky connection
-- doesn't leave duplicate rows behind.
-- Returns row_id, or nil, err, info (info.ambiguous if it may exist after all).
local function createRow(client, db_id, h, props, columns)
    local row, err, info = client:createRow(db_id, props)
    if not row and info and info.status == 400 then
        row, err, info = client:createRow(db_id, essentialRow(props, columns))
    end
    if row and row.id then return row.id end
    if not (info and info.ambiguous) then return nil, err, info end
    if info.committed_id then return info.committed_id end

    if not client:wait(1) then  -- give a request still in flight time to land
        info.stopped = true
        return nil, err, info
    end
    local rows, query_err, query_info = client:queryDatabaseRows(db_id, {
        filter = { property = columns.HighlightID, rich_text = { equals = h.id } },
    })
    if not rows then
        query_info = query_info or {}
        query_info.ambiguous = true
        return nil, query_err, query_info
    end
    if rows[1] then
        logger.info("Row for highlight " .. h.id .. " had been created; reusing it")
        return rows[1].id
    end

    row, err, info = client:createRow(db_id, props)
    if row and row.id then return row.id end
    return nil, err, info
end

-- =========================================================
-- MATCHING EXISTING ROWS
-- =========================================================

local function rowText(row, column, key)
    local prop = column and tableOrEmpty(row.properties)[column]
    return prop and NotionClient.plainText(prop[key or "rich_text"]) or ""
end

local function rowCreated(row, columns)
    local prop = columns.Created and tableOrEmpty(row.properties)[columns.Created]
    return prop and cleanDate(tableOrEmpty(prop.date).start)
end

-- The text as Notion stores it.
local function storedText(text)
    return table.concat(NotionClient.splitText(text))
end

-- Versions before 1.2.0 cut text at 2000 bytes (and stored none at all for
-- some old annotations).
local function isCutOff(remote, full)
    return remote ~= full
        and (remote == "" or (#remote >= 1990 and #remote <= 2000 and full:sub(1, #remote) == remote))
end

-- Seconds since the epoch for a local or UTC "YYYY-MM-DD HH:MM:SS".
local function toEpoch(date_str, is_utc)
    local clean = cleanDate(date_str)
    if not clean then return nil end
    local y, mo, d, h, mi, s = clean:match("(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)")
    local t = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
    if t and is_utc then
        local utc = os.date("!*t", t)
        utc.isdst = os.date("*t", t).isdst
        t = t + os.difftime(t, os.time(utc))
    end
    return t
end

-- Whether a row found in Notion needs the highlight's current content. Edits
-- the user made in Notion are only overwritten by a later edit in KOReader.
local function isOutdated(row, h, columns)
    local text = storedText(h.text)
    local remote_text = rowText(row, columns.Text, "title")
    if isCutOff(remote_text, text) then return true end

    local differs = remote_text ~= text
        or (hasNote(h) and columns.Note and rowText(row, columns.Note) ~= storedText(h.note))
    if not differs then return false end
    local local_time, remote_time = toEpoch(h.updated_at), toEpoch(row.last_edited_time, true)
    return local_time ~= nil and remote_time ~= nil and local_time > remote_time
end

-- Work out which highlight each row in the table belongs to. Used when the
-- local mapping is missing or may be incomplete.
-- Returns { known, outdated, duplicates }, or nil, err, info:
--   known       highlight ID -> row ID
--   outdated    set of highlight IDs whose row must be updated
--   duplicates  list of IDs of rows that repeat another one
-- Rows that match no highlight are left alone: they may belong to another file
-- or device that uses the same page.
local function matchRows(client, db_id, columns, highlights)
    logger.info("Reading existing rows from Notion...")
    local rows, err, info = client:queryDatabaseRows(db_id)
    if not rows then return nil, err, info end

    local known, outdated, duplicates = {}, {}, {}
    local by_id, by_created = {}, {}

    for _, row in ipairs(rows) do
        local id = rowText(row, columns.HighlightID)
        local twin = id ~= "" and by_id[id]
        if twin then
            -- Written twice by an earlier version. Use the one edited last, and
            -- remove the other unless its text was changed.
            local drop = row
            if (row.last_edited_time or "") > (twin.last_edited_time or "") then
                by_id[id], drop = row, twin
            end
            if rowText(row, columns.Text, "title") == rowText(twin, columns.Text, "title") then
                duplicates[#duplicates + 1] = drop.id
            end
        elseif id ~= "" then
            by_id[id] = row
        end
    end

    local missing, ids = {}, {}
    for _, h in ipairs(highlights) do
        ids[h.id] = true
        local row = by_id[h.id]
        if row then
            known[h.id] = row.id
            if isOutdated(row, h, columns) then outdated[h.id] = true end
        else
            missing[#missing + 1] = h
        end
    end

    -- IDs depend on the file's path, so after a book was moved or renamed its
    -- rows are recognized by their content instead, and given the new ID.
    for _, row in ipairs(rows) do
        local created = rowCreated(row, columns)
        if created and not ids[rowText(row, columns.HighlightID)] then
            by_created[created] = by_created[created] or {}
            table.insert(by_created[created], row)
        end
    end
    local adopted = {}
    for _, id in ipairs(duplicates) do adopted[id] = true end
    for _, h in ipairs(missing) do
        local text = storedText(h.text)
        for _, row in ipairs(by_created[cleanDate(h.created_at)] or {}) do
            local remote_text = rowText(row, columns.Text, "title")
            if not adopted[row.id] and (remote_text == text or isCutOff(remote_text, text)) then
                known[h.id] = row.id
                outdated[h.id] = true
                adopted[row.id] = true
                break
            end
        end
    end

    logger.info(string.format("Read %d existing rows, %d of them duplicates", #rows, #duplicates))
    return { known = known, outdated = outdated, duplicates = duplicates }
end

-- =========================================================
-- SYNC
-- =========================================================

-- Whether an error means that continuing would only produce more errors.
local function isFatal(info)
    if not info then return false end
    local status = info.status
    return info.network or info.stopped or status == 401 or status == 429 or status == 529
        or (status == 403 and not info.block_limit) or false
end

local function isServerError(info)
    return info ~= nil and info.status ~= nil and info.status >= 500
end

local function byPosition(a, b)
    local pa, pb = tonumber(a.page) or 0, tonumber(b.page) or 0
    if pa ~= pb then return pa < pb end
    return (a.created_at or "") < (b.created_at or "")
end

-- Sync one book.
--   payload  from GetHighlights.transform, plus progress
--   opts.state            what is known from the last sync of this book
--   opts.save_checkpoint  function(state): store the state right away. Called
--                         before rows are created, so that a sync cut short by
--                         a crash or an empty battery doesn't create them twice.
--   opts.on_progress      function(progress): called between steps with
--                         { current, total, new, updated, failed } or nil;
--                         returns false to stop
--   opts.skip_unchanged   don't contact Notion about this book (beyond the
--                         cached schema) if nothing about it changed locally
--
-- Returns a table with success, msg (if it failed), fatal (true if syncing
-- other books would fail, too) and next_state (to be stored, if set), and on
-- success new, updated, removed, failed, remaining, unchanged, and stopped (the
-- reason if the sync ended early; the next one picks up from there).
function SyncManager.sync(client, payload, opts)
    opts = opts or {}
    local state = opts.state or {}
    local highlights = payload.highlights
    local title = payload.title
    logger.info("=== SYNC START: " .. title .. " ===")

    local function onProgress(progress)
        return not opts.on_progress or opts.on_progress(progress) ~= false
    end
    local function failure(what, err, info)
        logger.err(what .. ": " .. tostring(err))
        return { success = false, msg = what .. ": " .. tostring(err),
                 fatal = isFatal(info) or isServerError(info) }
    end
    local STOPPED = { success = false, msg = "Stopped", fatal = true }

    if not onProgress() then return STOPPED end
    local metadata = buildMetadataProps(client, payload)

    -- == 1. What changed locally since the last sync ==
    local known, sent = {}, {}
    for id, row_id in pairs(tableOrEmpty(state.known_highlight_ids)) do
        if type(row_id) == "string" then known[id] = row_id end
    end
    local has_state = next(known) ~= nil

    -- Up to 1.2.0 the state held one date for the whole book instead of the
    -- version of each highlight.
    local last_sent = tableOrEmpty(state.sent_versions)
    local legacy_cursor = not state.sent_versions and cleanDate(state.last_successful_sync)
    local legacy_pending = tableOrEmpty(state.pending_update_ids)
    local function isUpToDate(h)
        if legacy_cursor then
            local date = cleanDate(h.updated_at)
            return not legacy_pending[h.id] and not (date and date > legacy_cursor)
        end
        return last_sent[h.id] == versionOf(h)
    end

    local current, unchanged = {}, has_state and not state.incomplete and not state.obsolete_row_ids
    for _, h in ipairs(highlights) do
        current[h.id] = true
        if not known[h.id] or not isUpToDate(h) then unchanged = false end
    end
    for id in pairs(known) do
        if not current[id] then unchanged = false end
    end

    if opts.skip_unchanged and unchanged and state.page_id and state.annotations_db_id
            and deepEqual(metadata, state.last_metadata or {}) then
        logger.info("=== SYNC SKIPPED (no local changes): " .. title .. " ===")
        return { success = true, unchanged = true, new = 0, updated = 0, removed = 0, failed = 0, remaining = 0 }
    end

    -- == 2. Book page ==
    if not onProgress() then return STOPPED end
    local page_id, written_or_err, page_info = resolveBookPage(client, title, state.page_id, metadata)
    if not page_id then
        return failure("Book page", written_or_err, page_info)
    end

    local last_metadata = state.last_metadata
    if written_or_err == true then
        last_metadata = metadata
    elseif next(metadata) ~= nil
            and (page_id ~= state.page_id or not deepEqual(metadata, last_metadata or {})) then
        local ok, err = client:updatePageProperties(page_id, metadata)
        if ok then
            last_metadata = metadata
        else
            logger.warn("Updating book metadata failed (retried next sync): " .. tostring(err))
        end
    end

    -- == 3. Annotations table ==
    if not onProgress() then return STOPPED end
    local db_id, is_new_or_err, db_info = resolveAnnotationsDb(client, page_id, state.annotations_db_id)
    if not db_id then
        return failure("Annotations table", is_new_or_err, db_info)
    end
    local columns, columns_err, columns_info = resolveColumns(client, db_id)
    if not columns then
        return failure("Annotations table", columns_err, columns_info)
    end

    -- == 4. Which rows exist already ==
    local same_table = has_state and db_id == state.annotations_db_id
    local outdated, obsolete = {}, {}
    if same_table then
        for _, row_id in ipairs(tableOrEmpty(state.obsolete_row_ids)) do
            obsolete[#obsolete + 1] = row_id
        end
    else
        known = {}
    end
    if is_new_or_err ~= true and (not same_table or state.incomplete) then
        if not onProgress() then return STOPPED end
        local match, match_err, match_info = matchRows(client, db_id, columns, highlights)
        if not match then
            return failure("Reading existing rows", match_err, match_info)
        end
        for id, row_id in pairs(match.known) do
            if not known[id] and not match.outdated[id] then sent[id] = true end
            known[id] = row_id
        end
        outdated = match.outdated
        for _, row_id in ipairs(match.duplicates) do
            obsolete[#obsolete + 1] = row_id
        end
    end

    -- == 5. Plan ==
    table.sort(highlights, byPosition)
    local work = {}
    for _, h in ipairs(highlights) do
        if known[h.id] and not outdated[h.id]
                and (sent[h.id] or (same_table and isUpToDate(h))) then
            sent[h.id] = versionOf(h)
        else
            sent[h.id] = nil
            work[#work + 1] = h
        end
    end
    for id, row_id in pairs(known) do
        if not current[id] then
            known[id] = nil
            obsolete[#obsolete + 1] = row_id
        end
    end

    local function buildState(incomplete)
        return {
            page_id = page_id,
            annotations_db_id = db_id,
            known_highlight_ids = known,
            sent_versions = sent,
            obsolete_row_ids = #obsolete > 0 and obsolete or nil,
            last_metadata = last_metadata,
            incomplete = incomplete or nil,
        }
    end

    -- == 6. Create and update rows ==
    local result = { success = true, new = 0, updated = 0, removed = 0, failed = 0, remaining = 0 }
    local failures_in_a_row = 0
    local creation_blocked, checkpoint_saved, unconfirmed

    local function create(h)
        if creation_blocked then return nil, creation_blocked, { block_limit = true } end
        if not checkpoint_saved and opts.save_checkpoint then
            opts.save_checkpoint(buildState(true))
            checkpoint_saved = true
        end
        local row_id, err, info = createRow(client, db_id, h, buildRow(h, columns), columns)
        if row_id then
            known[h.id] = row_id
            result.new = result.new + 1
            return true
        end
        if info and info.ambiguous then unconfirmed = true end
        if info and info.block_limit then creation_blocked = err end
        return nil, err, info
    end

    local function push(h)
        local row_id = known[h.id]
        if not row_id then return create(h) end
        local had_note = (last_sent[h.id] or ""):sub(-2) == "|n"
        local ok, err, info = updateRow(client, row_id, buildRow(h, columns, had_note), columns)
        if ok then
            result.updated = result.updated + 1
            return true
        elseif NotionClient.isGoneError(err, info) then
            logger.warn("Row for highlight " .. h.id .. " was deleted in Notion, recreating")
            known[h.id] = nil
            return create(h)
        end
        return nil, err, info
    end

    for i, h in ipairs(work) do
        local ok, err, info = push(h)
        if ok then
            sent[h.id] = versionOf(h)
            failures_in_a_row = 0
        else
            logger.err("Highlight " .. h.id .. " failed (retried next sync): " .. tostring(err))
            result.failed = result.failed + 1
            result.last_error = tostring(err)
            -- A rejected highlight says nothing about the others.
            if not (info and (info.status == 400 or info.block_limit)) then
                failures_in_a_row = failures_in_a_row + 1
            end
            if isFatal(info) then
                result.fatal, result.stopped = true, tostring(err)
            elseif failures_in_a_row >= MAX_CONSECUTIVE_FAILURES then
                result.fatal, result.stopped = isServerError(info), tostring(err)
            end
        end
        if not onProgress({
            current = i, total = #work,
            new = result.new, updated = result.updated, failed = result.failed,
        }) then
            result.fatal, result.stopped = true, "Stopped"
        end
        if result.stopped then
            result.remaining = #work - i
            break
        end
    end

    -- == 7. Remove rows whose highlights were deleted ==
    local kept = {}
    for _, row_id in ipairs(obsolete) do
        if result.stopped then
            kept[#kept + 1] = row_id
        else
            local ok, err, info = client:archivePage(row_id)
            if ok then
                result.removed = result.removed + 1
            elseif not NotionClient.isGoneError(err, info) then
                logger.warn("Removing a row failed (retried next sync): " .. tostring(err))
                kept[#kept + 1] = row_id
                if isFatal(info) then result.fatal, result.stopped = true, tostring(err) end
            end
            if not result.stopped and not onProgress() then
                result.fatal, result.stopped = true, "Stopped"
            end
        end
    end
    obsolete = kept

    logger.info(string.format("=== SYNC %s: new=%d updated=%d removed=%d failed=%d remaining=%d ===",
        result.stopped and "STOPPED" or "DONE",
        result.new, result.updated, result.removed, result.failed, result.remaining))

    result.next_state = buildState(unconfirmed)
    return result
end

return SyncManager
