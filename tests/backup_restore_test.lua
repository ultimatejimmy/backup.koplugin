require("tests/spec_helper")
local RestoreEngine = require("backup_restore")
local ArchiverMgr = require("backup_archiver")
local Manifest = require("backup_manifest")
local Constants = require("backup_constants")
local Sanitizer = require("backup_sanitizer")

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

            writer:addMemory("settings/settings.reader.lua", "return { test = 123 }")
            writer:addMemory("settings/statistics.sqlite3", "restored_statistics_content")
            local manifest = Manifest.create{
                backup_name = "Stats Test Backup",
                components = {
                    [Constants.COMPONENTS.SETTINGS] = true,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            }
            writer:addMemory(Constants.MANIFEST_FILE_NAME, Manifest.serialize(manifest))
            writer:close()

            -- Write existing local statistics file
            local local_stat_file = data_dir .. "/settings/statistics.sqlite3"
            local f = io.open(local_stat_file, "wb")
            f:write("original_local_statistics")
            f:close()

            -- 1. Restore with SETTINGS=true, HISTORY=false: local stats MUST NOT be overwritten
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

            -- 2. Restore with HISTORY=true: local stats MUST be restored
            local ok2 = RestoreEngine.executeRestore(archive_path, {
                mode = Sanitizer.MODE_RAW,
                selected_components = {
                    [Constants.COMPONENTS.SETTINGS] = false,
                    [Constants.COMPONENTS.HISTORY] = true,
                },
            })
            assert.is_true(ok2)
            local rf2 = io.open(local_stat_file, "rb")
            local content2 = rf2:read("*all")
            rf2:close()
            assert.are.equal("restored_statistics_content", content2)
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
