local logger = require("custom_logger")
local NotionClient = require("notion_client")

local SyncManager = {}

local ANNOTATIONS_DB_TITLE = "Annotations"
local EPOCH = "1970-01-01 00:00:00"
local FAR_FUTURE = "9999-12-31 23:59:59"

local function toNotionDate(date_str)
    if type(date_str) ~= "string" or date_str == "" then return nil end
    local iso = date_str:gsub(" ", "T"):sub(1, 19)
    if iso:match("^%d%d%d%d%-%d%d%-%d%d") then
        return iso
    end
    return nil
end

local function cleanDate(date_str)
    if type(date_str) ~= "string" or date_str == "" then return nil end
    local iso = date_str:gsub("T", " "):gsub("%s+", " ")
    if not iso:find(" ") then
        iso = iso .. " 00:00:00"
    end
    return iso:sub(1, 19)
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

local function buildRowProperties(h)
    local props = {
        Text = { title = NotionClient.richText(h.text) },
        Page = { number = tonumber(h.page) or 0 },
        HighlightID = { rich_text = {{ text = { content = h.id } }} },
    }

    local created = toNotionDate(h.created_at)
    if created then
        props.Created = { date = { start = created } }
    end
    if h.note and h.note ~= "" then
        props.Note = { rich_text = NotionClient.richText(h.note) }
    end
    if h.chapter and h.chapter ~= "" then
        props.Chapter = { rich_text = NotionClient.richText(h.chapter) }
    end

    return props
end

-- =========================================================
-- METADATA
-- =========================================================

