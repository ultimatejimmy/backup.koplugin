--[[--
backup_retention.lua
Manages backup discovery, file statistics, metadata caching, and rolling retention pruning.
--]]

local Constants = require("backup_constants")
local ArchiverMgr = require("backup_archiver")
local BackupConductor = require("backup_conductor")

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs or not lfs then
    ok_lfs, lfs = pcall(require, "lfs")
end
if not ok_lfs or type(lfs) ~= "table" then
    lfs = nil
end

local ok_ds, DataStorage = pcall(require, "datastorage")

local Retention = {}

--- Returns the primary default backup directory.
function Retention.getDefaultBackupDir()
    local base = (ok_ds and DataStorage and DataStorage.getDataDir and DataStorage:getDataDir()) or "."
    return base .. "/" .. Constants.BACKUP_DIR_NAME
end

--- Returns potential SD card backup directories if present.
function Retention.getSDCardBackupDirs()
    local candidates = {
        "/mnt/sdcard/koreader/backups",
        "/mnt/extsd/koreader/backups",
        "/mnt/mxc_sdcard/koreader/backups",
        "/sdcard/koreader/backups",
    }
    local available = {}
    if not lfs or not lfs.attributes then return available end

    for _, dir in ipairs(candidates) do
        local parent = dir:match("^(.*)[/\\]koreader")
        if parent and lfs.attributes(parent, "mode") == "directory" then
            table.insert(available, dir)
        end
    end
    return available
end

--- Formats bytes to human-readable string (KB / MB / GB).
function Retention.formatSize(bytes)
    bytes = tonumber(bytes) or 0
    if bytes < 1024 then
        return string.format("%d B", bytes)
    elseif bytes < 1024 * 1024 then
        return string.format("%.1f KB", bytes / 1024)
    elseif bytes < 1024 * 1024 * 1024 then
        return string.format("%.1f MB", bytes / (1024 * 1024))
    else
        return string.format("%.2f GB", bytes / (1024 * 1024 * 1024))
    end
end

--- Queries available free disk space in bytes for the volume holding path.
-- Uses `df -Pk` on POSIX systems (Linux, Android, Kindle, Kobo).
-- Returns number of free bytes or nil if unable to determine.
function Retention.getFreeDiskSpace(path)
    if not path or path == "" then return nil end
    local clean_path = path:gsub("\\", "/")
    -- Find nearest existing ancestor directory
    local probe = clean_path
    if lfs and lfs.attributes then
        while probe and probe ~= "" and probe ~= "/" and probe ~= "." do
            local mode = lfs.attributes(probe, "mode")
            if mode == "directory" then break end
            probe = probe:match("^(.*)/[^/]+$")
        end
    end
    probe = (probe and probe ~= "") and probe or clean_path

    if package.config:sub(1, 1) == "\\" then
        -- Windows host: io.popen may be restricted or lacks df
        return nil
    end

    BackupConductor.prepareForSubProcess()
    local cmd = string.format("df -Pk %q 2>/dev/null", probe)
    local ok_p, pipe = pcall(io.popen, cmd)
    if not ok_p or not pipe then return nil end
    local output = pipe:read("*a")
    pipe:close()

    if not output or output == "" then return nil end
    -- Parse POSIX df output: Filesystem 1024-blocks Used Available Capacity Mounted on
    -- Skip header line
    for line in output:gmatch("[^\r\n]+") do
        local avail_kb = line:match("%S+%s+%d+%s+%d+%s+(%d+)%s+")
        if avail_kb then
            local kb = tonumber(avail_kb)
            if kb then return kb * 1024 end
        end
    end
    return nil
end

--- Checks if a filename is a backup archive.
function Retention.isBackupFile(filename)
    if not filename or filename:sub(1, 1) == "." then return false end
    return filename:match("%.zip$") ~= nil or filename:match("%.tar%.gz$") ~= nil or filename:match("%.tgz$") ~= nil or filename:match("%.tar$") ~= nil
