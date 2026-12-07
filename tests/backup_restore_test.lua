require("tests/spec_helper")
local RestoreEngine = require("backup_restore")
local ArchiverMgr = require("backup_archiver")
local Manifest = require("backup_manifest")
local Constants = require("backup_constants")
local Sanitizer = require("backup_sanitizer")

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*all")
    f:close()
    return s
end

local function writeFile(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

local function lfs_mode(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok then lfs = require("lfs") end
    return lfs.attributes(path, "mode")
end

describe("backup_restore", function()
    local test_base = "/tmp/test_backup_restore_env"
    local data_dir = test_base .. "/data"
    local backup_dir = test_base .. "/data/backups"

    before_each(function()
        os.execute("mkdir -p \"" .. data_dir .. "/settings\"")
        os.execute("mkdir -p \"" .. data_dir .. "/plugins\"")
        os.execute("mkdir -p \"" .. data_dir .. "/patches\"")
        os.execute("mkdir -p \"" .. backup_dir .. "\"")

        -- Point datastorage mock to test data_dir
        package.loaded["datastorage"].getDataDir = function() return data_dir end

        -- Set initial G_reader_settings
        _G.G_reader_settings.data = {
            frontlight_intensity = 20,
            screen_dpi = 300,
            home_dir = "/mnt/onboard/original",
            font_size = 20,
        }

        -- Write initial settings.reader.lua
        local f = io.open(data_dir .. "/settings.reader.lua", "wb")
        f:write(Sanitizer.dumpSettings(_G.G_reader_settings.data))
        f:close()
    end)

    after_each(function()
        os.execute("rm -rf \"" .. test_base .. "\"")
    end)

    describe("copyDir and removeDir", function()
        it("copies directory contents recursively and removes them", function()
            local src = test_base .. "/src"
            local dst = test_base .. "/dst"
            os.execute("mkdir -p \"" .. src .. "/nested\"")
            local f = io.open(src .. "/nested/file.txt", "wb")
            f:write("hello world")
            f:close()

            local ok = RestoreEngine.copyDir(src, dst)
            assert.is_true(ok)

            local rf = io.open(dst .. "/nested/file.txt", "rb")
            assert.is_not_nil(rf)
            local content = rf:read("*all")
            rf:close()
            assert.are.equal("hello world", content)

            RestoreEngine.removeDir(dst)
            local check_f = io.open(dst .. "/nested/file.txt", "rb")
            assert.is_nil(check_f)
        end)
    end)

    describe("createRollbackSnapshot and hasRollbackSnapshot", function()
        it("creates a rollback snapshot containing current settings and patches", function()
            -- Add a test patch
            local pf = io.open(data_dir .. "/patches/test.lua", "wb")
            pf:write("print('test patch')")
            pf:close()

            local ok, path = RestoreEngine.createRollbackSnapshot()
            assert.is_true(ok)
            assert.is_true(RestoreEngine.hasRollbackSnapshot())
        end)
    end)

    describe("executeRestore with in-memory settings sync", function()
        it("restores archive, strips hardware keys in cross-device mode, and syncs G_reader_settings in memory", function()
            -- Create a test backup archive with simulated foreign device settings
            local archive_path = backup_dir .. "/foreign_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local foreign_settings = {
                frontlight_intensity = 88, -- Hardware key (should be stripped)
                dev_no_hw_dither = true,   -- Hardware key (should be stripped)
                home_dir = "/mnt/us/foreign", -- Device path (should be reset)
                font_size = 40,            -- Portable setting (should be restored!)
                line_spacing = 130,        -- Portable setting (should be restored!)
            }

            writer:addMemory("settings/settings.reader.lua", Sanitizer.dumpSettings(foreign_settings))

            -- Manifest indicating different origin device (Kindle)
            local manifest = Manifest.create{
                backup_name = "Foreign Kindle Backup",
                components = { [Constants.COMPONENTS.SETTINGS] = true },
            }
            manifest.device.model = "Kindle Oasis 3"
            manifest.device.platform = "kindle"
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            -- Execute restore in cross-device sanitized mode
            local ok, msg, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
            })
            assert.is_true(ok)
            assert.are.equal(Sanitizer.MODE_SANITIZED, details.mode)

            -- CRITICAL VERIFICATION:
            -- 1. Portable settings must be updated in G_reader_settings memory
            assert.are.equal(40, _G.G_reader_settings.data.font_size)
            assert.are.equal(130, _G.G_reader_settings.data.line_spacing)

            -- 2. Hardware keys and device paths must be sanitized:
            -- Target device's own hardware settings and books folder are preserved,
            -- while foreign hardware keys and paths are not imported.
            assert.are.equal(20, _G.G_reader_settings.data.frontlight_intensity)
            assert.is_nil(_G.G_reader_settings.data.dev_no_hw_dither)
            assert.are.equal("/mnt/onboard/original", _G.G_reader_settings.data.home_dir)

            -- 3. Staging folder must be cleaned up
            local staging = data_dir .. "/cache/" .. Constants.STAGING_DIR_NAME
            local sf = io.open(staging, "r")
            assert.is_nil(sf)
        end)

        it("restores statistics.sqlite3 only when history component is selected", function()
            local archive_path = backup_dir .. "/history_test_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local sqlite_header = "SQLite format 3\0"
            local valid_stats_payload = sqlite_header .. "restored_statistics_content_body"
            writer:addMemory("settings/settings.reader.lua", "return { test = 123 }")
            writer:addMemory("settings/statistics.sqlite3", valid_stats_payload)
            local manifest = Manifest.create{
                backup_name = "Stats Test Backup",
                components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            -- Write existing local statistics file and stale wal/shm files
            local local_stat_file = data_dir .. "/settings/statistics.sqlite3"
            local local_wal_file = data_dir .. "/settings/statistics.sqlite3-wal"
            local local_shm_file = data_dir .. "/settings/statistics.sqlite3-shm"
            local f = io.open(local_stat_file, "wb")
            f:write("original_local_statistics")
            f:close()
            local f_wal = io.open(local_wal_file, "wb")
            f_wal:write("stale_wal_data")
            f_wal:close()
            local f_shm = io.open(local_shm_file, "wb")
            f_shm:write("stale_shm_data")
            f_shm:close()

            -- 1. Restore with SETTINGS=true, HISTORY=false: local stats MUST NOT be overwritten, wal/shm preserved
            local ok1 = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = false,
                },
            })
            assert.is_true(ok1)
            local rf1 = io.open(local_stat_file, "rb")
            local content1 = rf1:read("*all")
            rf1:close()
            assert.are.equal("original_local_statistics", content1)
            local chk_wal1 = io.open(local_wal_file, "rb")
            assert.is_not_nil(chk_wal1)
            chk_wal1:close()

            -- 2. Restore with HISTORY=true: the database is STAGED as .pending; the live
            -- database and its wal/shm (possibly held open by KOReader) are untouched
            local ok2, _, details2 = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = {
                    [Constants.COMPONENTS.SETTINGS] = false,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            })
            assert.is_true(ok2)
            assert.are.same({ "statistics.sqlite3" }, details2.pending_databases)
            assert.is_true(RestoreEngine.hasPendingDatabases())
            assert.are.equal("original_local_statistics", readFile(local_stat_file))
            assert.are.equal("stale_wal_data", readFile(local_wal_file))
            assert.are.equal(valid_stats_payload, readFile(local_stat_file .. ".pending"))

            -- 3. On next start the pending database is installed and stale wal/shm PURGED
            local applied = RestoreEngine.applyPendingDatabases()
            assert.are.same({ "statistics.sqlite3" }, applied)
            assert.are.equal(valid_stats_payload, readFile(local_stat_file))
            assert.is_nil(readFile(local_wal_file))
            assert.is_nil(readFile(local_shm_file))
            assert.is_nil(readFile(local_stat_file .. ".pending"))
            assert.is_false(RestoreEngine.hasPendingDatabases())

            -- Applying again is a no-op
            assert.are.same({}, RestoreEngine.applyPendingDatabases())
        end)

        it("only restores allow-listed history databases, never other sqlite files", function()
            local archive_path = backup_dir .. "/legacy_dbs_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory("settings/bookinfo_cache.sqlite3", "SQLite format 3\0archive_cache")
            writer:addMemory("settings/other_plugin.sqlite3", "SQLite format 3\0other")
            writer:addMemory("settings/vocabulary_builder.sqlite3", "SQLite format 3\0vocab")
            writer:close() -- no manifest: legacy archive, all components assumed

            local cache_file = data_dir .. "/settings/bookinfo_cache.sqlite3"
            writeFile(cache_file, "local_live_cache")
            writeFile(cache_file .. "-wal", "live_cache_wal")

            local ok, _, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
            })
            assert.is_true(ok)
            assert.are.same({ "vocabulary_builder.sqlite3" }, details.pending_databases)
            assert.are.equal("local_live_cache", readFile(cache_file))
            assert.are.equal("live_cache_wal", readFile(cache_file .. "-wal"))
            assert.is_nil(readFile(cache_file .. ".pending"))
            assert.is_nil(readFile(data_dir .. "/settings/other_plugin.sqlite3"))
            assert.is_nil(readFile(data_dir .. "/settings/other_plugin.sqlite3.pending"))
        end)

        it("never copies a staged -wal next to the live database during restore", function()
            local archive_path = backup_dir .. "/wal_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory("settings/statistics.sqlite3", "SQLite format 3\0db_body")
            writer:addMemory("settings/statistics.sqlite3-wal", "wal_frames_from_source")
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(Manifest.create{
                backup_name = "WAL Backup",
                components = { [Constants.COMPONENTS.HISTORY] = true },
            }))
            writer:close()

            local live = data_dir .. "/settings/statistics.sqlite3"
            writeFile(live, "SQLite format 3\0live")
            writeFile(live .. "-wal", "live_wal_in_use")

            local ok = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
            })
            assert.is_true(ok)
            -- live WAL belongs to the open connection and is left alone until restart
            assert.are.equal("live_wal_in_use", readFile(live .. "-wal"))

            -- Without an SQLite library the source WAL travels with its database and is
            -- installed together with it at startup, replacing the stale live WAL
            RestoreEngine.applyPendingDatabases()
            assert.are.equal("SQLite format 3\0db_body", readFile(live))
            assert.are.equal("wal_frames_from_source", readFile(live .. "-wal"))
            assert.is_nil(readFile(live .. ".pending-wal"))
        end)

        it("re-runs vocabbuilder schema setup if its db module loaded before the swap", function()
            local live = data_dir .. "/settings/vocabulary_builder.sqlite3"
            writeFile(live .. ".pending", "SQLite format 3\0restored_vocab")
            local calls, seen_content = 0, nil
            package.loaded["db"] = {
                path = live,
                createDB = function(self)
                    calls = calls + 1
                    seen_content = readFile(self.path)
                end,
            }
            local applied = RestoreEngine.applyPendingDatabases()
            package.loaded["db"] = nil
            assert.are.same({ "vocabulary_builder.sqlite3" }, applied)
            assert.are.equal(1, calls)
            -- migration ran against the restored file, not the old one
            assert.are.equal("SQLite format 3\0restored_vocab", seen_content)
        end)

        it("does not touch vocabbuilder when only statistics was installed", function()
            local live = data_dir .. "/settings/statistics.sqlite3"
            writeFile(live .. ".pending", "SQLite format 3\0stats")
            local calls = 0
            package.loaded["db"] = {
                path = data_dir .. "/settings/vocabulary_builder.sqlite3",
                createDB = function() calls = calls + 1 end,
            }
            RestoreEngine.applyPendingDatabases()
            package.loaded["db"] = nil
            assert.are.equal(0, calls)
        end)

        it("restores history from a manifest whose books_dirs contains a stray 0", function()
            -- Exact shape of the manifest that hung the restore dialog
            local lib = test_base .. "/lib"
            os.execute("mkdir -p \"" .. lib .. "\"")
            local archive_path = backup_dir .. "/zero_dirs.zip"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory("history/history.lua", "return { { file = '/old/lib/a.epub', time = 1 } }")
            local manifest = Manifest.create{
                backup_name = "zero dirs",
                components = { [Constants.COMPONENTS.HISTORY] = true },
            }
            manifest.device.books_dirs = { "/old/lib", 0, "/old/other" }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()
            if not lfs_mode(archive_path) then archive_path = archive_path:gsub("%.zip$", ".tar") end

            local ok, msg = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                books_dirs = { lib, 0 },
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
            })
            assert.is_true(ok, tostring(msg))
            local hist = dofile(data_dir .. "/history.lua")
            assert.are.equal(lib .. "/a.epub", hist[1].file)
        end)

        it("returns a failure instead of throwing when the restore hits an unexpected error", function()
            local archive_path = backup_dir .. "/boom.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(Manifest.create{
                backup_name = "boom", components = { [Constants.COMPONENTS.HISTORY] = true },
            }))
            writer:close()
            local ok_call, ok, msg = pcall(RestoreEngine.executeRestore, archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
                on_applying_phase = function() error("simulated failure") end,
            })
            assert.is_true(ok_call)
            assert.is_false(ok)
            assert.is_truthy(tostring(msg):find("simulated failure", 1, true))
            assert.is_nil(lfs_mode(data_dir .. "/cache/" .. Constants.STAGING_DIR_NAME))
        end)

        it("discards an orphaned pending WAL without a pending database", function()
            local live = data_dir .. "/settings/statistics.sqlite3"
            writeFile(live, "SQLite format 3\0live")
            writeFile(live .. "-wal", "live_wal")
            writeFile(live .. ".pending-wal", "orphan")
            assert.are.same({}, RestoreEngine.applyPendingDatabases())
            assert.is_nil(readFile(live .. ".pending-wal"))
            assert.are.equal("live_wal", readFile(live .. "-wal"))
        end)

        describe("with an SQLite library", function()
            local orig_sq3
            local checkpoint_row, quick_check_result, exec_log

            before_each(function()
                orig_sq3 = package.loaded["ljsqlite3"]
                checkpoint_row = { { 0 }, { 3 }, { 3 } }
                quick_check_result = "ok"
                exec_log = {}
                package.loaded["ljsqlite3"] = {
                    open = function(path)
                        return {
                            exec = function(_, sql)
                                table.insert(exec_log, sql)
                                if sql:match("wal_checkpoint") then return checkpoint_row end
                                local dest = sql:match("^VACUUM INTO '(.*)';$")
                                if dest then
                                    local body = readFile(path)
                                    writeFile(dest, body .. "+snapshot")
                                end
                            end,
                            rowexec = function() return quick_check_result end,
                            close = function() end,
                        }
                    end,
                }
            end)

            after_each(function()
                package.loaded["ljsqlite3"] = orig_sq3
            end)

            local function makeWalArchive(name)
                local archive_path = backup_dir .. "/" .. name
                local writer = ArchiverMgr.createWriter(archive_path, "tar")
                writer:addMemory("settings/statistics.sqlite3", "SQLite format 3\0db_body")
                writer:addMemory("settings/statistics.sqlite3-wal", "wal_frames")
                writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(Manifest.create{
                    backup_name = name,
                    components = { [Constants.COMPONENTS.HISTORY] = true },
                }))
                writer:close()
                return archive_path
            end

            it("checkpoints the staged WAL and stages only the merged database", function()
                local archive_path = makeWalArchive("merged.tar")
                local live = data_dir .. "/settings/statistics.sqlite3"
                local ok, _, details = RestoreEngine.executeRestore(archive_path, {
                    mode = Sanitizer.MODE_RAW,
                    selected_components = { [Constants.COMPONENTS.HISTORY] = true },
                })
                assert.is_true(ok)
                assert.are.same({ "statistics.sqlite3" }, details.pending_databases)
                local saw_truncate = false
                for _, sql in ipairs(exec_log) do
                    if sql:match("wal_checkpoint%(TRUNCATE%)") then saw_truncate = true end
                end
                assert.is_true(saw_truncate)
                assert.is_not_nil(readFile(live .. ".pending"))
                assert.is_nil(readFile(live .. ".pending-wal"))
            end)

            it("aborts the database restore when the WAL checkpoint is incomplete", function()
                checkpoint_row = { { 1 }, { 5 }, { 2 } }
                local archive_path = makeWalArchive("busy.tar")
                local live = data_dir .. "/settings/statistics.sqlite3"
                writeFile(live, "SQLite format 3\0good_live")
                local ok, _, details = RestoreEngine.executeRestore(archive_path, {
                    mode = Sanitizer.MODE_RAW,
                    selected_components = { [Constants.COMPONENTS.HISTORY] = true },
                })
                assert.is_true(ok)
                assert.are.same({}, details.pending_databases)
                assert.are.same({ "statistics.sqlite3" }, details.failed_databases)
                assert.is_nil(readFile(live .. ".pending"))
                assert.are.equal("SQLite format 3\0good_live", readFile(live))
            end)

            it("rejects a database that fails quick_check", function()
                quick_check_result = "*** in database main *** Page 3 is never used"
                local ok, msg = RestoreEngine.restoreSqliteDatabase(
                    (function()
                        local d = test_base .. "/qc_stage"
                        os.execute("mkdir -p \"" .. d .. "\"")
                        writeFile(d .. "/statistics.sqlite3", "SQLite format 3\0bad")
                        return d
                    end)(), data_dir .. "/settings", "statistics.sqlite3")
                assert.is_false(ok)
                assert.is_truthy(tostring(msg):find("quick_check"))
                assert.is_nil(readFile(data_dir .. "/settings/statistics.sqlite3.pending"))
            end)

            it("includes consistent database snapshots in the rollback when history is restored", function()
                writeFile(data_dir .. "/settings/statistics.sqlite3", "SQLite format 3\0live_stats")
                writeFile(data_dir .. "/history.lua", "return {}")
                local ok_roll, roll_path = RestoreEngine.createRollbackSnapshot({ include_history = true })
                assert.is_true(ok_roll)
                if not lfs_mode(roll_path) then roll_path = roll_path:gsub("%.zip$", ".tar") end
                local manifest = ArchiverMgr.readManifest(roll_path)
                assert.is_true(manifest.components[Constants.COMPONENTS.HISTORY])

                local stage = test_base .. "/rollback_check"
                assert.is_true(ArchiverMgr.extractArchive(roll_path, stage))
                assert.are.equal("SQLite format 3\0live_stats+snapshot", readFile(stage .. "/settings/statistics.sqlite3"))
                assert.are.equal("return {}", readFile(stage .. "/history/history.lua"))
                -- temporary snapshot directory is cleaned up
                assert.is_nil(lfs_mode(data_dir .. "/cache/backup_rollback_db"))
            end)

            it("omits history from the rollback when history is not being restored", function()
                writeFile(data_dir .. "/settings/statistics.sqlite3", "SQLite format 3\0live_stats")
                local ok_roll, roll_path = RestoreEngine.createRollbackSnapshot()
                assert.is_true(ok_roll)
                if not lfs_mode(roll_path) then roll_path = roll_path:gsub("%.zip$", ".tar") end
                local manifest = ArchiverMgr.readManifest(roll_path)
                assert.is_falsy(manifest.components[Constants.COMPONENTS.HISTORY])
            end)
        end)

        it("never overwrites local bookinfo_cache.sqlite3 during restore", function()
            local archive_path = backup_dir .. "/cache_test_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            writer:addMemory("settings/settings.reader.lua", "return { test = 123 }")
            writer:addMemory("settings/bookinfo_cache.sqlite3", "stale_archive_cache")
            local manifest = Manifest.create{
                backup_name = "Cache Test Backup",
                components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local local_cache_file = data_dir .. "/settings/bookinfo_cache.sqlite3"
            local f = io.open(local_cache_file, "wb")
            f:write("local_live_cache")
            f:close()

            local ok = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                },
            })
            assert.is_true(ok)
            local rf = io.open(local_cache_file, "rb")
            local content = rf:read("*all")
            rf:close()
            assert.are.equal("local_live_cache", content)
        end)

        it("skips restoring corrupted or invalid sqlite databases gracefully", function()
            local archive_path = backup_dir .. "/corrupt_db_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            -- Corrupt payload (not starting with SQLite header)
            writer:addMemory("settings/statistics.sqlite3", "NOT_A_VALID_SQLITE_DATABASE_HEADER")
            local manifest = Manifest.create{
                backup_name = "Corrupt DB Backup",
                components = { [Constants.COMPONENTS.HISTORY] = true },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local local_stat_file = data_dir .. "/settings/statistics.sqlite3"
            local f = io.open(local_stat_file, "wb")
            f:write("SQLite format 3\0good_local_database")
            f:close()

            local ok = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
            })
            assert.is_true(ok)

            -- Local valid database was NOT overwritten by corrupt archive file
            local rf = io.open(local_stat_file, "rb")
            local content = rf:read("*all")
            rf:close()
            assert.are.equal("SQLite format 3\0good_local_database", content)
        end)

        it("handles malformed history entries and translates valid paths without duplicate return statements", function()
            local archive_path = backup_dir .. "/hist_path_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local history_content = "return {\n" ..
                "  \"not_a_table_entry\",\n" ..
                "  { file = \"/mnt/onboard/old_books/test.epub\", time = 100 },\n" ..
                "  { not_file = 123 },\n" ..
                "}\n"

            writer:addMemory("history/history.lua", history_content)
            local manifest = Manifest.create{
                backup_name = "History Translation Backup",
                components = { [Constants.COMPONENTS.HISTORY] = true },
                books_dir = "/mnt/onboard/old_books",
            }
            manifest.device.model = "Kobo Clara Colour"
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local ok = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                books_dir = "/mnt/onboard/new_books",
                selected_components = { [Constants.COMPONENTS.HISTORY] = true },
            })
            assert.is_true(ok)

            local hist_file = data_dir .. "/history.lua"
            local ok_load, loaded_hist = pcall(dofile, hist_file)
            assert.is_true(ok_load)
            assert.is_table(loaded_hist)
            -- Verify path was properly translated to target books dir
            assert.are.equal("/mnt/onboard/new_books/test.epub", loaded_hist[2].file)
        end)

        it("restores docsettings/sidecars to target books_dir when DOCSETTINGS is selected", function()
            local archive_path = backup_dir .. "/docsettings_test_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local dune_meta = "return { percent_finished = 0.85, bookmark = 55 }"
            writer:addMemory("settings/settings.reader.lua", "return {}")
            writer:addMemory("docsettings/sidecars/Books/Fiction/Dune.sdr/metadata.epub.lua", dune_meta)
            writer:addMemory("history/history.lua", "return { { file = \"/mnt/onboard/Books/Fiction/Dune.epub\", time = 100 } }")

            local manifest = Manifest.create{
                backup_name = "Docsettings Test Backup",
                components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
                books_dir = "/mnt/onboard",
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local target_books_dir = test_base .. "/target_books"
            os.execute("mkdir -p \"" .. target_books_dir .. "\"")

            local ok, msg, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                books_dir = target_books_dir,
                selected_components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            })
            assert.is_true(ok)

            -- Verify Dune sidecar is restored inside target_books_dir
            local restored_sdr = target_books_dir .. "/Books/Fiction/Dune.sdr/metadata.epub.lua"
            local rf = io.open(restored_sdr, "rb")
            assert.is_not_nil(rf)
            local content = rf:read("*all")
            rf:close()
            assert.are.equal(dune_meta, content)

            -- Verify history.lua is restored in data_dir
            local hf = io.open(data_dir .. "/history.lua", "rb")
            assert.is_not_nil(hf)
            local h_content = hf:read("*all")
            hf:close()
            assert.is_not_nil(h_content:find("Dune.epub"))

            os.execute("rm -rf \"" .. target_books_dir .. "\"")
        end)

        it("translates history.lua paths across devices during sanitized restore", function()
            local archive_path = backup_dir .. "/cross_device_history.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local kobo_history = "return { { file = \"/mnt/onboard/Books/SciFi/Hyperion.epub\", time = 500 } }"
            writer:addMemory("settings/settings.reader.lua", "return {}")
            writer:addMemory("docsettings/sidecars/Books/SciFi/Hyperion.sdr/metadata.epub.lua", "return { percent_finished = 0.5 }")
            writer:addMemory("history/history.lua", kobo_history)

            local manifest = Manifest.create{
                backup_name = "Kobo to Kindle Migration",
                components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
                books_dir = "/mnt/onboard",
            }
            manifest.device.model = "Kobo Libra 2"
            manifest.device.platform = "kobo"
            manifest.device.books_dir = "/mnt/onboard"
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local kindle_books_dir = test_base .. "/kindle_books"
            os.execute("mkdir -p \"" .. kindle_books_dir .. "\"")

            local ok, msg, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                books_dir = kindle_books_dir,
                selected_components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            })
            assert.is_true(ok)

            -- Verify sidecar unpacked under kindle_books_dir
            local restored_sdr = kindle_books_dir .. "/Books/SciFi/Hyperion.sdr/metadata.epub.lua"
            local rf = io.open(restored_sdr, "rb")
            assert.is_not_nil(rf)
            rf:close()

            -- Verify history.lua had its /mnt/onboard path translated to kindle_books_dir
            local hf = io.open(data_dir .. "/history.lua", "rb")
            assert.is_not_nil(hf)
            local h_content = hf:read("*all")
            hf:close()
            assert.is_not_nil(h_content:find(kindle_books_dir .. "/Books/SciFi/Hyperion.epub", 1, true))
            assert.is_nil(h_content:find("/mnt/onboard/Books"))

            os.execute("rm -rf \"" .. kindle_books_dir .. "\"")
        end)

        it("restores multi-root book folders to matching targets and translates multi-root history paths", function()
            local archive_path = backup_dir .. "/multi_root_restore.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local root1_sidecar = "return { percent_finished = 0.25, title = 'Paper 1' }"
            local root2_sidecar = "return { percent_finished = 0.75, title = 'Paper 2' }"
            local hist_content = "return { { file = \"/mnt/onboard/papers/Paper1.pdf\", time = 100 }, { file = \"/mnt/sdcard/articles/Paper2.pdf\", time = 200 } }"

            writer:addMemory("settings/settings.reader.lua", "return {}")
            writer:addMemory("docsettings/sidecars/papers/Paper1.sdr/metadata.pdf.lua", root1_sidecar)
            writer:addMemory("docsettings/sidecars_roots/2/articles/Paper2.sdr/metadata.pdf.lua", root2_sidecar)
            writer:addMemory("history/history.lua", hist_content)

            local manifest = Manifest.create{
                backup_name = "Multi-root Backup Test",
                components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
                books_dir = "/mnt/onboard",
                books_dirs = { "/mnt/onboard", "/mnt/sdcard" },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local target_root1 = test_base .. "/target_lib1"
            local target_root2 = test_base .. "/target_lib2"
            os.execute("mkdir -p \"" .. target_root1 .. "\"")
            os.execute("mkdir -p \"" .. target_root2 .. "\"")

            local ok, msg, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                books_dirs = { target_root1, target_root2 },
                selected_components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            })
            assert.is_true(ok)

            -- Verify root 1 sidecar was restored to target_root1
            local r1_file = target_root1 .. "/papers/Paper1.sdr/metadata.pdf.lua"
            local f1 = io.open(r1_file, "rb")
            assert.is_not_nil(f1)
            local c1 = f1:read("*all")
            f1:close()
            assert.are.equal(root1_sidecar, c1)

            -- Verify root 2 sidecar was restored to target_root2
            local r2_file = target_root2 .. "/articles/Paper2.sdr/metadata.pdf.lua"
            local f2 = io.open(r2_file, "rb")
            assert.is_not_nil(f2)
            local c2 = f2:read("*all")
            f2:close()
            assert.are.equal(root2_sidecar, c2)

            -- Verify history.lua had both paths translated
            local hf = io.open(data_dir .. "/history.lua", "rb")
            assert.is_not_nil(hf)
            local h_data = hf:read("*all")
            hf:close()
            assert.is_not_nil(h_data:find(target_root1 .. "/papers/Paper1.pdf", 1, true))
            assert.is_not_nil(h_data:find(target_root2 .. "/articles/Paper2.pdf", 1, true))

            os.execute("rm -rf \"" .. target_root1 .. "\"")
            os.execute("rm -rf \"" .. target_root2 .. "\"")
        end)

        it("falls back gracefully when target device has fewer configured book roots", function()
            local archive_path = backup_dir .. "/fallback_root_restore.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local extra_sidecar = "return { percent_finished = 0.99, title = 'Extra' }"
            writer:addMemory("settings/settings.reader.lua", "return {}")
            writer:addMemory("docsettings/sidecars_roots/2/doc.sdr/metadata.epub.lua", extra_sidecar)

            local manifest = Manifest.create{
                backup_name = "Fewer Roots Target Test",
                components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                },
                books_dirs = { "/mnt/onboard", "/mnt/sdcard/extras" },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local single_target = test_base .. "/single_target"
            os.execute("mkdir -p \"" .. single_target .. "\"")

            local ok, msg, details = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                books_dirs = { single_target },
                selected_components = {
                    [Constants.COMPONENTS.DOCSETTINGS] = true,
                },
            })
            assert.is_true(ok)

            -- Unpacked under single_target/extras/doc.sdr/metadata.epub.lua
            local fallback_file = single_target .. "/extras/doc.sdr/metadata.epub.lua"
            local f = io.open(fallback_file, "rb")
            assert.is_not_nil(f)
            local c = f:read("*all")
            f:close()
            assert.are.equal(extra_sidecar, c)

            os.execute("rm -rf \"" .. single_target .. "\"")
        end)

        it("treats archives without manifest.json as unknown cross-device archives", function()
            local archive_path = backup_dir .. "/no_manifest_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory("settings/settings.reader.lua", "return { font_size = 24 }")
            writer:close()

            local inspect, err = RestoreEngine.inspectArchive(archive_path)
            assert.is_not_nil(inspect)
            assert.is_false(inspect.is_same_device)
            assert.are.equal("Unknown", inspect.backup_model)
        end)

        it("undoLastRestore reverts to rollback snapshot without overwriting it", function()
            local ok_roll, roll_path = RestoreEngine.createRollbackSnapshot()
            assert.is_true(ok_roll)
            assert.is_true(RestoreEngine.hasRollbackSnapshot())

            -- Simulate a bad restore that mutated settings
            _G.G_reader_settings.data.home_dir = "/mnt/us/bad_path"
            _G.G_reader_settings.data.font_size = 99
            local sf = io.open(data_dir .. "/settings.reader.lua", "wb")
            sf:write(Sanitizer.dumpSettings(_G.G_reader_settings.data))
            sf:close()

            -- Perform undo
            local ok_undo, err_undo = RestoreEngine.undoLastRestore()
            assert.is_true(ok_undo)

            -- Verified restored to original snapshot
            assert.are.equal("/mnt/onboard/original", _G.G_reader_settings.data.home_dir)
            assert.are.equal(20, _G.G_reader_settings.data.font_size)
        end)

        it("restores custom icons to data_dir/icons when ICONS is selected", function()
            local archive_path = backup_dir .. "/icons_test_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local icon_data = "<svg viewBox='0 0 24 24'><circle cx='12' cy='12' r='10'/></svg>"
            writer:addMemory("settings/settings.reader.lua", "return {}")
            writer:addMemory("icons/custom_star.svg", icon_data)

            local manifest = Manifest.create{
                backup_name = "Icons Test Backup",
                components = {
                    [Constants.COMPONENTS.ICONS] = true,
                },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local ok, msg = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = {
                    [Constants.COMPONENTS.ICONS] = true,
                },
            })
            assert.is_true(ok)

            local restored_icon = data_dir .. "/icons/custom_star.svg"
            local rf = io.open(restored_icon, "rb")
            assert.is_not_nil(rf)
            local content = rf:read("*all")
            rf:close()
            assert.are.equal(icon_data, content)
        end)

        it("restores profiles.lua and gestures.lua to data_dir/settings and preserves profiles_autoexec during cross-device restore", function()
            local archive_path = backup_dir .. "/profiles_test_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")

            local profiles_content = "return { DayReading = { settings = { name = 'DayReading', qm_show = true } } }"
            local gestures_content = "return { double_tap = { action = 'profile_exec_DayReading' } }"
            local foreign_settings = {
                frontlight_intensity = 95, -- Hardware key to be stripped
                screen_dpi = 212,          -- Hardware key to be stripped
                profiles_autoexec = {
                    onDocumentOpen = { "DayReading" }
                },
                line_spacing = 110,
            }

            writer:addMemory("settings/settings.reader.lua", Sanitizer.dumpSettings(foreign_settings))
            writer:addMemory("settings/profiles.lua", profiles_content)
            writer:addMemory("settings/gestures.lua", gestures_content)

            local manifest = Manifest.create{
                backup_name = "Profiles Test Backup",
                components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                },
            }
            manifest.device.model = "Kobo Clara 2E"
            manifest.device.platform = "kobo"
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local ok, msg = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                selected_components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                },
            })
            assert.is_true(ok)

            -- Verify profiles.lua was deployed to settings
            local pf = io.open(data_dir .. "/settings/profiles.lua", "rb")
            assert.is_not_nil(pf)
            local p_data = pf:read("*all")
            pf:close()
            assert.are.equal(profiles_content, p_data)

            -- Verify gestures.lua was deployed to settings
            local gf = io.open(data_dir .. "/settings/gestures.lua", "rb")
            assert.is_not_nil(gf)
            local g_data = gf:read("*all")
            gf:close()
            assert.are.equal(gestures_content, g_data)

            -- Verify profiles_autoexec was preserved while hardware keys preserved current device values
            assert.is_not_nil(_G.G_reader_settings.data.profiles_autoexec)
            assert.are.same({ "DayReading" }, _G.G_reader_settings.data.profiles_autoexec.onDocumentOpen)
            assert.are.equal(110, _G.G_reader_settings.data.line_spacing)
            -- Foreign hardware values (95 and 212) were stripped, preserving target device hardware defaults (20 and 300)
            assert.are.equal(20, _G.G_reader_settings.data.frontlight_intensity)
            assert.are.equal(300, _G.G_reader_settings.data.screen_dpi)
        end)

        it("never leaves settings.reader.lua inside data_dir/settings and removes a stray copy (issue #23)", function()
            -- A stray copy from an earlier plugin version
            writeFile(data_dir .. "/settings/settings.reader.lua", "return { stale = true }")

            local archive_path = backup_dir .. "/stray_settings_backup.tar"
            local writer = ArchiverMgr.createWriter(archive_path, "tar")
            writer:addMemory("settings/settings.reader.lua", Sanitizer.dumpSettings({ font_size = 33 }))
            writer:addMemory("settings/gestures.lua", "return {}")
            local manifest = Manifest.create{
                backup_name = "Stray Settings Backup",
                components = { [Constants.COMPONENTS.SETTINGS] = true },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local ok = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_SANITIZED,
                selected_components = { [Constants.COMPONENTS.SETTINGS] = true },
            })
            assert.is_true(ok)

            assert.are.equal(33, _G.G_reader_settings.data.font_size)
            assert.are.equal("file", lfs_mode(data_dir .. "/settings.reader.lua"))
            assert.are.equal("file", lfs_mode(data_dir .. "/settings/gestures.lua"))
            assert.is_nil(lfs_mode(data_dir .. "/settings/settings.reader.lua"))
        end)

        it("selectively restores only chosen plugins and patches", function()
            local test_archive = "/tmp/test_selective_restore.tar"
            local writer = ArchiverMgr.createWriter(test_archive, "tar")
            assert.is_not_nil(writer)

            writer:addMemory("plugins/keep.koplugin/main.lua", "-- keep plugin")
            writer:addMemory("plugins/skip.koplugin/main.lua", "-- skip plugin")
            writer:addMemory("patches/1-keep.lua", "-- keep patch")
            writer:addMemory("patches/2-skip.lua", "-- skip patch")

            local manifest = Manifest.create{
                backup_name = "Selective Restore Test",
                components = {
                    [Constants.COMPONENTS.PLUGINS] = true,
                    [Constants.COMPONENTS.PATCHES] = true,
                },
                plugins = { { dirname = "keep.koplugin" }, { dirname = "skip.koplugin" } },
                patches = { "1-keep.lua", "2-skip.lua" },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            local insp = RestoreEngine.inspectArchive(test_archive)
            assert.is_not_nil(insp)
            assert.are.equal(2, #insp.available_plugins)
            assert.are.equal(2, #insp.available_patches)

            local ok = RestoreEngine.executeRestore(test_archive, {
                selected_components = {
                    [Constants.COMPONENTS.PLUGINS] = true,
                    [Constants.COMPONENTS.PATCHES] = true,
                },
                selected_plugins = {
                    ["keep.koplugin"] = true,
                    ["skip.koplugin"] = false,
                },
                selected_patches = {
                    ["1-keep.lua"] = true,
                    ["2-skip.lua"] = false,
                },
            })
            assert.is_true(ok)

            local f_keep_p = io.open(data_dir .. "/plugins/keep.koplugin/main.lua", "r")
            assert.is_not_nil(f_keep_p)
            f_keep_p:close()

            local f_skip_p = io.open(data_dir .. "/plugins/skip.koplugin/main.lua", "r")
            assert.is_nil(f_skip_p)

            local f_keep_pt = io.open(data_dir .. "/patches/1-keep.lua", "r")
            assert.is_not_nil(f_keep_pt)
            f_keep_pt:close()

            local f_skip_pt = io.open(data_dir .. "/patches/2-skip.lua", "r")
            assert.is_nil(f_skip_pt)

            os.remove(test_archive)
        end)

        it("aborts cleanly when is_canceled returns true before extraction", function()
            local test_archive = backup_dir .. "/cancel_test.tar"
            ArchiverMgr.createBackup{
                archive_path = test_archive,
                data_dir = data_dir,
                components = { [Constants.COMPONENTS.SETTINGS] = true },
            }

            local progress_called = false
            local ok, msg = RestoreEngine.executeRestore(test_archive, {
                is_canceled = function() return true end,
                on_progress = function() progress_called = true end,
            })

            assert.is_false(ok)
            assert.are.equal("canceled", msg)
            assert.is_false(progress_called)
            os.remove(test_archive)
        end)

        it("reports progress and phase callbacks during restore", function()
            local test_archive = backup_dir .. "/progress_test.tar"
            ArchiverMgr.createBackup{
                archive_path = test_archive,
                data_dir = data_dir,
                components = { [Constants.COMPONENTS.SETTINGS] = true },
            }

            local phases = {}
            local progress_ticks = 0
            local applying_called = false

            local ok, msg = RestoreEngine.executeRestore(test_archive, {
                on_phase = function(phase) table.insert(phases, phase) end,
                on_progress = function(curr, total, file) progress_ticks = progress_ticks + 1 end,
                on_applying_phase = function() applying_called = true end,
            })

            assert.is_true(ok)
            assert.is_true(#phases >= 2)
            assert.is_true(progress_ticks >= 1)
            assert.is_true(applying_called)
            os.remove(test_archive)
        end)
    end)

    describe("BackupProgress dialog component", function()
        it("instantiates and updates progress, subtitle, detail, and cancel states", function()
            local BackupProgress = require("backup_progress")
            local cancel_called = false
            local dlg = BackupProgress:new{
                title = "Test Progress",
                subtitle = "Starting...",
                detail = "file.txt",
                cancel_text = "Stop",
                on_cancel = function() cancel_called = true end,
            }

            assert.is_not_nil(dlg)
            assert.are.equal("Test Progress", dlg.title)
            assert.are.equal("Starting...", dlg.subtitle)
            assert.are.equal("file.txt", dlg.detail)
            assert.are.equal("Stop", dlg.cancel_text)
            assert.is_false(dlg:isCanceled())

            dlg:setProgress(50)
            assert.are.equal(50, dlg.progress)

            dlg:setSubtitle("Halfway")
            assert.are.equal("Halfway", dlg.subtitle)

            dlg:setDetail("other.txt")
            assert.are.equal("other.txt", dlg.detail)

            dlg:setCancelable(false, "Locking...")
            assert.is_false(dlg.cancelable)

            dlg:setCancelable(true)
            assert.is_true(dlg.cancelable)

            dlg:triggerCancel()
            assert.is_true(dlg:isCanceled())
            assert.is_true(cancel_called)

            dlg:close()
            assert.is_true(dlg.is_closed)
        end)

        it("throttles rapid redraws and supports atomic update()", function()
            local BackupProgress = require("backup_progress")
            local UIManager = require("ui/uimanager")
            local orig_setDirty = UIManager.setDirty
            local orig_forceRePaint = UIManager.forceRePaint
            local orig_close = UIManager.close

            local dirty_calls = {}
            local repaint_count = 0
            local close_args = nil

            UIManager.setDirty = function(self, widget, func_or_type)
                local wtype, region
                if type(func_or_type) == "function" then
                    wtype, region = func_or_type()
                else
                    wtype = func_or_type
                end
                table.insert(dirty_calls, { widget = widget, wtype = wtype, region = region })
            end
            UIManager.forceRePaint = function()
                repaint_count = repaint_count + 1
            end
            UIManager.close = function(self, widget, refreshtype, refreshregion)
                close_args = { widget = widget, refreshtype = refreshtype, refreshregion = refreshregion }
            end

            local dlg = BackupProgress:new{
                title = "Throttling Test",
                redraw_interval_ms = 1000,
            }
            dlg:show()
            repaint_count = 0
            dirty_calls = {}

            -- Multiple rapid updates within the 1000ms window
            for i = 1, 50 do
                dlg:update{
                    progress = i,
                    subtitle = "Step " .. i,
                    detail = "file_" .. i .. ".txt",
                }
            end

            -- Should NOT have triggered 50 repaints due to 1000ms throttle
            assert.is_true(repaint_count <= 1)

            -- Forced redraw should execute immediately and update last_redraw_time_ms
            dlg:update{
                progress = 100,
                subtitle = "Complete",
                force = true,
            }
            assert.is_true(repaint_count >= 1)
            local last_dirty = dirty_calls[#dirty_calls]
            assert.is_not_nil(last_dirty)
            assert.are.equal("ui", last_dirty.wtype)
            assert.is_not_nil(last_dirty.region)
            assert.are.same(dlg:getDialogDimen(), last_dirty.region)

            -- Dialog close should invoke UIManager:close with "flashui" and dialog bounds
            dlg:close()
            assert.is_not_nil(close_args)
            assert.are.equal("flashui", close_args.refreshtype)
            assert.are.same(dlg:getDialogDimen(), close_args.refreshregion)

            -- Restore original UIManager methods
            UIManager.setDirty = orig_setDirty
            UIManager.forceRePaint = orig_forceRePaint
            UIManager.close = orig_close
        end)
    end)

    describe("Book files restore and zero-staging streaming", function()
        local test_root = "/tmp/test_book_restore_env"
        local archive_path = test_root .. "/books_test_archive.tar"
        local library_dir = test_root .. "/library"

        before_each(function()
            os.execute("rm -rf " .. test_root)
            os.execute("mkdir -p " .. test_root)
            os.execute("mkdir -p " .. library_dir)

            -- Build a test archive with a book
            local writer = ArchiverMgr.TarWriter:new()
            writer:open(archive_path)
            local book_content = "binary-book-stream-payload-for-restore-test"
            writer:addFileFromMemory("books/primary/Novels/SciFi/Dune.epub", book_content)
            local Manifest = require("backup_manifest")
            local mf = Manifest.create{
                backup_name = "test_books",
                format = "tar",
                components = { [Constants.COMPONENTS.BOOKS] = true },
                books_summary = { count = 1, total_size = #book_content, mode = "all" },
            }
            writer:addFileFromMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(mf))
            writer:close()
        end)

        after_each(function()
            os.execute("rm -rf " .. test_root)
        end)

        it("inspectArchive extracts books_summary from manifest", function()
            local inspect = RestoreEngine.inspectArchive(archive_path)
            assert.is_not_nil(inspect)
            assert.is_not_nil(inspect.books_summary)
            assert.are.equal(1, inspect.books_summary.count)
            assert.are.equal("all", inspect.books_summary.mode)
        end)

        it("extracts books directly to destination library without staging", function()
            local resolve_dest_fn = function(entry_path)
                local rel = entry_path:match("^books/primary/(.+)$")
                if rel then return library_dir .. "/" .. rel end
                return nil
            end

            local ok, res = ArchiverMgr.extractBooksDirect(archive_path, resolve_dest_fn, {
                overwrite_books = false,
            })
            assert.is_true(ok)
            assert.are.equal(1, res.extracted)
            assert.are.equal(0, res.skipped)

            local dest_file = library_dir .. "/Novels/SciFi/Dune.epub"
            local f = io.open(dest_file, "r")
            assert.is_not_nil(f)
            local data = f:read("*a")
            f:close()
            assert.are.equal("binary-book-stream-payload-for-restore-test", data)
        end)

        it("skips existing books by default and overwrites when overwrite_books is true", function()
            local resolve_dest_fn = function(entry_path)
                local rel = entry_path:match("^books/primary/(.+)$")
                if rel then return library_dir .. "/" .. rel end
                return nil
            end

            -- Pre-create destination file with different content
            os.execute("mkdir -p " .. library_dir .. "/Novels/SciFi")
            local dest_file = library_dir .. "/Novels/SciFi/Dune.epub"
            local f = io.open(dest_file, "w")
            if f then f:write("existing-precreated-content"); f:close() end

            -- Default: skip existing book
            local ok1, res1 = ArchiverMgr.extractBooksDirect(archive_path, resolve_dest_fn, {
                overwrite_books = false,
            })
            assert.is_true(ok1)
            assert.are.equal(0, res1.extracted)
            assert.are.equal(1, res1.skipped)

            local f1 = io.open(dest_file, "r")
            local data1 = f1:read("*a")
            f1:close()
            assert.are.equal("existing-precreated-content", data1)

            -- Overwrite enabled: replaces existing book
            local ok2, res2 = ArchiverMgr.extractBooksDirect(archive_path, resolve_dest_fn, {
                overwrite_books = true,
            })
            assert.is_true(ok2)
            assert.are.equal(1, res2.extracted)
            assert.are.equal(0, res2.skipped)

            local f2 = io.open(dest_file, "r")
            local data2 = f2:read("*a")
            f2:close()
            assert.are.equal("binary-book-stream-payload-for-restore-test", data2)
        end)
    end)
end)
