--[[--
backup_archiver.lua
Archival engine supporting .zip, .tar.gz, and .tar archives.
Uses KOReader's ffi/archiver (libarchive) with an embedded pure Lua TAR fallback.
--]]

local Constants = require("backup_constants")

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs or not lfs then
    ok_lfs, lfs = pcall(require, "lfs")
end
if not ok_lfs or type(lfs) ~= "table" then
    lfs = nil
end

local ok_arch, Archiver = pcall(require, "ffi/archiver")
local ok_ds, DataStorage = pcall(require, "datastorage")
local ok_util, util = pcall(require, "util")
local ok_logger, logger = pcall(require, "logger")

local cached_libarchive = nil

local ArchiverMgr = {}

-- --------------------------------------------------------------------------
-- Pure Lua TAR Writer (USTAR standard)
-- Zero-dependency fallback if libarchive writer bindings are not available
-- --------------------------------------------------------------------------
local TarWriter = {}

function TarWriter:new()
    local o = { handle = nil, filepath = nil }
    setmetatable(o, { __index = self })
    return o
end

local function octal(val, len)
    return string.format("%0" .. (len - 1) .. "o\0", val or 0)
end

local function splitUstarPath(path)
    path = path:gsub("^/+", "")
    if #path <= 100 then
        return path, ""
    end
    local min_prefix_len = math.max(1, #path - 100)
    local max_prefix_len = math.min(155, #path - 1)
    for i = max_prefix_len, min_prefix_len, -1 do
        if path:sub(i + 1, i + 1) == "/" then
            local prefix = path:sub(1, i)
            local name = path:sub(i + 2)
            if #name <= 100 and #prefix <= 155 then
                return name, prefix
            end
        end
    end
    return path:sub(1, 100), ""
end

function TarWriter:open(filepath)
    self.filepath = filepath
    local f, err = io.open(filepath, "wb")
    if not f then return false, err end
    self.handle = f
    return true
end

function TarWriter:addFileFromMemory(entry_path, content, mtime)
    if not self.handle then return false, "Archive not open" end
    content = content or ""
    mtime = mtime or os.time()
    local size = #content

    -- 512-byte POSIX ustar header
    local header = string.rep("\0", 512)
    local function put(offset, str)
        header = header:sub(1, offset - 1) .. str .. header:sub(offset + #str)
    end

    local name, prefix = splitUstarPath(entry_path)
    put(1, name)                                     -- name (100)
    put(101, octal(420, 8))                          -- mode 0644 (8)
    put(109, octal(0, 8))                            -- uid (8)
    put(117, octal(0, 8))                            -- gid (8)
    put(125, octal(size, 12))                        -- size (12)
    put(137, octal(mtime, 12))                       -- mtime (12)
    put(157, "0")                                    -- typeflag: regular file (1)
    put(258, "ustar\0")                              -- magic (6)
    put(264, "00")                                   -- version (2)
    if prefix and prefix ~= "" then
        put(346, prefix)                             -- prefix (155)
    end

    -- Calculate checksum (bytes 149-156 treated as spaces)
    put(149, "        ")
    local chksum = 0
    for i = 1, 512 do
        chksum = chksum + string.byte(header, i)
    end
    put(149, string.format("%06o\0 ", chksum))

    self.handle:write(header)
    if size > 0 then
        self.handle:write(content)
        local pad = (512 - (size % 512)) % 512
        if pad > 0 then
            self.handle:write(string.rep("\0", pad))
        end
    end
    return true
end

function TarWriter:addFileFromDisk(entry_path, disk_path, mtime, on_chunk, is_canceled)
    if is_canceled and is_canceled() then return false, "canceled" end
    if not self.handle then return false, "Archive not open" end
    local f = io.open(disk_path, "rb")
    if not f then return false, "Cannot open " .. tostring(disk_path) end

    local size = f:seek("end") or 0
    f:seek("set", 0)

    if not mtime and lfs and lfs.attributes then
        local attr = lfs.attributes(disk_path)
        mtime = attr and attr.modification
    end
    mtime = mtime or os.time()

    -- 512-byte POSIX ustar header
    local header = string.rep("\0", 512)
    local function put(offset, str)
        header = header:sub(1, offset - 1) .. str .. header:sub(offset + #str)
    end

    local name, prefix = splitUstarPath(entry_path)
    put(1, name)                                     -- name (100)
    put(101, octal(420, 8))                          -- mode 0644 (8)
    put(109, octal(0, 8))                            -- uid (8)
    put(117, octal(0, 8))                            -- gid (8)
    put(125, octal(size, 12))                        -- size (12)
    put(137, octal(mtime, 12))                       -- mtime (12)
    put(157, "0")                                    -- typeflag: regular file (1)
    put(258, "ustar\0")                              -- magic (6)
    put(264, "00")                                   -- version (2)
    if prefix and prefix ~= "" then
        put(346, prefix)                             -- prefix (155)
    end

    -- Calculate checksum (bytes 149-156 treated as spaces)
    put(149, "        ")
    local chksum = 0
    for i = 1, 512 do
        chksum = chksum + string.byte(header, i)
    end
    put(149, string.format("%06o\0 ", chksum))

    self.handle:write(header)
    if size > 0 then
        local CHUNK_SIZE = 65536
        local bytes_read = 0
        while bytes_read < size do
            if is_canceled and is_canceled() then
                f:close()
                return false, "canceled"
            end
            local chunk = f:read(CHUNK_SIZE)
            if not chunk or #chunk == 0 then break end
            self.handle:write(chunk)
            bytes_read = bytes_read + #chunk
            if on_chunk then on_chunk(#chunk) end
        end
        local pad = (512 - (size % 512)) % 512
        if pad > 0 then
            self.handle:write(string.rep("\0", pad))
        end
    end
    f:close()
    return true
end

function TarWriter:close()
    if self.handle then
        -- Two 512-byte blocks of zeros denote EOF
        self.handle:write(string.rep("\0", 1024))
        self.handle:close()
        self.handle = nil
    end
end

-- --------------------------------------------------------------------------
-- Archiver Manager Core API
-- --------------------------------------------------------------------------

--- Checks if a filename/directory should be excluded from backups.
function ArchiverMgr.shouldExclude(name, full_path)
    if not name or name == "" then return true end
    if name == "." or name == ".." then return true end
    if name == ".git" or name == ".github" or name == ".DS_Store" or name == "Thumbs.db" or name == "__MACOSX" then return true end
    if name:match("^%._") then return true end
    if name:match("%.tmp$") or name:match("%.bak$") or name == "crash.log" then return true end
    if name == "cache" or name == "backup_staging" then return true end
    if name:match("^bookinfo_cache%.sqlite3") then return true end
    if name:match("%.log%.old$") or name:match("%.log$") then return true end
    return false
end

--- Recursively scans a directory and collects file entries.
-- @param base_dir string: root on disk
-- @param entry_prefix string: prefix in archive
-- @param is_plugins_dir boolean: if true, skips core KOReader plugins
-- @param is_settings_dir boolean: if true, skips statistics and vocabulary databases
-- @param allowed_items table: optional set of top-level item names to include
-- @return table: array of { disk_path = "...", archive_path = "..." }
function ArchiverMgr.scanDirectory(base_dir, entry_prefix, is_plugins_dir, is_settings_dir, allowed_items)
    local files = {}
    if not lfs or not lfs.attributes then return files end
    if lfs.attributes(base_dir, "mode") ~= "directory" then return files end

    local function recurse(curr_dir, rel_path)
        for item in lfs.dir(curr_dir) do
            if not ArchiverMgr.shouldExclude(item, curr_dir .. "/" .. item) then
                local full = curr_dir .. "/" .. item
                local rel = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                local mode = lfs.attributes(full, "mode")

                -- If allowed_items filter is provided, enforce it on top-level entries
                local item_allowed = true
                if rel_path == "" and allowed_items then
                    local matched = allowed_items[item]
                    if not matched then
                        local stem = item:gsub("%.ifo$", ""):gsub("%.idx$", ""):gsub("%.dict%.dz$", ""):gsub("%.dict$", ""):gsub("%.dz$", "")
                        if allowed_items[stem] or allowed_items[stem .. ".ifo"] then
                            matched = true
                        end
                    end
                    if not matched then
                        item_allowed = false
                    end
                end

                if item_allowed then
                    if mode == "directory" then
                        -- If scanning plugins directory, only include valid .koplugin directories, skip core KOReader plugins
                        local skip = false
                        if is_plugins_dir and rel_path == "" then
                            local clean_name = item:lower()
                            if Constants.CORE_KOREADER_PLUGINS[clean_name] or not item:match("%.koplugin$") then
                                skip = true
                            end
                        end
                        if not skip then
                            recurse(full, rel)
                        end
                    elseif mode == "file" then
                        local skip = false
                        if is_settings_dir and (item:match("%.sqlite3") or item:match("%.db") or item:match("%.sqlite")) then
                            skip = true
                        end
                        if not skip then
                            table.insert(files, {
                                disk_path = full,
                                archive_path = (entry_prefix ~= "") and (entry_prefix .. "/" .. rel) or rel,
                            })
                        end
                    end
                end
            end
        end
    end

    recurse(base_dir, "")
    return files
end

--- Scans and returns list of installed third-party user plugins.
-- @param data_dir string: KOReader data directory
-- @return table: sorted array of plugin directory names
function ArchiverMgr.getAvailablePlugins(data_dir)
    local list = {}
    local p_dir = (data_dir or ".") .. "/plugins"
    if not lfs or not lfs.attributes or lfs.attributes(p_dir, "mode") ~= "directory" then
        return list
    end
    for item in lfs.dir(p_dir) do
        if not ArchiverMgr.shouldExclude(item, p_dir .. "/" .. item) then
            local full = p_dir .. "/" .. item
            if lfs.attributes(full, "mode") == "directory" and item:match("%.koplugin$") then
                local clean_name = item:lower()
                if not Constants.CORE_KOREADER_PLUGINS[clean_name] then
                    table.insert(list, item)
                end
            end
        end
    end
    table.sort(list)
    return list
end

--- Turns a saved selection into the filter scanDirectory uses. An item is included
--- unless it was explicitly saved as false, so items installed after the selection
--- was saved are included by default.
-- @param saved table|nil: saved selection (name -> true/false), nil = nothing saved
-- @param available table: names of items currently installed
-- @return table|nil: name -> boolean for each available item, or nil when nothing was saved
function ArchiverMgr.resolveSelection(saved, available)
    if not saved then return nil end
    local sel = {}
    for _, name in ipairs(available or {}) do
        sel[name] = (saved[name] ~= false)
    end
    return sel
end

--- Scans and returns list of installed user patches.
-- @param data_dir string: KOReader data directory
-- @return table: sorted array of patch file names
function ArchiverMgr.getAvailablePatches(data_dir)
    local list = {}
    local pt_dir = (data_dir or ".") .. "/patches"
    if not lfs or not lfs.attributes or lfs.attributes(pt_dir, "mode") ~= "directory" then
        return list
    end
    for item in lfs.dir(pt_dir) do
        if not ArchiverMgr.shouldExclude(item, pt_dir .. "/" .. item) then
            table.insert(list, item)
        end
    end
    table.sort(list)
    return list
end

--- Scans and returns list of installed custom fonts.
-- @param data_dir string: KOReader data directory
-- @return table: sorted array of font file/folder names
function ArchiverMgr.getAvailableFonts(data_dir)
    local list = {}
    local f_dir = (data_dir or ".") .. "/fonts"
    if not lfs or not lfs.attributes or lfs.attributes(f_dir, "mode") ~= "directory" then
        return list
    end
    for item in lfs.dir(f_dir) do
        if not ArchiverMgr.shouldExclude(item, f_dir .. "/" .. item) then
            local full = f_dir .. "/" .. item
            local mode = lfs.attributes(full, "mode")
            local lower = item:lower()
            if mode == "directory" or lower:match("%.[ot]tf$") or lower:match("%.ttc$") or lower:match("%.woff2?$") then
                table.insert(list, item)
            end
        end
    end
    table.sort(list)
    return list
end

--- Scans and returns list of installed dictionaries and OCR datasets.
-- @param data_dir string: KOReader data directory
-- @return table: sorted array of dictionary/tessdata items
function ArchiverMgr.getAvailableDictionaries(data_dir)
    local list = {}
    local seen = {}
    local base = data_dir or "."

    local dict_dirs = {
        base .. "/data/dict",
        base .. "/dict",
        base .. "/data/dict_ext",
    }
    if _G.G_defaults and type(_G.G_defaults.readSetting) == "function" then
        local d = _G.G_defaults:readSetting("STARDICT_DATA_DIR")
        if d and d ~= "" then table.insert(dict_dirs, d) end
    end
    local env_dict = os.getenv("STARDICT_DATA_DIR")
    if env_dict and env_dict ~= "" then table.insert(dict_dirs, env_dict) end

    for _, dict_dir in ipairs(dict_dirs) do
        if lfs and lfs.attributes and lfs.attributes(dict_dir, "mode") == "directory" then
            for item in lfs.dir(dict_dir) do
                if not ArchiverMgr.shouldExclude(item, dict_dir .. "/" .. item) then
                    local full = dict_dir .. "/" .. item
                    local mode = lfs.attributes(full, "mode")
                    if mode == "directory" and not seen[item] then
                        seen[item] = true
                        table.insert(list, item)
                    elseif mode == "file" and item:match("%.ifo$") and not seen[item] then
                        seen[item] = true
                        table.insert(list, item)
                    end
                end
            end
        end
    end

    local tess_dirs = {
        base .. "/data/tessdata",
        base .. "/tessdata",
    }
    for _, tess_dir in ipairs(tess_dirs) do
        if lfs and lfs.attributes and lfs.attributes(tess_dir, "mode") == "directory" then
            for item in lfs.dir(tess_dir) do
                if not ArchiverMgr.shouldExclude(item, tess_dir .. "/" .. item) and not seen[item] then
                    seen[item] = true
                    table.insert(list, item)
                end
            end
        end
    end

    table.sort(list)
    return list
end

--- Normalizes a directory path: forward slashes, no trailing slash ("/" stays "/").
-- Returns exactly one value; string.gsub also returns a match count, which must
-- never leak into a table constructor or list.
local function normalizeDir(path)
    local norm = (path:gsub("\\", "/"))
    norm = (norm:gsub("/+$", ""))
    if norm == "" then norm = "/" end
    return norm
end
ArchiverMgr.normalizeDir = normalizeDir

--- Returns a dense copy of a directory list keeping only non-empty strings.
-- Repairs lists corrupted by earlier versions (e.g. a stray numeric 0 entry).
function ArchiverMgr.sanitizeDirList(list)
    if type(list) ~= "table" then return nil end
    local out = {}
    local max_idx = 0
    for k in pairs(list) do
        if type(k) == "number" and k > max_idx then max_idx = k end
    end
    for idx = 1, max_idx do
        local d = list[idx]
        if type(d) == "string" and d ~= "" then
            table.insert(out, d)
        end
    end
    return out
end

--- Resolves the list of effective books/library directories.
-- Priority: custom_dirs -> custom_books_dirs/custom_books_dir in settings -> home_dir in G_reader_settings -> Device.home_dir -> data_dir -> "."
-- Validates that directories exist, deduplicates identical paths, and prunes sub-paths of already included roots.
-- @param custom_dirs string|table: optional custom directory or array of directories
-- @return table: array of valid, normalized directory paths (at least 1 entry)
function ArchiverMgr.getEffectiveBooksDirs(custom_dirs)
    local raw_candidates = {}

    if type(custom_dirs) == "string" and custom_dirs ~= "" then
        table.insert(raw_candidates, custom_dirs)
    elseif type(custom_dirs) == "table" and #custom_dirs > 0 then
        for _, d in ipairs(custom_dirs) do
            if type(d) == "string" and d ~= "" then
                table.insert(raw_candidates, d)
            end
        end
    else
        -- Check G_reader_settings
        if _G.G_reader_settings and type(_G.G_reader_settings.readSetting) == "function" then
            local plugin_settings = _G.G_reader_settings:readSetting("backup_settings")
            if type(plugin_settings) == "table" then
                if type(plugin_settings.custom_books_dirs) == "table" and #plugin_settings.custom_books_dirs > 0 then
                    for _, d in ipairs(plugin_settings.custom_books_dirs) do
                        if type(d) == "string" and d ~= "" then
                            table.insert(raw_candidates, d)
                        end
                    end
                elseif plugin_settings.custom_books_dir and plugin_settings.custom_books_dir ~= "" then
                    table.insert(raw_candidates, plugin_settings.custom_books_dir)
                end
            end
        end

        -- Check settings/backup.lua if raw_candidates still empty
        if #raw_candidates == 0 and ok_ds and DataStorage and type(DataStorage.getDataDir) == "function" then
            local bfile = DataStorage:getDataDir() .. "/settings/backup.lua"
            if lfs and lfs.attributes and lfs.attributes(bfile, "mode") == "file" then
                local ok, bdata = pcall(dofile, bfile)
                if ok and type(bdata) == "table" then
                    if type(bdata.custom_books_dirs) == "table" and #bdata.custom_books_dirs > 0 then
                        for _, d in ipairs(bdata.custom_books_dirs) do
                            if type(d) == "string" and d ~= "" then
                                table.insert(raw_candidates, d)
                            end
                        end
                    elseif bdata.custom_books_dir and bdata.custom_books_dir ~= "" then
                        table.insert(raw_candidates, bdata.custom_books_dir)
                    end
                end
            end
        end
    end

    -- Filter existing directories and normalize
    local valid_dirs = {}
    local seen = {}
    for _, path in ipairs(raw_candidates) do
        local norm = normalizeDir(path)
        if not seen[norm] then
            if lfs and lfs.attributes and lfs.attributes(norm, "mode") == "directory" then
                seen[norm] = true
                table.insert(valid_dirs, norm)
            end
        end
    end

    -- Prune nested folders (e.g. skip /books/papers if /books is already present)
    local pruned_dirs = {}
    for i, dir in ipairs(valid_dirs) do
        local is_nested = false
        for j, other in ipairs(valid_dirs) do
            if i ~= j then
                local prefix = (other == "/") and "/" or (other .. "/")
                if dir:sub(1, #prefix) == prefix then
                    -- dir is a subfolder of other
                    is_nested = true
                    break
                end
            end
        end
        if not is_nested then
            table.insert(pruned_dirs, dir)
        end
    end

    if #pruned_dirs > 0 then
        return pruned_dirs
    end

    -- Fallback to default single folder
    if _G.G_reader_settings and type(_G.G_reader_settings.readSetting) == "function" then
        local home_dir = _G.G_reader_settings:readSetting("home_dir")
        if home_dir and home_dir ~= "" and lfs and lfs.attributes and lfs.attributes(home_dir, "mode") == "directory" then
            return { normalizeDir(home_dir) }
        end
    end
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and Device.home_dir and Device.home_dir ~= "" then
        if lfs and lfs.attributes and lfs.attributes(Device.home_dir, "mode") == "directory" then
            return { normalizeDir(Device.home_dir) }
        end
    end
    if ok_ds and DataStorage and type(DataStorage.getDataDir) == "function" then
        return { normalizeDir(DataStorage:getDataDir()) }
    end
    return { "." }
end

--- Resolves the effective primary books/library directory.
-- Priority: custom_dir -> custom_books_dirs[1] / custom_books_dir in settings -> home_dir in G_reader_settings -> Device.home_dir -> data_dir -> "."
function ArchiverMgr.getEffectiveBooksDir(custom_dir)
    local dirs = ArchiverMgr.getEffectiveBooksDirs(custom_dir)
    return dirs[1] or "."
end

--- Recursively scans a books directory for *.sdr sidecar directories.
-- Skips system, hidden, cache, and OS media directories.
-- @param books_dir string: root library directory
-- @param seen_paths table: map of disk_path -> true for deduplication
-- @param exclude_dir string: optional directory to exclude (e.g. data_dir)
-- @param archive_prefix string: optional prefix for archive paths (defaults to Constants.ARCHIVE_SIDECARS_PREFIX)
-- @return table: array of { disk_path = "...", archive_path = "..." }
function ArchiverMgr.scanSdrDirectories(books_dir, seen_paths, exclude_dir, archive_prefix)
    local files = {}
    seen_paths = seen_paths or {}
    archive_prefix = archive_prefix or Constants.ARCHIVE_SIDECARS_PREFIX
    if not books_dir or books_dir == "" then return files end
    if not lfs or not lfs.attributes or lfs.attributes(books_dir, "mode") ~= "directory" then return files end

    local norm_books_dir = books_dir:gsub("[/\\]+$", "")
    local norm_exclude_dir = exclude_dir and exclude_dir:gsub("[/\\]+$", "")

    local function recurse(curr_dir, rel_path)
        if norm_exclude_dir and curr_dir == norm_exclude_dir then
            return
        end
        for item in lfs.dir(curr_dir) do
            if item ~= "." and item ~= ".." then
                local full = curr_dir .. "/" .. item
                local mode = lfs.attributes(full, "mode")
                if mode == "directory" then
                    if item:match("%.sdr$") then
                        -- Found a sidecar directory! Collect files inside it
                        local rel_sdr = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                        for sdr_item in lfs.dir(full) do
                            if sdr_item ~= "." and sdr_item ~= ".." and not ArchiverMgr.shouldExclude(sdr_item, full .. "/" .. sdr_item) then
                                local sdr_file = full .. "/" .. sdr_item
                                if lfs.attributes(sdr_file, "mode") == "file" and not seen_paths[sdr_file] then
                                    seen_paths[sdr_file] = true
                                    table.insert(files, {
                                        disk_path = sdr_file,
                                        archive_path = archive_prefix .. "/" .. rel_sdr .. "/" .. sdr_item,
                                    })
                                end
                            end
                        end
                        -- Do NOT recurse deeper into .sdr directory
                    elseif not (Constants.EXCLUDED_SCAN_DIRS and Constants.EXCLUDED_SCAN_DIRS[item]) and not ArchiverMgr.shouldExclude(item, full) then
                        local next_rel = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                        recurse(full, next_rel)
                    end
                end
            end
        end
    end

    recurse(norm_books_dir, "")
    return files
end

--- Collects .sdr sidecar folders referenced in history.lua or ReadHistory in memory.
-- Ensures that opened books located outside books_dir (e.g. secondary storage) are also captured.
-- @param data_dir string: KOReader data directory
-- @param books_dirs string|table: primary books directory or array of books directories
-- @param seen_paths table: map of disk_path -> true for deduplication
-- @return table: array of { disk_path = "...", archive_path = "..." }
function ArchiverMgr.collectHistorySidecars(data_dir, books_dirs, seen_paths)
    local files = {}
    seen_paths = seen_paths or {}
    local book_files = {}

    -- Normalize books_dirs to table
    local bdirs = {}
    if type(books_dirs) == "table" then
        for _, d in ipairs(books_dirs) do
            if type(d) == "string" and d ~= "" then
                table.insert(bdirs, (d:gsub("[/\\]+$", "")))
            end
        end
    elseif type(books_dirs) == "string" and books_dirs ~= "" then
        table.insert(bdirs, (books_dirs:gsub("[/\\]+$", "")))
    end

    -- Check runtime ReadHistory if loaded
    if package.loaded["readhistory"] and type(package.loaded["readhistory"].hist) == "table" then
        for _, entry in ipairs(package.loaded["readhistory"].hist) do
            if entry and entry.file and entry.file ~= "" then
                table.insert(book_files, entry.file)
            end
        end
    end

    -- Also inspect data_dir .. "/history.lua" on disk
    if #book_files == 0 and data_dir then
        local hist_path = data_dir .. "/history.lua"
        if lfs and lfs.attributes and lfs.attributes(hist_path, "mode") == "file" then
            local ok, hist_data = pcall(dofile, hist_path)
            if ok and type(hist_data) == "table" then
                for _, entry in ipairs(hist_data) do
                    if entry and entry.file and entry.file ~= "" then
                        table.insert(book_files, entry.file)
                    end
                end
            end
        end
    end

    for _, doc_path in ipairs(book_files) do
        local doc_base = doc_path:match("^(.*)%.[^./\\]+$") or doc_path
        local sdr_dir = doc_base .. ".sdr"
        if lfs and lfs.attributes and lfs.attributes(sdr_dir, "mode") == "directory" then
            for sdr_item in lfs.dir(sdr_dir) do
                if sdr_item ~= "." and sdr_item ~= ".." and not ArchiverMgr.shouldExclude(sdr_item, sdr_dir .. "/" .. sdr_item) then
                    local sdr_file = sdr_dir .. "/" .. sdr_item
                    if lfs.attributes(sdr_file, "mode") == "file" and not seen_paths[sdr_file] then
                        seen_paths[sdr_file] = true
                        local archive_path = nil

                        for idx, norm_books_dir in ipairs(bdirs) do
                            if sdr_file:sub(1, #norm_books_dir) == norm_books_dir and
                               (sdr_file:sub(#norm_books_dir + 1, #norm_books_dir + 1) == "/" or
                                sdr_file:sub(#norm_books_dir + 1, #norm_books_dir + 1) == "\\") then
                                local rel = sdr_file:sub(#norm_books_dir + 1):gsub("^[/\\]+", "")
                                if idx == 1 then
                                    archive_path = Constants.ARCHIVE_SIDECARS_PREFIX .. "/" .. rel
                                else
                                    archive_path = Constants.ARCHIVE_SIDECARS_ROOTS_PREFIX .. "/" .. idx .. "/" .. rel
                                end
                                break
                            end
                        end

                        if not archive_path then
                            local clean_abs = sdr_file:gsub("^[/\\]+", ""):gsub("^[A-Za-z]:[/\\]", "")
                            archive_path = Constants.ARCHIVE_SIDECARS_ABS_PREFIX .. "/" .. clean_abs
                        end

                        table.insert(files, {
                            disk_path = sdr_file,
                            archive_path = archive_path,
                        })
                    end
                end
            end
        end
    end

    return files
end

--- Checks if a file path is a supported book file based on extension.
-- @param path string: file path or name
-- @return boolean
function ArchiverMgr.isBookFile(path)
    if not path or path == "" then return false end
    local ext = path:match("%.([^./\\]+)$")
    if not ext then return false end
    return Constants.BOOK_EXTENSIONS[ext:lower()] == true
end

--- Checks if a file path is an already compressed book format (e.g. .epub, .pdf, .cbz)
-- @param path string: file path or name
-- @return boolean
function ArchiverMgr.isPrecompressedBook(path)
    if not path or path == "" then return false end
    local ext = path:match("%.([^./\\]+)$")
    if not ext then return false end
    return Constants.PRECOMPRESSED_BOOK_EXTENSIONS[ext:lower()] == true
end

--- Checks if a book has been marked complete or abandoned in its .sdr sidecar.
-- Parses metadata.*.lua safely without executing arbitrary code.
-- @param sdr_path string: path to book's .sdr directory
-- @return boolean: true if complete or abandoned, false otherwise
function ArchiverMgr.isBookFinishedOrAbandoned(sdr_path)
    if not lfs or not lfs.attributes or lfs.attributes(sdr_path, "mode") ~= "directory" then
        return false
    end
    for item in lfs.dir(sdr_path) do
        if item:match("^metadata%..*%.lua$") then
            local meta_path = sdr_path .. "/" .. item
            local f = io.open(meta_path, "r")
            if f then
                local content = f:read(8192)
                f:close()
                if content then
                    local status = content:match('["\']status["\']%s*%]?%s*=%s*["\']([^"\']+)["\']')
                        or content:match('status%s*=%s*["\']([^"\']+)["\']')
                    if status then
                        status = status:lower()
                        if status == "complete" or status == "abandoned" then
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

--- Recursively scans a books directory for book files (.epub, .pdf, etc.).
-- @param books_dir string: root library directory
-- @param seen_paths table: map of disk_path -> true for deduplication
-- @param exclude_dir string: optional directory to exclude (e.g. data_dir)
-- @param archive_prefix string: prefix for archive paths (defaults to Constants.ARCHIVE_BOOKS_PREFIX)
-- @param selected_folders table: optional set of allowed subfolder paths (for "folders" mode)
-- @return table: array of { disk_path = "...", archive_path = "..." }
function ArchiverMgr.scanBooksDirectory(books_dir, seen_paths, exclude_dir, archive_prefix, selected_folders)
    local files = {}
    seen_paths = seen_paths or {}
    archive_prefix = archive_prefix or Constants.ARCHIVE_BOOKS_PREFIX
    if not books_dir or books_dir == "" then return files end
    if not lfs or not lfs.attributes or lfs.attributes(books_dir, "mode") ~= "directory" then return files end

    local norm_books_dir = books_dir:gsub("[/\\]+$", "")
    local norm_exclude_dir = exclude_dir and exclude_dir:gsub("[/\\]+$", "")

    -- The folder picker saves full paths; paths relative to books_dir are accepted too.
    local function normalizeKey(path)
        local p = path:gsub("\\", "/")
        if p ~= "/" then p = p:gsub("/+$", "") end
        return p
    end

    local selected = nil
    if selected_folders then
        selected = {}
        for path, enabled in pairs(selected_folders) do
            if enabled and type(path) == "string" then
                selected[normalizeKey(path)] = true
            end
        end
    end

    local root = normalizeKey(norm_books_dir)

    local function parentOf(path)
        if path == "/" then return nil end
        local parent = path:match("^(.*)/[^/]*$")
        if parent == "" then return "/" end
        return parent
    end

    -- Selecting a folder above the library root selects the whole library.
    local whole_library = false
    if selected then
        local p = parentOf(root)
        while p do
            if selected[p] then
                whole_library = true
                break
            end
            p = parentOf(p)
        end
    end

    -- A selected subfolder includes everything under it. Selecting the library
    -- root itself includes only the books directly inside it.
    local function isFolderAllowed(rel_path)
        if not selected or whole_library then return true end
        if rel_path == "" then
            return selected[root] or selected[""] or selected["."] or false
        end
        local p = rel_path:gsub("\\", "/")
        while p and p ~= "/" do
            if selected[p] or selected[root .. "/" .. p] then return true end
            p = parentOf(p)
        end
        return false
    end

    local function recurse(curr_dir, rel_path)
        if norm_exclude_dir and curr_dir == norm_exclude_dir then
            return
        end
        for item in lfs.dir(curr_dir) do
            if item ~= "." and item ~= ".." then
                local full = curr_dir .. "/" .. item
                local mode = lfs.attributes(full, "mode")
                if mode == "directory" then
                    if not item:match("%.sdr$") and not (Constants.EXCLUDED_SCAN_DIRS and Constants.EXCLUDED_SCAN_DIRS[item]) and not ArchiverMgr.shouldExclude(item, full) then
                        local next_rel = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                        recurse(full, next_rel)
                    end
                elseif mode == "file" then
                    if ArchiverMgr.isBookFile(item) and not seen_paths[full] then
                        if isFolderAllowed(rel_path) then
                            seen_paths[full] = true
                            local rel_file = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                            table.insert(files, {
                                disk_path = full,
                                archive_path = archive_prefix .. "/" .. rel_file,
                            })
                        end
                    end
                end
            end
        end
    end

    recurse(norm_books_dir, "")
    return files
end

--- Collects book files that are currently in progress (reading started, not complete or abandoned).
-- Inspects .sdr directories in books_dirs and reading history.
-- @param data_dir string: KOReader data directory
-- @param books_dirs string|table: array or single path of books directories
-- @param seen_paths table: map of disk_path -> true for deduplication
-- @param exclude_dir string: optional directory to exclude
-- @return table: array of { disk_path = "...", archive_path = "..." }
function ArchiverMgr.scanInProgressBooks(data_dir, books_dirs, seen_paths, exclude_dir)
    local files = {}
    seen_paths = seen_paths or {}
    local bdirs = {}
    if type(books_dirs) == "table" then
        for _, d in ipairs(books_dirs) do
            if type(d) == "string" and d ~= "" then
                table.insert(bdirs, (d:gsub("[/\\]+$", "")))
            end
        end
    elseif type(books_dirs) == "string" and books_dirs ~= "" then
        table.insert(bdirs, (books_dirs:gsub("[/\\]+$", "")))
    end

    local candidate_books = {}

    -- 1. Scan books_dirs for .sdr directories and check if not complete/abandoned
    for _, bdir in ipairs(bdirs) do
        if lfs and lfs.attributes and lfs.attributes(bdir, "mode") == "directory" then
            local function scanSdrs(curr_dir, rel_path)
                if exclude_dir and curr_dir == exclude_dir:gsub("[/\\]+$", "") then return end
                for item in lfs.dir(curr_dir) do
                    if item ~= "." and item ~= ".." then
                        local full = curr_dir .. "/" .. item
                        local mode = lfs.attributes(full, "mode")
                        if mode == "directory" then
                            if item:match("%.sdr$") then
                                if not ArchiverMgr.isBookFinishedOrAbandoned(full) then
                                    local stem = full:gsub("%.sdr$", "")
                                    local book_file = nil
                                    if lfs.attributes(stem, "mode") == "file" and ArchiverMgr.isBookFile(stem) then
                                        book_file = stem
                                    else
                                        for ext, _ in pairs(Constants.BOOK_EXTENSIONS) do
                                            local candidate = stem .. "." .. ext
                                            if lfs.attributes(candidate, "mode") == "file" then
                                                book_file = candidate
                                                break
                                            end
                                        end
                                    end
                                    if book_file and not seen_paths[book_file] then
                                        table.insert(candidate_books, book_file)
                                    end
                                end
                            elseif not (Constants.EXCLUDED_SCAN_DIRS and Constants.EXCLUDED_SCAN_DIRS[item]) and not ArchiverMgr.shouldExclude(item, full) then
                                local next_rel = (rel_path ~= "") and (rel_path .. "/" .. item) or item
                                scanSdrs(full, next_rel)
                            end
                        end
                    end
                end
            end
            scanSdrs(bdir, "")
        end
    end

    -- 2. Inspect history for recently read books
    local hist_books = {}
    if package.loaded["readhistory"] and type(package.loaded["readhistory"].hist) == "table" then
        for _, entry in ipairs(package.loaded["readhistory"].hist) do
            if entry and entry.file and entry.file ~= "" then
                table.insert(hist_books, entry.file)
            end
        end
    end
    if #hist_books == 0 and data_dir then
        local hist_path = data_dir .. "/history.lua"
        if lfs and lfs.attributes and lfs.attributes(hist_path, "mode") == "file" then
            local ok, hist_data = pcall(dofile, hist_path)
            if ok and type(hist_data) == "table" then
                for _, entry in ipairs(hist_data) do
                    if entry and entry.file and entry.file ~= "" then
                        table.insert(hist_books, entry.file)
                    end
                end
            end
        end
    end

    for _, doc_path in ipairs(hist_books) do
        if lfs and lfs.attributes and lfs.attributes(doc_path, "mode") == "file" and ArchiverMgr.isBookFile(doc_path) then
            local doc_base = doc_path:match("^(.*)%.[^./\\]+$") or doc_path
            local sdr_dir = doc_base .. ".sdr"
            if not ArchiverMgr.isBookFinishedOrAbandoned(sdr_dir) then
                if not seen_paths[doc_path] then
                    table.insert(candidate_books, doc_path)
                end
            end
        end
    end

    -- Map candidate books to archive paths
    for _, book_path in ipairs(candidate_books) do
        if not seen_paths[book_path] then
            seen_paths[book_path] = true
            local archive_path = nil
            for idx, norm_books_dir in ipairs(bdirs) do
                if book_path:sub(1, #norm_books_dir) == norm_books_dir and
                   (book_path:sub(#norm_books_dir + 1, #norm_books_dir + 1) == "/" or
                    book_path:sub(#norm_books_dir + 1, #norm_books_dir + 1) == "\\") then
                    local rel = book_path:sub(#norm_books_dir + 1):gsub("^[/\\]+", "")
                    if idx == 1 then
                        archive_path = Constants.ARCHIVE_BOOKS_PREFIX .. "/" .. rel
                    else
                        archive_path = Constants.ARCHIVE_BOOKS_ROOTS_PREFIX .. "/" .. idx .. "/" .. rel
                    end
                    break
                end
            end
            if not archive_path then
                local clean_abs = book_path:gsub("^[/\\]+", ""):gsub("^[A-Za-z]:[/\\]", "")
                archive_path = Constants.ARCHIVE_BOOKS_ABS_PREFIX .. "/" .. clean_abs
            end
            table.insert(files, {
                disk_path = book_path,
                archive_path = archive_path,
            })
        end
    end

    return files
end

--- Computes a summary of book files to be backed up based on the selected mode.
-- @param data_dir string: KOReader data directory
-- @param books_dirs string|table: array or single path of books directories
-- @param exclude_dir string: optional directory to exclude
-- @param options table: { book_mode = "in_progress"|"all"|"folders", selected_folders = table }
-- @return table: { count = number, total_size = number, mode = string, files = table }
function ArchiverMgr.getBooksSummary(data_dir, books_dirs, exclude_dir, options)
    options = options or {}
    local mode = options.book_mode or Constants.BOOK_BACKUP_MODES.IN_PROGRESS
    local bdirs = books_dirs or ArchiverMgr.getEffectiveBooksDirs()
    if type(bdirs) == "string" then bdirs = { bdirs } end

    local seen = {}
    local files = {}
    if mode == Constants.BOOK_BACKUP_MODES.IN_PROGRESS then
        files = ArchiverMgr.scanInProgressBooks(data_dir, bdirs, seen, exclude_dir)
    elseif mode == Constants.BOOK_BACKUP_MODES.ALL then
        for idx, bdir in ipairs(bdirs) do
            local prefix = (idx == 1) and Constants.ARCHIVE_BOOKS_PREFIX or (Constants.ARCHIVE_BOOKS_ROOTS_PREFIX .. "/" .. idx)
            local b_files = ArchiverMgr.scanBooksDirectory(bdir, seen, exclude_dir, prefix)
            for _, f in ipairs(b_files) do table.insert(files, f) end
        end
    elseif mode == Constants.BOOK_BACKUP_MODES.FOLDERS then
        for idx, bdir in ipairs(bdirs) do
            local prefix = (idx == 1) and Constants.ARCHIVE_BOOKS_PREFIX or (Constants.ARCHIVE_BOOKS_ROOTS_PREFIX .. "/" .. idx)
            local b_files = ArchiverMgr.scanBooksDirectory(bdir, seen, exclude_dir, prefix, options.selected_folders)
            for _, f in ipairs(b_files) do table.insert(files, f) end
        end
    end

    local total_size = 0
    for _, f in ipairs(files) do
        if lfs and lfs.attributes then
            local attr = lfs.attributes(f.disk_path)
            if attr and attr.size then
                total_size = total_size + attr.size
            end
        end
    end

    return {
        count = #files,
        total_size = total_size,
        mode = mode,
        files = files,
    }
end

--- Creates an archive writer.
-- Prefers native libarchive Writer, falls back to TarWriter for .tar.
function ArchiverMgr.createWriter(filepath, format)
    format = format or filepath:match("[.](tar[.][^.]+)$") or filepath:match("[.]([^.]+)$") or "zip"
    if format == "tgz" then format = "tar.gz" end

    if not ok_arch or not Archiver then
        ok_arch, Archiver = pcall(require, "ffi/archiver")
    end

    -- Try native libarchive writer first
    if ok_arch and Archiver and Archiver.Writer then
        if not cached_libarchive then
            local candidate_fns = { Archiver.Writer.open, Archiver.Writer.addFileFromMemory, Archiver.Reader and Archiver.Reader.open }
            if debug and debug.getupvalue then
                for _, fn in ipairs(candidate_fns) do
                    if type(fn) == "function" then
                        local i = 1
                        while true do
                            local name, val = debug.getupvalue(fn, i)
                            if not name then break end
                            if name == "libarchive" and (type(val) == "userdata" or type(val) == "table") then
                                cached_libarchive = val
                                break
                            end
                            i = i + 1
                        end
                    end
                    if cached_libarchive then break end
                end
            end
            if not cached_libarchive and Archiver.libarchive then
                cached_libarchive = Archiver.libarchive
            end
            if not cached_libarchive then
                pcall(function()
                    local ffi = require("ffi")
                    cached_libarchive = ffi.loadlib("archive", "13")
                end)
            end
        end

        -- In libarchive, zip compression must be set before archive_write_open_filename
        if (format == "zip" or format:match("zip$") or filepath:match("%.zip$")) and not Archiver.Writer._zip_deflate_patched then
            Archiver.Writer._zip_deflate_patched = true
            local orig_open = Archiver.Writer.open
            local upvalues = {}
            if type(orig_open) == "function" and debug and debug.getupvalue then
                local i = 1
                while true do
                    local name, val = debug.getupvalue(orig_open, i)
                    if not name then break end
                    upvalues[name] = val
                    i = i + 1
                end
            end

            local libarchive = cached_libarchive or upvalues.libarchive
            if libarchive then
                cached_libarchive = libarchive
                Archiver.Writer.open = function(self, fp, fmt)
                    if not fmt then
                        fmt = fp:match("[.](tar[.][^.]+)$") or fp:match("[.]([^.]+)$")
                    end
                    local is_zip = (fmt == "zip" or (fmt and fmt:match("zip$")) or (fp and fp:match("%.zip$")))
                    if not is_zip then
                        return orig_open(self, fp, fmt)
                    end

                    local ok_ffi, ffi_mod = pcall(require, "ffi")
                    local ffi = upvalues.ffi or (ok_ffi and ffi_mod)
                    self.err = nil
                    if ffi and ffi.gc then
                        self.archive = ffi.gc(libarchive.archive_write_new(), libarchive.archive_free)
                    else
                        self.archive = libarchive.archive_write_new()
                    end
                    if libarchive.archive_write_set_format_by_name(self.archive, "zip") ~= libarchive.ARCHIVE_OK then
                        self.err = upvalues.archive_error_string and upvalues.archive_error_string(self.archive) or "failed to set zip format"
                        self.archive = nil
                        return
                    end
                    if libarchive.archive_write_zip_set_compression_deflate then
                        pcall(libarchive.archive_write_zip_set_compression_deflate, self.archive)
                    end
                    if libarchive.archive_write_open_filename(self.archive, fp) ~= libarchive.ARCHIVE_OK then
                        self.err = upvalues.archive_error_string and upvalues.archive_error_string(self.archive) or "failed to open archive file"
                        self.archive = nil
                        return
                    end
                    self.filepath = fp
                    return true
                end
            end
        end

        local writer = Archiver.Writer:new()
        local ok, err = writer:open(filepath, format)
        if ok then
            if (format == "zip" or format:match("%.zip$") or filepath:match("%.zip$")) and type(writer.setZipCompression) == "function" then
                pcall(writer.setZipCompression, writer, "deflate")
            end
            return {
                native = true,
                writer = writer,
                addMemory = function(self, entry_path, content, mtime)
                    -- KOReader's Writer:addFileFromMemory passes the Lua number 0644, which is
                    -- decimal 644 (octal 1204), so extracted files came out as --w----r--.
                    -- Write the entry ourselves with the intended 0644 (decimal 420).
                    local libarchive = cached_libarchive or (self.writer and self.writer.libarchive)
                    if libarchive and self.writer and self.writer.archive and libarchive.archive_entry_new then
                        content = content or ""
                        local entry = libarchive.archive_entry_new()
                        libarchive.archive_entry_set_pathname(entry, entry_path)
                        libarchive.archive_entry_set_size(entry, #content)
                        if libarchive.archive_entry_set_filetype then
                            pcall(libarchive.archive_entry_set_filetype, entry, libarchive.AE_IFREG or 32768)
                        end
                        libarchive.archive_entry_set_mtime(entry, mtime or os.time(), 0)
                        libarchive.archive_entry_set_perm(entry, 420) -- 0644
                        libarchive.archive_write_header(self.writer.archive, entry)
                        local written = #content > 0 and libarchive.archive_write_data(self.writer.archive, content, #content) or 0
                        libarchive.archive_entry_free(entry)
                        if written ~= #content then
                            return false, "failed writing " .. tostring(entry_path) .. " to archive"
                        end
                        return true
                    end
                    return self.writer:addFileFromMemory(entry_path, content, mtime)
                end,
                addDisk = function(self, entry_path, disk_path, mtime, on_chunk, is_canceled)
                    if is_canceled and is_canceled() then return false, "canceled" end
                    local f = io.open(disk_path, "rb")
                    if not f then return false, "Cannot read file " .. tostring(disk_path) end
                    local size = f:seek("end") or 0
                    f:seek("set", 0)

                    if not mtime and lfs and lfs.attributes then
                        local attr = lfs.attributes(disk_path)
                        mtime = attr and attr.modification
                    end
                    mtime = mtime or os.time()

                    local is_precomp = ArchiverMgr.isPrecompressedBook(disk_path)
                    if type(self.writer.setZipCompression) == "function" then
                        pcall(self.writer.setZipCompression, self.writer, is_precomp and "store" or "deflate")
                    end

                    local libarchive = cached_libarchive or (self.writer and self.writer.libarchive)
                    if libarchive and self.writer and self.writer.archive then
                        if libarchive.archive_write_zip_set_compression_store and libarchive.archive_write_zip_set_compression_deflate then
                            if is_precomp then
                                pcall(libarchive.archive_write_zip_set_compression_store, self.writer.archive)
                            else
                                pcall(libarchive.archive_write_zip_set_compression_deflate, self.writer.archive)
                            end
                        end

                        local entry = libarchive.archive_entry_new()
                        libarchive.archive_entry_set_pathname(entry, entry_path)
                        libarchive.archive_entry_set_size(entry, size)
                        if libarchive.archive_entry_set_filetype then
                            pcall(libarchive.archive_entry_set_filetype, entry, libarchive.AE_IFREG or 32768)
                        end
                        libarchive.archive_entry_set_mtime(entry, mtime, 0)
                        libarchive.archive_entry_set_perm(entry, 420) -- 0644
                        libarchive.archive_write_header(self.writer.archive, entry)

                        local CHUNK_SIZE = 65536
                        local bytes_read = 0
                        local write_err = nil
                        while bytes_read < size do
                            if is_canceled and is_canceled() then
                                libarchive.archive_entry_free(entry)
                                f:close()
                                return false, "canceled"
                            end
                            local chunk = f:read(CHUNK_SIZE)
                            if not chunk or #chunk == 0 then break end
                            local written = libarchive.archive_write_data(self.writer.archive, chunk, #chunk)
                            if written ~= #chunk then
                                write_err = "failed writing chunk to archive"
                                break
                            end
                            bytes_read = bytes_read + #chunk
                            if on_chunk then on_chunk(#chunk) end
                        end
                        libarchive.archive_entry_free(entry)
                        f:close()
                        if write_err then return false, write_err end
                        return true
                    else
                        local content = f:read("*all")
                        f:close()
                        if is_canceled and is_canceled() then return false, "canceled" end
                        local ok_mem = self.writer:addFileFromMemory(entry_path, content, mtime)
                        if ok_mem and on_chunk then on_chunk(#content) end
                        return ok_mem
                    end
                end,
                close = function(self)
                    return self.writer:close()
                end,
            }
        end
    end

    -- Fallback to pure Lua TAR writer
    local tar_filepath = filepath
    if not filepath:match("%.tar$") then
        tar_filepath = filepath:gsub("%.[^.]+$", "") .. ".tar"
    end
    local fallback = TarWriter:new()
    local ok, err = fallback:open(tar_filepath)
    if not ok then return nil, err end

    return {
        native = false,
        fallback_tar_path = tar_filepath,
        writer = fallback,
        addMemory = function(self, entry_path, content, mtime)
            return self.writer:addFileFromMemory(entry_path, content, mtime)
        end,
        addDisk = function(self, entry_path, disk_path, mtime, on_chunk, is_canceled)
            return self.writer:addFileFromDisk(entry_path, disk_path, mtime, on_chunk, is_canceled)
        end,
        close = function(self)
            return self.writer:close()
        end,
    }
end

--- Loads KOReader's SQLite binding. KOReader ships it as "lua-ljsqlite3/init"
-- (that is what its statistics and vocabulary plugins require); there is no
-- top-level "ljsqlite3" module, so that name is only a fallback.
-- @return table|nil SQ3
function ArchiverMgr.loadSqlite()
    for _, name in ipairs({ "lua-ljsqlite3/init", "ljsqlite3" }) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" and type(mod.open) == "function" then
            return mod
        end
    end
    return nil
end

--- Writes a self-contained, transactionally consistent copy of a live SQLite
-- database to dest_path using VACUUM INTO. The copy has no -wal/-shm companions,
-- so it can't be paired with a write-ahead log from a different moment.
-- @return boolean ok, string|nil err
function ArchiverMgr.snapshotSqliteDatabase(src_path, dest_path)
    if not lfs or not lfs.attributes or lfs.attributes(src_path, "mode") ~= "file" then
        return false, "Source database not found"
    end
    local SQ3 = ArchiverMgr.loadSqlite()
    if not SQ3 then
        return false, "SQLite library unavailable"
    end
    os.remove(dest_path)
    local ok_open, db = pcall(SQ3.open, src_path)
    if not ok_open or not db then
        return false, "Cannot open database: " .. tostring(db)
    end
    local escaped = dest_path:gsub("'", "''")
    local ok_vac, vac_err = pcall(function() db:exec("VACUUM INTO '" .. escaped .. "';") end)
    pcall(function() db:close() end)
    if not ok_vac then
        os.remove(dest_path)
        return false, "VACUUM INTO failed: " .. tostring(vac_err)
    end
    local f = io.open(dest_path, "rb")
    local header = f and f:read(16)
    if f then f:close() end
    if header ~= "SQLite format 3\0" then
        os.remove(dest_path)
        return false, "Snapshot is not a valid SQLite database"
    end
    return true
end

local function removeTree(dir_path)
    if not lfs or not lfs.attributes or lfs.attributes(dir_path, "mode") ~= "directory" then return end
    for item in lfs.dir(dir_path) do
        if item ~= "." and item ~= ".." then
            local full = dir_path .. "/" .. item
            if lfs.attributes(full, "mode") == "directory" then
                removeTree(full)
            else
                os.remove(full)
            end
        end
    end
    if lfs.rmdir then lfs.rmdir(dir_path) else os.remove(dir_path) end
end
ArchiverMgr.removeTree = removeTree

--- Creates a complete backup archive according to component selection.
-- @param options table:
--   - archive_path string (required)
--   - format string ("zip" or "tar.gz", optional)
--   - components table (map of component_name -> boolean)
--   - backup_name string
--   - data_dir string (optional)
--   - on_progress function(current, file_path) (optional)
-- @return boolean, table or string: (true, { archive_path = path, file_count = count, size = bytes }) or (false, error_msg)
function ArchiverMgr.createBackup(options)
    options = options or {}
    local archive_path = options.archive_path
    if not archive_path then return false, "No archive path specified" end

    local format = options.format
    local components = options.components or Constants.DEFAULT_COMPONENT_SELECTION
    local backup_name = options.backup_name or "backup"
    local data_dir = options.data_dir or (ok_ds and DataStorage and DataStorage.getDataDir and DataStorage:getDataDir()) or "."
    local books_dirs = ArchiverMgr.sanitizeDirList(options.books_dirs)
    if not books_dirs or #books_dirs == 0 then
        books_dirs = (type(options.books_dir) == "string" and options.books_dir ~= "" and { options.books_dir }) or ArchiverMgr.getEffectiveBooksDirs()
    end
    local books_dir = books_dirs[1] or ArchiverMgr.getEffectiveBooksDir()
    local on_progress = options.on_progress
    local is_canceled = options.is_canceled

    -- Ensure destination folder exists
    local parent_dir = archive_path:match("^(.*)[/\\][^/\\]+$")
    if parent_dir and ok_util and util and util.makePath then
        util.makePath(parent_dir)
    end

    -- Safely flush settings so disk is up to date
    if _G.G_reader_settings and type(_G.G_reader_settings.flush) == "function" then
        pcall(function() _G.G_reader_settings:flush() end)
    end

    local writer, err = ArchiverMgr.createWriter(archive_path, format)
    if not writer then
        return false, err or "Failed to initialize archive writer"
    end

    -- Temporary home for consistent SQLite snapshots; removed once the archive is written
    local db_snapshot_dir = data_dir .. "/cache/backup_db_snapshot"
    removeTree(db_snapshot_dir)

    local ok_run, run_res = pcall(function()
        local plugin_descriptors = {}
        local patch_list = {}
        local total_files_added = 0

        local pending_entries = {}
        local total_bytes = 0
        -- Archive paths already collected. The first file collected for a path wins,
        -- so the archive never holds two entries with the same name (issue #23).
        local seen_entries = {}

        local function collectDiskFile(entry_path, disk_path)
            if seen_entries[entry_path] then
                return
            end
            seen_entries[entry_path] = true
            local sz = 0
            if lfs and lfs.attributes then
                local attr = lfs.attributes(disk_path)
                if attr and attr.mode == "file" then
                    sz = attr.size or 0
                end
            end
            table.insert(pending_entries, { archive_path = entry_path, disk_path = disk_path, size = sz })
            total_bytes = total_bytes + sz
        end

        local function collectFiles(files)
            for _, f in ipairs(files) do
                collectDiskFile(f.archive_path, f.disk_path)
            end
        end

        -- 1. Settings (Configuration and UI Gestures, excluding large databases)
        if components[Constants.COMPONENTS.SETTINGS] then
            local s_file = data_dir .. "/settings.reader.lua"
            if lfs and lfs.attributes and lfs.attributes(s_file, "mode") == "file" then
                collectDiskFile("settings/settings.reader.lua", s_file)
            end
            local s_dir = data_dir .. "/settings"
            if lfs and lfs.attributes and lfs.attributes(s_dir, "mode") == "directory" then
                -- KOReader reads settings.reader.lua from the data dir root only. A copy
                -- inside settings/ is a stale leftover and must never shadow the live file.
                for _, f in ipairs(ArchiverMgr.scanDirectory(s_dir, "settings", false, true)) do
                    if f.archive_path ~= "settings/settings.reader.lua" then
                        collectDiskFile(f.archive_path, f.disk_path)
                    end
                end
            end
        end

        -- Items installed after a selection was saved are included unless saved as false
        local sel_plugins = ArchiverMgr.resolveSelection(options.selected_plugins, ArchiverMgr.getAvailablePlugins(data_dir))
        local sel_patches = ArchiverMgr.resolveSelection(options.selected_patches, ArchiverMgr.getAvailablePatches(data_dir))
        local sel_fonts = ArchiverMgr.resolveSelection(options.selected_fonts, ArchiverMgr.getAvailableFonts(data_dir))
        local sel_dicts = ArchiverMgr.resolveSelection(options.selected_dictionaries, ArchiverMgr.getAvailableDictionaries(data_dir))

        -- 2. Plugins
        if components[Constants.COMPONENTS.PLUGINS] then
            local p_dir = data_dir .. "/plugins"
            if lfs and lfs.attributes and lfs.attributes(p_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(p_dir, "plugins", true, false, sel_plugins))
            end
        end

        -- 3. Patches
        if components[Constants.COMPONENTS.PATCHES] then
            local pt_dir = data_dir .. "/patches"
            if lfs and lfs.attributes and lfs.attributes(pt_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(pt_dir, "patches", false, false, sel_patches))
            end
        end

        -- 4. Fonts
        if components[Constants.COMPONENTS.FONTS] then
            local f_dir = data_dir .. "/fonts"
            if lfs and lfs.attributes and lfs.attributes(f_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(f_dir, "fonts", false, false, sel_fonts))
            end
        end

        -- 5. Icons
        if components[Constants.COMPONENTS.ICONS] then
            local ic_dir = data_dir .. "/icons"
            if lfs and lfs.attributes and lfs.attributes(ic_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(ic_dir, "icons", false))
            end
        end

        -- 6. Screensavers
        if components[Constants.COMPONENTS.SCREENSAVERS] then
            local sc_dir = data_dir .. "/screensavers"
            if lfs and lfs.attributes and lfs.attributes(sc_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(sc_dir, "screensavers", false))
            end
        end

        -- 7. Style Tweaks
        if components[Constants.COMPONENTS.STYLETWEAKS] then
            local st_dir = data_dir .. "/styletweaks"
            if lfs and lfs.attributes and lfs.attributes(st_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(st_dir, "styletweaks", false))
            end
        end

        -- 7. Docsettings (Reading Progress & Notes)
        if components[Constants.COMPONENTS.DOCSETTINGS] then
            local seen_sdr_paths = {}
            -- 7a. Scan all books directories for *.sdr sidecars
            for idx, bdir in ipairs(books_dirs) do
                if bdir and lfs and lfs.attributes and lfs.attributes(bdir, "mode") == "directory" then
                    local prefix = (idx == 1) and Constants.ARCHIVE_SIDECARS_PREFIX
                        or (Constants.ARCHIVE_SIDECARS_ROOTS_PREFIX .. "/" .. idx)
                    collectFiles(ArchiverMgr.scanSdrDirectories(bdir, seen_sdr_paths, data_dir, prefix))
                end
            end
            -- 7b. Collect any .sdr sidecars referenced in reading history
            collectFiles(ArchiverMgr.collectHistorySidecars(data_dir, books_dirs, seen_sdr_paths))
            -- 7c. Centralized and hash docsettings
            local ds_dir = data_dir .. "/docsettings"
            if lfs and lfs.attributes and lfs.attributes(ds_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(ds_dir, "docsettings", false))
            end
            local hds_dir = data_dir .. "/hashdocsettings"
            if lfs and lfs.attributes and lfs.attributes(hds_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(hds_dir, "hashdocsettings", false))
            end
        end

        -- 8. History (Reading History & Stats)
        if components[Constants.COMPONENTS.HISTORY] then
            local hist_file = data_dir .. "/history.lua"
            if lfs and lfs.attributes and lfs.attributes(hist_file, "mode") == "file" then
                collectDiskFile("history/history.lua", hist_file)
            end
            local h_dir = data_dir .. "/history"
            if lfs and lfs.attributes and lfs.attributes(h_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(h_dir, "history", false))
            end
            local s_dir = data_dir .. "/settings"
            if lfs and lfs.attributes and lfs.attributes(s_dir, "mode") == "directory" then
                for _, db_name in ipairs(Constants.HISTORY_DATABASES) do
                    local db_path = s_dir .. "/" .. db_name
                    if lfs.attributes(db_path, "mode") == "file" then
                        -- Preferred: one consistent file via VACUUM INTO (no -wal to mismatch)
                        if ok_util and util and util.makePath then util.makePath(db_snapshot_dir) end
                        local snap_path = db_snapshot_dir .. "/" .. db_name
                        local ok_snap, snap_err = ArchiverMgr.snapshotSqliteDatabase(db_path, snap_path)
                        if ok_snap then
                            collectDiskFile("settings/" .. db_name, snap_path)
                        else
                            -- Fallback: checkpoint, then archive the database and its WAL (never -shm)
                            if ok_logger and logger then
                                logger.warn("Backup: SQLite snapshot failed for", db_name, ":", tostring(snap_err))
                            end
                            local SQ3 = ArchiverMgr.loadSqlite()
                            if SQ3 then
                                pcall(function()
                                    local db = SQ3.open(db_path)
                                    if db then
                                        db:exec("PRAGMA wal_checkpoint(TRUNCATE);")
                                        db:close()
                                    end
                                end)
                            end
                            collectDiskFile("settings/" .. db_name, db_path)
                            local wal_path = db_path .. "-wal"
                            local wal_size = lfs.attributes(wal_path, "size")
                            if wal_size and wal_size > 0 then
                                collectDiskFile("settings/" .. db_name .. "-wal", wal_path)
                            end
                        end
                    end
                end
            end
        end

        -- 9. Dictionaries & OCR
        if components[Constants.COMPONENTS.DICTIONARIES] then
            local dict_dir = data_dir .. "/data/dict"
            if lfs and lfs.attributes and lfs.attributes(dict_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(dict_dir, "data/dict", false, false, sel_dicts))
            end
            local dict_alt = data_dir .. "/dict"
            if lfs and lfs.attributes and lfs.attributes(dict_alt, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(dict_alt, "dict", false, false, sel_dicts))
            end
            local tess_dir = data_dir .. "/data/tessdata"
            if lfs and lfs.attributes and lfs.attributes(tess_dir, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(tess_dir, "data/tessdata", false, false, sel_dicts))
            end
            local tess_alt = data_dir .. "/tessdata"
            if lfs and lfs.attributes and lfs.attributes(tess_alt, "mode") == "directory" then
                collectFiles(ArchiverMgr.scanDirectory(tess_alt, "tessdata", false, false, sel_dicts))
            end
        end

        -- 10. Book Files
        local books_summary = nil
        if components[Constants.COMPONENTS.BOOKS] then
            local b_summary = ArchiverMgr.getBooksSummary(data_dir, books_dirs, nil, {
                book_mode = options.book_mode,
                selected_folders = options.selected_folders,
            })
            books_summary = {
                count = b_summary.count,
                total_size = b_summary.total_size,
                mode = b_summary.mode,
            }
            for _, bf in ipairs(b_summary.files) do
                collectDiskFile(bf.archive_path, bf.disk_path)
            end
        end

        local total_files = #pending_entries
        local current_files = 0
        local current_bytes = 0

        local font_descriptors = {}
        local dict_descriptors = {}

        for idx, item in ipairs(pending_entries) do
            if is_canceled and is_canceled() then
                error("canceled")
            end

            if on_progress and (item.size == 0 or idx == 1) then
                pcall(on_progress, current_files, total_files, current_bytes, total_bytes, item.archive_path)
            end

            local function on_chunk(chunk_size)
                current_bytes = current_bytes + chunk_size
                if on_progress then
                    pcall(on_progress, current_files, total_files, current_bytes, total_bytes, item.archive_path)
                end
            end

            local ok_add, add_err = writer:addDisk(item.archive_path, item.disk_path, nil, on_chunk, is_canceled)
            if not ok_add then
                if add_err == "canceled" or (is_canceled and is_canceled()) then
                    error("canceled")
                end
            else
                total_files_added = total_files_added + 1
                current_files = current_files + 1

                if item.archive_path:match("^plugins/") then
                    local p_name = item.archive_path:match("^plugins/([^/]+)")
                    if p_name and not plugin_descriptors[p_name] then
                        plugin_descriptors[p_name] = true
                    end
                elseif item.archive_path:match("^patches/") then
                    local patch_name = item.archive_path:gsub("^patches/", "")
                    table.insert(patch_list, patch_name)
                elseif item.archive_path:match("^fonts/") then
                    local f_name = item.archive_path:match("^fonts/([^/]+)")
                    if f_name and not font_descriptors[f_name] then
                        font_descriptors[f_name] = true
                    end
                elseif item.archive_path:match("^data/dict/") then
                    local d_name = item.archive_path:match("^data/dict/([^/]+)")
                    if d_name and not dict_descriptors[d_name] then
                        dict_descriptors[d_name] = true
                    end
                elseif item.archive_path:match("^data/tessdata/") then
                    local t_name = item.archive_path:match("^data/tessdata/([^/]+)")
                    if t_name and not dict_descriptors[t_name] then
                        dict_descriptors[t_name] = true
                    end
                end
            end
        end

        if is_canceled and is_canceled() then
            error("canceled")
        end

        if on_progress then
            on_progress(total_files, total_files, total_bytes, total_bytes, "manifest.json")
        end

        -- Build and serialize manifest
        local Manifest = require("backup_manifest")
        local p_list = {}
        for k, _ in pairs(plugin_descriptors) do table.insert(p_list, { dirname = k }) end
        table.sort(p_list, function(a, b) return a.dirname < b.dirname end)
        table.sort(patch_list)

        local f_list = {}
        for k, _ in pairs(font_descriptors) do table.insert(f_list, k) end
        table.sort(f_list)

        local d_list = {}
        for k, _ in pairs(dict_descriptors) do table.insert(d_list, k) end
        table.sort(d_list)

        local manifest = Manifest.create{
            backup_name = backup_name,
            backup_type = "modular",
            components = components,
            plugins = p_list,
            patches = patch_list,
            fonts = f_list,
            dictionaries = d_list,
            books_dir = books_dir,
            books_dirs = books_dirs,
            books_summary = books_summary,
        }
        writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
        writer:close()

        return total_files_added
    end)

    removeTree(db_snapshot_dir)

    if not ok_run then
        pcall(function() writer:close() end)
        local actual_path = writer.fallback_tar_path or archive_path
        if tostring(run_res):find("canceled") then
            if lfs and lfs.attributes and lfs.attributes(actual_path) then
                os.remove(actual_path)
            end
            return false, "canceled"
        end
        return false, tostring(run_res)
    end

    local actual_path = writer.fallback_tar_path or archive_path
    local sz = 0
    if lfs and lfs.attributes then
        local attr = lfs.attributes(actual_path)
        if attr and attr.size then sz = attr.size end
    end

    return true, {
        archive_path = actual_path,
        file_count = run_res,
        size = sz,
    }
end

-- --------------------------------------------------------------------------
-- Pure Lua TAR Reader (USTAR standard)
-- Fallback reader for .tar archives if libarchive reader is not loaded
-- --------------------------------------------------------------------------
local TarReader = {}

function TarReader:new()
    local o = { filepath = nil, entries = {} }
    setmetatable(o, { __index = self })
    return o
end

function TarReader:open(filepath)
    self.filepath = filepath
    local f = io.open(filepath, "rb")
    if not f then return false, "Cannot open " .. tostring(filepath) end
    self.entries = {}
    while true do
        local header = f:read(512)
        if not header or #header < 512 then break end
        if header == string.rep("\0", 512) then break end
        local name = header:sub(1, 100):match("^([^%z]+)")
        local prefix = header:sub(346, 500):match("^([^%z]+)")
        if prefix and prefix ~= "" and name then
            name = prefix .. "/" .. name
        end
        local size_oct = header:sub(125, 136):match("(%d+)")
        local size = size_oct and tonumber(size_oct, 8) or 0
        local typeflag = header:sub(157, 157)
        local data_offset = f:seek()
        if name then
            table.insert(self.entries, {
                path = name:gsub("^%./", ""),
                size = size,
                typeflag = typeflag,
                offset = data_offset,
            })
        end
        local pad = (512 - (size % 512)) % 512
        f:seek("cur", size + pad)
    end
    f:close()
    return true
end

function TarReader:iterate()
    local idx = 0
    return function()
        idx = idx + 1
        return self.entries[idx]
    end
end

function TarReader:extractToMemory(path)
    for _, e in ipairs(self.entries) do
        if e.path == path or e.path == path:gsub("^%./", "") then
            local f = io.open(self.filepath, "rb")
            if not f then return nil end
            f:seek("set", e.offset)
            local data = f:read(e.size)
            f:close()
            return data
        end
    end
    return nil
end

function TarReader:extractToPath(path, dest_path)
    local target_entry = nil
    for _, e in ipairs(self.entries) do
        if e.path == path or e.path == path:gsub("^%./", "") then
            target_entry = e
            break
        end
    end
    if not target_entry then return false, "Entry not found: " .. tostring(path) end
    local f_in = io.open(self.filepath, "rb")
    if not f_in then return false, "Cannot open " .. tostring(self.filepath) end
    f_in:seek("set", target_entry.offset)
    local f_out = io.open(dest_path, "wb")
    if not f_out then
        f_in:close()
        return false, "Cannot write to " .. tostring(dest_path)
    end
    local remaining = target_entry.size
    local CHUNK_SIZE = 65536
    while remaining > 0 do
        local to_read = math.min(CHUNK_SIZE, remaining)
        local chunk = f_in:read(to_read)
        if not chunk or #chunk == 0 then break end
        f_out:write(chunk)
        remaining = remaining - #chunk
    end
    f_in:close()
    f_out:close()
    return true
end

function TarReader:close()
    self.entries = {}
end

--- Opens an archive reader for extraction or inspection.
function ArchiverMgr.createReader(filepath)
    if ok_arch and Archiver and Archiver.Reader then
        local reader = Archiver.Reader:new()
        if reader:open(filepath) then
            return reader
        end
    end

    -- Try Pure Lua TarReader fallback if archive is a .tar or if native reader failed
    local tr = TarReader:new()
    if tr:open(filepath) then
        return tr
    end

    return nil, "Could not open archive with native reader or tar fallback"
end

--- Reads manifest.json directly from an archive without full extraction.
function ArchiverMgr.readManifest(filepath)
    local reader, err = ArchiverMgr.createReader(filepath)
    if not reader then return nil, err end

    local content = nil
    for entry in reader:iterate() do
        local path = entry.path or ""
        -- Match manifest.json or ./manifest.json
        if path == "manifest.json" or path:match("[/\\]manifest%.json$") then
            content = reader:extractToMemory(path)
            break
        end
    end
    reader:close()

    if not content then
        return nil, "manifest.json not found in archive"
    end

    local Manifest = require("backup_manifest")
    return Manifest.parse(content)
end

--- Extracts an entire archive to target destination path.
-- @param archive_path string
-- @param dest_dir string
-- @param on_progress function: optional callback(current, total, filename)
-- @param is_canceled function: optional cancellation check function() -> boolean
-- @param filter_fn function: optional filter(entry_path) -> boolean (if false, entry is skipped)
-- @return boolean, string: success, error_message
function ArchiverMgr.extractArchive(archive_path, dest_dir, on_progress, is_canceled, filter_fn)
    local reader, err = ArchiverMgr.createReader(archive_path)
    if not reader then return false, err end

    local util = require("util")
    util.makePath(dest_dir)

    -- First count entries for progress. Older backups can hold the same path twice
    -- (issue #23); keep only the first, which is the one createBackup collected first.
    local entries = {}
    local seen_paths = {}
    for entry in reader:iterate() do
        if is_canceled and is_canceled() then
            reader:close()
            return false, "canceled"
        end
        if not seen_paths[entry.path] and (not filter_fn or filter_fn(entry.path)) then
            seen_paths[entry.path] = true
            table.insert(entries, entry.path)
        end
    end

    local total = #entries
    for idx, path in ipairs(entries) do
        if is_canceled and is_canceled() then
            reader:close()
            return false, "canceled"
        end

        if on_progress then
            on_progress(idx, total, path)
        end

        local target_file = dest_dir .. "/" .. path
        -- Ensure parent directories exist
        local parent = target_file:match("^(.*)[/\\][^/\\]+$")
        if parent then util.makePath(parent) end

        local ok, ext_err = reader:extractToPath(path, target_file)
        if not ok then
            -- If extractToPath fails, try extractToMemory as fallback
            local data = reader:extractToMemory(path)
            if data then
                local f = io.open(target_file, "wb")
                if f then
                    f:write(data)
                    f:close()
                    ok = true
                end
            end
        end
    end

    reader:close()
    return true
end

--- Inspects book entries in an archive without full extraction.
-- @param archive_path string
-- @param resolve_dest_fn function: maps archive_path -> disk_path
-- @return table: { count = number, total_size = number, conflicts = number, new_count = number, books = table }
function ArchiverMgr.inspectBooksInArchive(archive_path, resolve_dest_fn)
    local reader, err = ArchiverMgr.createReader(archive_path)
    if not reader then return nil, err end

    local books = {}
    local total_size = 0
    local conflicts = 0
    local new_count = 0

    for entry in reader:iterate() do
        local path = entry.path or ""
        if path:match("^books/") then
            local sz = entry.size or 0
            total_size = total_size + sz
            local dest = resolve_dest_fn and resolve_dest_fn(path)
            local exists = false
            if dest and lfs and lfs.attributes then
                local attr = lfs.attributes(dest)
                if attr and attr.mode == "file" and attr.size and attr.size > 0 then
                    exists = true
                end
            end
            if exists then
                conflicts = conflicts + 1
            else
                new_count = new_count + 1
            end
            table.insert(books, {
                archive_path = path,
                size = sz,
                dest_path = dest,
                exists = exists,
            })
        end
    end
    reader:close()

    return {
        count = #books,
        total_size = total_size,
        conflicts = conflicts,
        new_count = new_count,
        books = books,
    }
end

--- Extracts book entries directly to their destination paths without using staging.
-- Reads directly in 64 KB chunks to preserve memory on ARM e-readers.
-- @param archive_path string
-- @param resolve_dest_fn function: maps archive_path -> disk_path
-- @param opts table: { overwrite = boolean, on_progress = function, is_canceled = function }
-- @return boolean, table|string: success, stats or error message
function ArchiverMgr.extractBooksDirect(archive_path, resolve_dest_fn, opts)
    opts = opts or {}
    local reader, err = ArchiverMgr.createReader(archive_path)
    if not reader then return false, err end

    local util = require("util")
    local on_progress = opts.on_progress
    local is_canceled = opts.is_canceled
    local overwrite = (opts.overwrite == true or opts.overwrite_books == true)

    local book_entries = {}
    for entry in reader:iterate() do
        if is_canceled and is_canceled() then
            reader:close()
            return false, "canceled"
        end
        local p = entry.path or ""
        if p:match("^books/") then
            table.insert(book_entries, entry)
        end
    end

    local total = #book_entries
    local extracted_count = 0
    local skipped_count = 0

    for idx, entry in ipairs(book_entries) do
        if is_canceled and is_canceled() then
            reader:close()
            return false, "canceled"
        end

        local target_file = resolve_dest_fn and resolve_dest_fn(entry.path)
        if target_file then
            local should_extract = true
            if not overwrite and lfs and lfs.attributes then
                local attr = lfs.attributes(target_file)
                if attr and attr.mode == "file" and attr.size and attr.size > 0 then
                    should_extract = false
                end
            end

            if should_extract then
                local parent = target_file:match("^(.*)[/\\][^/\\]+$")
                if parent then util.makePath(parent) end

                local ok, ext_err = reader:extractToPath(entry.path, target_file)
                if not ok then
                    local data = reader:extractToMemory(entry.path)
                    if data then
                        local f = io.open(target_file, "wb")
                        if f then
                            f:write(data)
                            f:close()
                            ok = true
                        end
                    end
                end
                if ok then
                    extracted_count = extracted_count + 1
                end
            else
                skipped_count = skipped_count + 1
            end
        end

        if on_progress then
            pcall(on_progress, idx, total, entry.path)
        end
    end

    reader:close()
    return true, {
        total = total,
        extracted = extracted_count,
        skipped = skipped_count,
    }
end

ArchiverMgr.TarWriter = TarWriter
ArchiverMgr.TarReader = TarReader

return ArchiverMgr
