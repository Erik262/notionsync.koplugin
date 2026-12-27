local _ = require("gettext")

-- Plugin metadata shown in KOReader's plugin management. Required: KOReader
-- loads this file instead of main.lua while the plugin is disabled.
return {
    fullname = _("NotionSync"),
    description = _([[Syncs your book highlights and notes to a Notion database.]]),
    -- Must be the same as PLUGIN_VERSION in main.lua. Read by the App Store
    -- plugin to tell whether an update is available.
    version = "1.2.0",
}
