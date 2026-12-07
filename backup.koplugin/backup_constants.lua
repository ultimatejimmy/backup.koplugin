--[[--
backup_constants.lua
Constants and configuration definitions for backup.koplugin
--]]

local Constants = {}

-- Core plugins bundled by default with KOReader.
-- These are skipped during backup creation to keep archive sizes small (5-20MB instead of 150MB+).
Constants.CORE_KOREADER_PLUGINS = {
    ["archiveviewer.koplugin"] = true,
    ["autodim.koplugin"] = true,
    ["autostandby.koplugin"] = true,
    ["autosuspend.koplugin"] = true,
    ["autoturn.koplugin"] = true,
    ["autowarmth.koplugin"] = true,
    ["batterystat.koplugin"] = true,
    ["bookshortcuts.koplugin"] = true,
    ["calibre.koplugin"] = true,
    ["cloudstorage.koplugin"] = true,
    ["coverbrowser.koplugin"] = true,
    ["coverimage.koplugin"] = true,
    ["docsettingtweak.koplugin"] = true,
    ["exporter.koplugin"] = true,
    ["externalkeyboard.koplugin"] = true,
    ["gestures.koplugin"] = true,
    ["hello.koplugin"] = true,
    ["hotkeys.koplugin"] = true,
    ["httpinspector.koplugin"] = true,
    ["japanese.koplugin"] = true,
    ["keepalive.koplugin"] = true,
    ["kosync.koplugin"] = true,
    ["movetoarchive.koplugin"] = true,
    ["newsdownloader.koplugin"] = true,
    ["opds.koplugin"] = true,
    ["perceptionexpander.koplugin"] = true,
    ["profiles.koplugin"] = true,
    ["qrclipboard.koplugin"] = true,
    ["readtimer.koplugin"] = true,
    ["ssh.koplugin"] = true,
    ["statistics.koplugin"] = true,
    ["systemstat.koplugin"] = true,
    ["terminal.koplugin"] = true,
    ["texteditor.koplugin"] = true,
    ["timesync.koplugin"] = true,
    ["vocabbuilder.koplugin"] = true,
    ["wallabag.koplugin"] = true,
    ["wechatwork.koplugin"] = true,
}

-- Keys in settings.reader.lua that are strictly bound to physical hardware,
-- display drivers, e-ink waveform controllers, or platform sensors.
-- These are stripped when restoring in cross-device migration mode.
Constants.HARDWARE_KEYS = {
    -- Display & Blitter driver flags
    ["dev_no_hw_dither"] = true,
    ["dev_no_sw_dither"] = true,
    ["dev_no_c_blitter"] = true,
    ["mxcfb_bypass_wait_for"] = true,
    ["screen_dpi"] = true,
    ["dev_dpi"] = true,
    ["screen_width"] = true,
    ["screen_height"] = true,
    ["viewport_width"] = true,
    ["viewport_height"] = true,
    ["color_rendering"] = true,
    ["eink_full_refresh_cycles"] = true,
    ["eink_refresh_interval"] = true,
    ["closed_rotation_mode"] = true,
    ["screen_mode"] = true,
    ["hw_rotation"] = true,

    -- Frontlight & Warmth curves / sensors
    ["frontlight_intensity"] = true,
    ["is_frontlight_on"] = true,
    ["frontlight_warmth"] = true,
    ["frontlight_warmth_range"] = true,
    ["auto_warmth_settings"] = true,
    ["kindle_hall_effect_sensor_enabled"] = true,
    ["remarkable_hall_effect_sensor_enabled"] = true,
    ["battery_stats"] = true,

    -- Hardware input & touch drivers
    ["input_lock_gsensor"] = true,
    ["input_invert_page_turn_keys"] = true,
    ["ges_tap_interval_ms"] = true,
    ["ges_double_tap_interval_ms"] = true,
    ["ges_two_finger_tap_duration_ms"] = true,
    ["ges_hold_interval_ms"] = true,
    ["ges_swipe_interval_ms"] = true,
    ["multitouch_emulation"] = true,

    -- Platform & OS-specific keys (Android / Kindle / Kobo)
    ["android_screen_timeout"] = true,
    ["disable_android_fullscreen"] = true,
    ["android_ignore_volume_keys"] = true,
    ["android_ignore_back_button"] = true,
    ["haptic_feedback_override"] = true,
    ["device_id"] = true,
    ["wifi_timeout"] = true,
    ["wifi_connection_checker"] = true,
    ["terminal_shell"] = true,
}

-- Settings containing absolute filesystem paths that vary across platforms
-- (e.g. /mnt/onboard on Kobo vs /mnt/us on Kindle vs /storage/emulated/0 on Android).
-- In cross-device migration mode, these are reset to target device defaults.
Constants.DEVICE_PATH_KEYS = {
    ["home_dir"] = true,
    ["lastdir"] = true,
    ["lastfile"] = true,
    ["download_dir"] = true,
    ["inbox_dir"] = true,
    ["annotations_export_folder"] = true,
    ["extra_plugin_paths"] = true,
    ["screensaver_dir"] = true,
    ["FilebrowserPlus_dataPath"] = true,
    ["folder_shortcuts"] = true,
}