end

--- Scans a backup directory and returns list of backup files sorted newest first.
-- @param backup_dir string: optional path to scan, defaults to getDefaultBackupDir()
-- @return table: array of { filename, filepath, size, size_str, mtime, mtime_str, manifest }
function Retention.listBackups(backup_dir)
    backup_dir = backup_dir or Retention.getDefaultBackupDir()
    local backups = {}
    if not lfs or not lfs.attributes then return backups end
    if lfs.attributes(backup_dir, "mode") ~= "directory" then return backups end

    for file in lfs.dir(backup_dir) do
        if Retention.isBackupFile(file) then
            local full_path = backup_dir .. "/" .. file
            local attr = lfs.attributes(full_path)
            if attr and attr.mode == "file" then
                local mtime = attr.modification or 0
                local size = attr.size or 0
                local is_rollback = (file:match("^" .. Constants.ROLLBACK_FILE_NAME) ~= nil)

                local item = {
                    filename = file,
                    filepath = full_path,
                    size = size,
                    size_str = Retention.formatSize(size),
                    mtime = mtime,
                    mtime_str = os.date("%Y-%m-%d %H:%M:%S", mtime),
                    is_rollback = is_rollback,
                    manifest = nil,
                }
                table.insert(backups, item)
            end
        end
    end

    -- Sort by newest first
    table.sort(backups, function(a, b)
        return a.mtime > b.mtime
    end)

    return backups
end

--- Loads manifest for a specific backup item if not already loaded.
function Retention.loadManifestForBackup(backup_item)
    if not backup_item or backup_item.manifest then return backup_item end
    local manifest = ArchiverMgr.readManifest(backup_item.filepath)
    backup_item.manifest = manifest
    return backup_item
end

--- Enforces rolling retention limit by deleting oldest backups when limit is exceeded.
-- Does NOT delete rollback safety snapshots.
-- @param backup_dir string
-- @param max_count number: max backups to keep (0 = unlimited)
-- @return number: count of pruned backups
function Retention.prune(backup_dir, max_count)
    max_count = tonumber(max_count) or 0
    if max_count <= 0 then return 0 end

    local backups = Retention.listBackups(backup_dir)
    local standard_backups = {}
    for _, b in ipairs(backups) do
        if not b.is_rollback then
            table.insert(standard_backups, b)
        end
    end

    local pruned_count = 0
    if #standard_backups > max_count then
        for i = max_count + 1, #standard_backups do
            local old_backup = standard_backups[i]
            local ok = os.remove(old_backup.filepath)
            if ok then
                pruned_count = pruned_count + 1
            end
        end
    end

    return pruned_count
end

--- Deletes a backup file.
function Retention.deleteBackup(filepath)
    if not filepath then return false, "No filepath provided" end
    local ok, err = os.remove(filepath)
    return ok, err
end

--- Enforces rolling retention limit on a list of remote backup items.
-- @param remote_backups table: array of remote backup items sorted newest first
-- @param max_count number: max backups to keep (0 = unlimited)
-- @param delete_fn function(item, callback): delete handler
-- @param callback function(pruned_count)
function Retention.pruneRemote(remote_backups, max_count, delete_fn, callback)
    max_count = tonumber(max_count) or 0
    if max_count <= 0 or not remote_backups or #remote_backups <= max_count or not delete_fn then
        if callback then callback(0) end
        return 0
    end

    local to_prune = {}
    for i = max_count + 1, #remote_backups do
        table.insert(to_prune, remote_backups[i])
    end

    local pruned_count = 0
    local function doNext(idx)
        if idx > #to_prune then
            if callback then callback(pruned_count) end
            return
        end
        delete_fn(to_prune[idx], function(ok)
            if ok then pruned_count = pruned_count + 1 end
            doNext(idx + 1)
        end)
    end
    doNext(1)
end

return Retention