local function formatMetadataValue(val_type, value)
    if value == nil or value == "" then return nil end
    if val_type == "rich_text" then
        return { rich_text = NotionClient.richText(tostring(value)) }
    elseif val_type == "number" then
        local n = tonumber(value)
        if not n or n ~= n or n == math.huge or n == -math.huge then return nil end
        return { number = n }
    elseif val_type == "select" then
        return { select = { name = tostring(value) } }
    elseif val_type == "multi_select" then
        local tags = {}
        for part in tostring(value):gmatch("[^;]+") do
            local clean = part:match("^%s*(.-)%s*$"):gsub(",", "")  -- Notion forbids commas
            if clean ~= "" then
                tags[#tags + 1] = { name = clean }
            end
        end
        if #tags == 0 then return nil end
        return { multi_select = tags }
    elseif val_type == "date" then
        local d = tostring(value):sub(1, 10)
        if d:match("^%d%d%d%d%-%d%d%-%d%d$") then
            return { date = { start = d } }
        end
    elseif val_type == "url" then
        return { url = tostring(value) }
    end
    -- "title" is deliberately not mapped: it would overwrite the book's name.
    return nil
end

-- Build the book page's metadata properties for whichever of the optional
-- columns exist in the user's books database (matched case-insensitively).
local function buildMetadataProps(client, payload)
    local enabled = true
    if client.config and client.config.metadata_sync ~= nil then
        enabled = client.config.metadata_sync and true or false
    end
    if not enabled then return {} end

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
        if m.value ~= nil then
            for _, target in ipairs(m.targets) do
                local column = by_lower[target]
                if column then
                    props[column.name] = formatMetadataValue(column.type, m.value)
                    break
                end
            end
        end
    end
    return props
end

-- =========================================================
-- RESOLVING THE BOOK PAGE AND ITS ANNOTATIONS DATABASE
-- =========================================================

-- Each check returns true if the object exists, false if it is gone (deleted
-- or in Notion's trash), or nil, err if that could not be determined — in which
-- case the caller must stop rather than risk creating a duplicate.
local function checkPage(client, page_id)
    local page, err, info = client:getPage(page_id)
    if page then return not page.archived end
    if info and info.status == 404 then return false end
    return nil, err
end

local function checkDatabase(client, db_id)
    client:clearDatabaseCache(db_id)
    local db, err, info = client:getDatabase(db_id)
    if db then return not db.archived end
    if info and info.status == 404 then return false end
    return nil, err
end

local function findAnnotationsDbInChildren(client, page_id)
    local children, err = client:getBlockChildren(page_id)
    if not children then return nil, err end

    for _, block in ipairs(children) do
        if block.type == "child_database"
            and block.child_database
            and block.child_database.title == ANNOTATIONS_DB_TITLE then
            logger.info("Found existing annotations DB: " .. block.id)
            return block.id
        end
    end
    return nil
end

-- Returns db_id, is_new_db — or nil, err.
local function resolveAnnotationsDb(client, page_id, cached_db_id, yield_func)
    if cached_db_id and cached_db_id ~= "" then
        logger.info("Checking cached annotations DB: " .. cached_db_id)
        local exists, err = checkDatabase(client, cached_db_id)
        if exists then return cached_db_id, false end
        if exists == nil then return nil, err end
        logger.warn("Cached annotations DB is gone")
    end

    logger.info("Scanning page children for annotations DB...")
    if yield_func then yield_func() end
    local db_id, scan_err = findAnnotationsDbInChildren(client, page_id)
    if db_id then return db_id, false end
    if scan_err then
        -- Don't create a table we can't prove is missing: it could end up
        -- next to the existing one.
        return nil, scan_err
    end

    logger.info("Creating new annotations database on page " .. page_id)
    if yield_func then yield_func() end
    local new_db, create_err, info = client:createInlineDatabase(page_id, ANNOTATIONS_DB_TITLE)
    if not new_db and info and info.ambiguous then
        local found = findAnnotationsDbInChildren(client, page_id)
        if found then return found, true end
    end
    if not new_db then
        logger.err("Failed to create annotations DB: " .. tostring(create_err))
        return nil, create_err
    end
    if not new_db.id then
        logger.err("Annotations DB created but response has no id")
        return nil, "No id in response"
    end
    logger.info("Created annotations DB: " .. new_db.id)
    return new_db.id, true
end

-- Returns page_id, was_created — or nil, err.
local function resolveBookPage(client, title, cached_page_id, extra_props, yield_func)
    if cached_page_id and cached_page_id ~= "" then
        logger.info("Checking cached page: " .. cached_page_id)
        local exists, err = checkPage(client, cached_page_id)
        if exists then return cached_page_id, false end
        if exists == nil then return nil, err end
        logger.warn("Cached page is gone, searching by title")
        client:clearPageCache(title)
    end

    if yield_func then yield_func() end
    local page, search_err = client:findPage(title)
    if page then
        logger.info("Found page by title: " .. page.id)
        return page.id, false
    end
    if search_err then
        logger.err("Page search failed: " .. tostring(search_err))
        return nil, search_err
    end

    logger.info("Creating new page: " .. title)
    if yield_func then yield_func() end
    local new_page, create_err, info = client:createPage(title, extra_props)
    if not new_page and info and info.ambiguous then
        client:clearPageCache(title)
        local found = client:findPage(title)
        if found then return found.id, true end
    end
    if not new_page then
        logger.err("Failed to create page: " .. tostring(create_err))
        return nil, create_err
    end
    logger.info("Created page: " .. new_page.id)
    return new_page.id, true
end

-- =========================================================
-- ROWS
-- =========================================================

local function extractHighlightId(row)
    local prop = row.properties and row.properties.HighlightID
    if not prop or not prop.rich_text or #prop.rich_text == 0 then return nil end
    return prop.rich_text[1].plain_text
end

-- Rebuild the highlight -> row mapping from the rows already in Notion.
-- Returns the mapping, or nil, err if the rows could not be read.
local function rebuildStateFromRemote(client, ann_db_id, yield_func)
    logger.info("Rebuilding sync state from remote rows...")
    local rows, err = client:queryDatabaseRows(ann_db_id)
    if not rows then
        return nil, err
    end
    local recovered = {}
    for _, row in ipairs(rows) do
        local hid = extractHighlightId(row)
        if hid and hid ~= "" then
            recovered[hid] = row.id
        end
    end
    logger.info("Recovered " .. #rows .. " rows from remote")
    if yield_func then yield_func() end
    return recovered
end

-- Create the row for highlight h. If the request may have been applied even
-- though no response came back, look for the row before trying again, so a
-- flaky connection doesn't leave duplicate rows behind.
local function createRowDeduped(client, ann_db_id, h, props)
    local row, err, info = client:createRow(ann_db_id, props)
    if row and row.id then return row.id end
    if not (info and info.ambiguous) then return nil, err end

    local rows = client:queryDatabaseRows(ann_db_id, {
        filter = { property = "HighlightID", rich_text = { equals = h.id } },
    })
    if not rows then
        return nil, err  -- can't tell; the next sync will try again
    end
    if rows[1] and rows[1].id then
        logger.info("Row for highlight " .. h.id .. " had been created; reusing it")
        return rows[1].id
    end

    row, err = client:createRow(ann_db_id, props)
    if row and row.id then return row.id end
    return nil, err
end

-- True if anything about this book needs sending to Notion, judged from local
-- state alone.
local function hasLocalChanges(highlights, known, pending, last_sync_clean)
    local current = {}
    for _, h in ipairs(highlights) do
        current[h.id] = true
        if type(known[h.id]) ~= "string" or pending[h.id] then return true end
        local d = cleanDate(h.updated_at)
        if d and d > last_sync_clean then return true end
    end
    for hid in pairs(known) do
        if not current[hid] then return true end
    end
    return false
end

-- =========================================================
-- SYNC
-- =========================================================

-- yield_func(progress_info) is called between steps; progress_info is
--   { current, total, new, updated, failed } or nil.
-- opts.skip_unchanged: return early, without contacting Notion beyond the
--   (cached) schema lookup, when nothing about the book changed locally.
--   Used by Sync All; single-book sync always verifies the remote side.
function SyncManager.sync(client, payload, notify_func, yield_func, book_state, opts)
    book_state = book_state or {}
    opts = opts or {}
    local title = payload.title
    logger.info("=== SYNC START: " .. title .. " ===")
    if yield_func then yield_func() end

    local old_known = type(book_state.known_highlight_ids) == "table" and book_state.known_highlight_ids or {}
    local has_state = next(old_known) ~= nil
    local pending = type(book_state.pending_update_ids) == "table" and book_state.pending_update_ids or {}

    -- == 1. Metadata ==
    local extra_props = buildMetadataProps(client, payload)

    if opts.skip_unchanged and has_state
            and book_state.page_id and book_state.annotations_db_id
            and not hasLocalChanges(payload.highlights, old_known, pending,
                cleanDate(book_state.last_successful_sync) or EPOCH)
            and deepEqual(extra_props, book_state.last_metadata or {}) then
        logger.info("=== SYNC SKIPPED (no local changes): " .. title .. " ===")
        return { success = true, unchanged = true, new = 0, updated = 0, removed = 0, failed = 0,
                 next_state = book_state }
    end

    -- == 2. Book page ==
    local page_id, created_or_err = resolveBookPage(
        client, title, book_state.page_id, extra_props, yield_func
    )
    if not page_id then
        return { success = false, msg = "Page: " .. tostring(created_or_err) }
    end

    local last_metadata = book_state.last_metadata
    if created_or_err == true then
        last_metadata = extra_props  -- the page was created with them
    elseif next(extra_props) ~= nil
            and (page_id ~= book_state.page_id or not deepEqual(extra_props, last_metadata or {})) then
        logger.info("Metadata changed, updating book page")
        local ok_meta, meta_err = client:updatePageProperties(page_id, extra_props)
        if ok_meta then
            last_metadata = extra_props
        else
            logger.warn("Updating book metadata failed (retried next sync): " .. tostring(meta_err))
        end
    end
    if yield_func then yield_func() end

    -- == 3. Annotations database ==
    local ann_db_id, is_new_or_err = resolveAnnotationsDb(
        client, page_id, book_state.annotations_db_id, yield_func
    )
    if not ann_db_id then
        return { success = false, msg = "Annotations DB: " .. tostring(is_new_or_err) }
    end
    local is_new_db = (is_new_or_err == true)
    local db_changed = book_state.annotations_db_id ~= nil and book_state.annotations_db_id ~= ""
        and ann_db_id ~= book_state.annotations_db_id
    if yield_func then yield_func() end

    -- == 4. Which rows exist already ==
    local known = {}
    local last_sync_clean
    if is_new_db then
        logger.info("Fresh DB — full sync")
        last_sync_clean = EPOCH
        pending = {}
    elseif db_changed or not has_state then
        -- Existing table we have no (valid) mapping for: read it, so rows that
        -- are already there aren't created a second time.
        local recovered, rec_err = rebuildStateFromRemote(client, ann_db_id, yield_func)
        if not recovered then
            return { success = false, msg = "Could not read existing rows: " .. tostring(rec_err) }
        end
        known = recovered
        -- Rows found remotely already hold their content; only create missing ones.
        last_sync_clean = FAR_FUTURE
        pending = {}
    else
        for hid, row_id in pairs(old_known) do known[hid] = row_id end
        last_sync_clean = cleanDate(book_state.last_successful_sync) or EPOCH
    end

    -- == 5. Sort highlights by page, then created ==
    table.sort(payload.highlights, function(a, b)
        local pa = tonumber(a.page) or 0
        local pb = tonumber(b.page) or 0
        if pa ~= pb then return pa < pb end
        return (a.created_at or "") < (b.created_at or "")
    end)

    local current_ids = {}
    for _, h in ipairs(payload.highlights) do
        current_ids[h.id] = true
    end

    -- == 6. Upsert ==
    local max_updated_at = EPOCH
    local total_highlights = #payload.highlights
    local count_new, count_updated, count_failed = 0, 0, 0
    local next_pending = {}

    for i, h in ipairs(payload.highlights) do
        local h_date = cleanDate(h.updated_at)
        if h_date and h_date > max_updated_at then
            max_updated_at = h_date
        end

        local row_id = known[h.id]
        if type(row_id) == "string" then
            if (h_date and h_date > last_sync_clean) or pending[h.id] then
                local props = buildRowProperties(h)
                local ok_upd, upd_err, upd_info = client:updatePageProperties(row_id, props)
                if ok_upd then
                    count_updated = count_updated + 1
                elseif NotionClient.isGoneError(upd_err, upd_info) then
                    logger.warn("Row " .. i .. " was deleted in Notion, recreating")
                    local new_id, row_err = createRowDeduped(client, ann_db_id, h, props)
                    if new_id then
                        known[h.id] = new_id
                        count_new = count_new + 1
                    else
                        logger.err("Recreate row " .. i .. " failed: " .. tostring(row_err))
                        known[h.id] = nil  -- created from scratch next sync
                        count_failed = count_failed + 1
                    end
                else
                    logger.err("Update row " .. i .. " failed (retried next sync): " .. tostring(upd_err))
                    next_pending[h.id] = true
                    count_failed = count_failed + 1
                end
            end
        else
            local new_id, row_err = createRowDeduped(client, ann_db_id, h, buildRowProperties(h))
            if new_id then
                known[h.id] = new_id
                count_new = count_new + 1
            else
                -- Not in the mapping, so the next sync creates it again.
                logger.err("Create row " .. i .. " failed: " .. tostring(row_err))
                count_failed = count_failed + 1
            end
        end

        if yield_func then
            yield_func({
                current = i,
                total = total_highlights,
                new = count_new,
                updated = count_updated,
                failed = count_failed,
            })
        end
    end

    -- == 7. Archive rows whose highlights were deleted locally ==
    local count_removed = 0
    local next_known = {}
    for hid, row_id in pairs(known) do
        if current_ids[hid] then
            next_known[hid] = row_id
        elseif type(row_id) == "string" then
            local ok_arch, archive_err, archive_info = client:archivePage(row_id)
            if ok_arch then
                count_removed = count_removed + 1
            elseif not NotionClient.isGoneError(archive_err, archive_info) then
                logger.warn("Remove orphan failed (retried next sync): " .. tostring(archive_err))
                next_known[hid] = row_id
            end
            if yield_func then yield_func() end
        end
    end

    if count_removed > 0 then
        logger.info("Removed " .. count_removed .. " orphaned rows")
    end

    logger.info(string.format(
        "=== SYNC DONE: new=%d updated=%d removed=%d failed=%d ===",
        count_new, count_updated, count_removed, count_failed
    ))

    return {
        success = true,
        new = count_new,
        updated = count_updated,
        removed = count_removed,
        failed = count_failed,
        next_state = {
            page_id = page_id,
            annotations_db_id = ann_db_id,
            last_successful_sync = max_updated_at,
            known_highlight_ids = next_known,
            pending_update_ids = next(next_pending) and next_pending or nil,
            last_metadata = last_metadata,
        }
    }
end

return SyncManager