-- Available backup components that can be toggled by the user
Constants.COMPONENTS = {
    SETTINGS = "settings",
    PLUGINS = "plugins",
    PATCHES = "patches",
    FONTS = "fonts",
    ICONS = "icons",
    SCREENSAVERS = "screensavers",
    STYLETWEAKS = "styletweaks",
    DOCSETTINGS = "docsettings",
    HISTORY = "history",
    DICTIONARIES = "dictionaries",
    BOOKS = "books",
}

-- SQLite databases owned by the HISTORY component. Only these are ever backed up
-- or restored; other databases (e.g. CoverBrowser's bookinfo_cache.sqlite3) are
-- held open by KOReader for the whole session and must never be swapped.
Constants.HISTORY_DATABASES = { "statistics.sqlite3", "vocabulary_builder.sqlite3" }

-- Restored databases are staged next to the live file with this suffix and only
-- moved into place on the next KOReader start, before any plugin opens them.
Constants.PENDING_DB_SUFFIX = ".pending"

-- Default selection states for components when creating a backup
Constants.DEFAULT_COMPONENT_SELECTION = {
    [Constants.COMPONENTS.SETTINGS] = true,
    [Constants.COMPONENTS.PLUGINS] = true,
    [Constants.COMPONENTS.PATCHES] = true,
    [Constants.COMPONENTS.FONTS] = true,
    [Constants.COMPONENTS.ICONS] = true,
    [Constants.COMPONENTS.SCREENSAVERS] = true,
    [Constants.COMPONENTS.STYLETWEAKS] = true,
    [Constants.COMPONENTS.DOCSETTINGS] = false, -- Opt-in (can be thousands of files)
    [Constants.COMPONENTS.HISTORY] = true,
    [Constants.COMPONENTS.DICTIONARIES] = false, -- Opt-in (can be gigabytes)
    [Constants.COMPONENTS.BOOKS] = false, -- Opt-in (can be hundreds of megabytes / gigabytes)
}

-- Book backup scope modes
Constants.BOOK_BACKUP_MODES = {
    IN_PROGRESS = "in_progress",
    ALL = "all",
    FOLDERS = "folders",
}

-- Book backup size thresholds & limits
Constants.BOOK_LARGE_PAYLOAD_WARN_BYTES = 250 * 1024 * 1024 -- 250 MB confirmation warning
Constants.DISK_SPACE_HEADROOM_BYTES = 32 * 1024 * 1024 -- 32 MB safety headroom

-- Document file extensions supported for book backups (lower-cased)
Constants.BOOK_EXTENSIONS = {
    ["epub"] = true,
    ["kepub"] = true,
    ["pdf"] = true,
    ["mobi"] = true,
    ["azw"] = true,
    ["azw3"] = true,
    ["kfx"] = true,
    ["fb2"] = true,
    ["cbz"] = true,
    ["cbr"] = true,
    ["cb7"] = true,
    ["cbt"] = true,
    ["djvu"] = true,
    ["djv"] = true,
    ["txt"] = true,
    ["md"] = true,
    ["rtf"] = true,
    ["html"] = true,
    ["htm"] = true,
    ["xhtml"] = true,
    ["mhtml"] = true,
    ["chm"] = true,
    ["doc"] = true,
    ["docx"] = true,
    ["odt"] = true,
    ["pdb"] = true,
    ["prc"] = true,
    ["oxps"] = true,
    ["xps"] = true,
}

-- Document file extensions that are already compressed; use ZIP STORE to avoid wasted CPU
Constants.PRECOMPRESSED_BOOK_EXTENSIONS = {
    ["epub"] = true,
    ["kepub"] = true,
    ["cbz"] = true,
    ["pdf"] = true,
    ["mobi"] = true,
    ["azw3"] = true,
    ["kfx"] = true,
    ["djvu"] = true,
    ["djv"] = true,
    ["docx"] = true,
    ["odt"] = true,
}

-- Default configuration values for backup.koplugin settings
Constants.DEFAULT_SETTINGS = {
    default_format = "zip", -- "zip" or "tar.gz"
    custom_backup_dir = nil, -- nil = use <DataStorage:getDataDir()>/backups
    custom_books_dir = nil, -- nil = use home_dir
    custom_books_dirs = nil, -- nil or table: list of book root directories
    retention_limit = 5, -- number of rolling backups to keep (0 = unlimited)
    clean_slate_restore = false, -- whether to delete unlisted user plugins on restore
    auto_sanitize_cross_device = true, -- auto-detect and sanitize on cross-device restore
    beam_relay_url = "https://backup.ultimatejimmy.workers.dev", -- default edge relay URL
    cloud_provider = "none", -- "none", "gdrive", "webdav", "ftp", "sftp"
    cloud_remote_dir = "koreader_backups",
    cloud_prune_remote = true,
    upload_to_cloud = true, -- upload directly to cloud on backup creation when cloud is configured
    auto_backup_enabled = false, -- enable scheduled backup reminders
    auto_backup_interval = 604800, -- 7 days in seconds
    auto_backup_grace_period = 150, -- 150 seconds (2.5 minutes) post-wake grace period
    auto_backup_cloud_upload = false, -- automatically upload scheduled backup to cloud if connected
    auto_backup_components = nil, -- nil = defaults to copy of DEFAULT_COMPONENT_SELECTION
    auto_backup_last_time = 0, -- timestamp of last backup
    manual_backup_components = nil, -- nil = defaults to copy of DEFAULT_COMPONENT_SELECTION
    manual_backup_selected_plugins = nil, -- nil = select all available
    manual_backup_selected_patches = nil,
    manual_backup_selected_fonts = nil,
    manual_backup_selected_dicts = nil,
    manual_backup_book_mode = "in_progress", -- "in_progress", "all", or "folders"
    manual_backup_selected_book_folders = nil, -- nil or map of folder_path -> true
    auto_backup_book_mode = "in_progress",
    auto_backup_selected_book_folders = nil,
    delete_local_after_cloud_upload = false,
}

-- Scheduled backup interval presets (in seconds)
Constants.AUTO_BACKUP_INTERVALS = {
    THREE_DAYS = 259200,   -- 3 days
    WEEKLY = 604800,       -- 7 days
    TWO_WEEKS = 1209600,   -- 14 days
    MONTHLY = 2592000,     -- 30 days
}

-- Scheduled backup snooze duration presets (in seconds)
Constants.AUTO_BACKUP_SNOOZE_DURATIONS = {
    ONE_HOUR = 3600,       -- 1 hour
    FOUR_HOURS = 14400,    -- 4 hours
    ONE_DAY = 86400,       -- 1 day (24 hours)
}

-- Cloud storage providers (Phase 1: WebDAV, FTP, SFTP, Google Drive)
Constants.CLOUD_PROVIDERS = {
    NONE = "none",
    GDRIVE = "gdrive",
    WEBDAV = "webdav",
    FTP = "ftp",
    SFTP = "sftp",
    ONEDRIVE = "onedrive", -- Phase 2
    DROPBOX = "dropbox",   -- Phase 2
}

Constants.CLOUD_DEFAULT_REMOTE_DIR = "koreader_backups"

-- OAuth2 app registrations (installed-app / device-code flow — client_id is public by design)
Constants.OAUTH_GDRIVE_CLIENT_ID = "444320595925-2mlkslggov1f25qv45th2tq3dl466f9u.apps.googleusercontent.com"
Constants.OAUTH_ONEDRIVE_CLIENT_ID = "982359c5-d74b-408c-8ff0-7d43c678195e"
Constants.OAUTH_DROPBOX_CLIENT_ID = "khboin1ohr74q7y"
Constants.OAUTH_DEFAULT_RELAY_URL = "https://backup.ultimatejimmy.workers.dev"

-- Beam cross-device transfer constants
Constants.BEAM_DEFAULT_RELAY_URL = "https://backup.ultimatejimmy.workers.dev"
Constants.BEAM_WEB_PORTAL_URL = "https://backup.ultimatejimmy.workers.dev"
Constants.BEAM_CODE_LENGTH = 6
Constants.BEAM_TTL_SECONDS = 900 -- 15 minutes
Constants.BEAM_MAGIC_HEADER = "KOBEAM01"

-- Filename patterns and directory names
Constants.BACKUP_DIR_NAME = "backups"
Constants.ROLLBACK_DIR_NAME = "rollback"
Constants.ROLLBACK_FILE_NAME = "rollback_before_restore"
Constants.STAGING_DIR_NAME = "backup_staging"
Constants.MANIFEST_FILE_NAME = "manifest.json"
Constants.ARCHIVE_SIDECARS_PREFIX = "docsettings/sidecars"
Constants.ARCHIVE_SIDECARS_ROOTS_PREFIX = "docsettings/sidecars_roots"
Constants.ARCHIVE_SIDECARS_ABS_PREFIX = "docsettings/sidecars_abs"
Constants.ARCHIVE_BOOKS_PREFIX = "books/primary"
Constants.ARCHIVE_BOOKS_ROOTS_PREFIX = "books/roots"
Constants.ARCHIVE_BOOKS_ABS_PREFIX = "books/abs"

-- Directory names to prune/skip when scanning library folders for .sdr sidecars
Constants.EXCLUDED_SCAN_DIRS = {
    [".git"] = true,
    [".github"] = true,
    [".koreader"] = true,
    [".kobo"] = true,
    [".system"] = true,
    [".thumbnails"] = true,
    ["cache"] = true,
    ["backup_staging"] = true,
    ["backups"] = true,
    ["Android"] = true,
    ["DCIM"] = true,
    ["Pictures"] = true,
    ["Music"] = true,
    ["Movies"] = true,
    ["Podcasts"] = true,
    ["Alarms"] = true,
    ["Ringtones"] = true,
    ["Notifications"] = true,
    ["System Volume Information"] = true,
    ["$RECYCLE.BIN"] = true,
}

return Constants
