local Menus = {}

function Menus.register(plugin, menu_items)
    -- NotionSync submenu in the tools menu
    menu_items.notion_sync_menu = {
        text = "NotionSync",
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = "Sync Highlights to Notion",
                callback = function() plugin:onSyncRequested() end,
            },
            {
                text = "Sync All Highlights to Notion",
                callback = function() plugin:onSyncAllBooksRequested() end,
            },
            {
                text = "Reset Sync State",
                callback = function() plugin:resetSyncState() end,
            },
            {
                text = "Check for Updates",
                callback = function() plugin:checkForUpdates() end,
            },
            {
                text = "Settings",
                callback = function() plugin:showConfigMenu() end,
            },
        },
    }
end

return Menus
