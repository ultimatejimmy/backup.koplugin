require("tests/spec_helper")
local ArchiverMgr = require("backup_archiver")
local Constants = require("backup_constants")

describe("backup_archiver", function()
    describe("shouldExclude", function()
        it("excludes git repositories and system junk", function()
            assert.is_true(ArchiverMgr.shouldExclude(".git"))
            assert.is_true(ArchiverMgr.shouldExclude(".github"))
            assert.is_true(ArchiverMgr.shouldExclude(".DS_Store"))
            assert.is_true(ArchiverMgr.shouldExclude("Thumbs.db"))
            assert.is_true(ArchiverMgr.shouldExclude("crash.log"))
            assert.is_true(ArchiverMgr.shouldExclude("cache"))
            assert.is_true(ArchiverMgr.shouldExclude("backup_staging"))
            assert.is_true(ArchiverMgr.shouldExclude("temp.tmp"))
        end)

        it("allows valid plugin and patch files", function()
            assert.is_false(ArchiverMgr.shouldExclude("storefront.koplugin"))
            assert.is_false(ArchiverMgr.shouldExclude("1-custom-tweak.lua"))
            assert.is_false(ArchiverMgr.shouldExclude("settings.reader.lua"))
            assert.is_false(ArchiverMgr.shouldExclude("NotoSans-Regular.ttf"))
        end)
    end)

    describe("Pure Lua TarWriter fallback", function()
        local test_tar = "/tmp/test_backup_archive.tar"

        after_each(function()
            os.remove(test_tar)
        end)

        it("creates a standard POSIX ustar tar archive in 512-byte blocks", function()
            local writer = ArchiverMgr.createWriter(test_tar, "tar")
            assert.is_table(writer)

            local ok1 = writer:addMemory("manifest.json", "{\"test\":true}")
            assert.is_true(ok1)

            local ok2 = writer:addMemory("settings/test.lua", "return { a = 123 }")
            assert.is_true(ok2)

            writer:close()

            local f = io.open(test_tar, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            -- Tar archives must be an exact multiple of 512 bytes
            assert.are.equal(0, #content % 512)

            -- Header contains ustar magic at offset 258
            local magic = content:sub(258, 263)
            assert.are.equal("ustar\0", magic)

            -- Filename appears at beginning of header
            assert.is_not_nil(content:find("manifest.json"))
            assert.is_not_nil(content:find("settings/test.lua"))
        end)
    end)

    describe("Core KOReader plugin filtering", function()
        it("identifies core KOReader plugins that should not be duplicated", function()
            assert.is_true(Constants.CORE_KOREADER_PLUGINS["statistics.koplugin"])
            assert.is_true(Constants.CORE_KOREADER_PLUGINS["calibre.koplugin"])
            assert.is_true(Constants.CORE_KOREADER_PLUGINS["wallabag.koplugin"])
            assert.is_true(Constants.CORE_KOREADER_PLUGINS["coverimage.koplugin"])

            -- User plugins must not be identified as core
            assert.is_nil(Constants.CORE_KOREADER_PLUGINS["storefront.koplugin"])
            assert.is_nil(Constants.CORE_KOREADER_PLUGINS["backup.koplugin"])
            assert.is_nil(Constants.CORE_KOREADER_PLUGINS["xray.koplugin"])
        end)
    end)

    describe("createBackup", function()
        local test_out = "/tmp/test_create_backup.tar"

        after_each(function()
            os.remove(test_out)
        end)

        it("creates a valid backup archive with manifest", function()
            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_unit_backup",
                components = {
                    settings = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)
            assert.is_not_nil(res.archive_path)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()
            assert.is_not_nil(content:find("manifest.json"))
        end)

        it("archives settings.reader.lua once, from the data dir root, despite a stray copy in settings/ (issue #23)", function()
            local data_dir = "/tmp/test_dup_settings_data"
            os.execute("rm -rf " .. data_dir)
            os.execute("mkdir -p " .. data_dir .. "/settings")
            local live = io.open(data_dir .. "/settings.reader.lua", "w")
            live:write("return { which = \"live\" }")
            live:close()
            local stray = io.open(data_dir .. "/settings/settings.reader.lua", "w")
            stray:write("return { which = \"stray\" }")
            stray:close()
            local other = io.open(data_dir .. "/settings/plugin_settings.lua", "w")
            other:write("return {}")
            other:close()

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_dup_settings",
                data_dir = data_dir,
                components = { settings = true },
            }
            assert.is_true(ok, res)

            local reader = ArchiverMgr.TarReader:new()
            assert.is_true(reader:open(test_out))
            local counts = {}
            for _, e in ipairs(reader.entries) do
                counts[e.path] = (counts[e.path] or 0) + 1
            end
            for path, n in pairs(counts) do
                assert.are.equal(1, n, "duplicate archive entry: " .. path)
            end
            assert.are.equal(1, counts["settings/settings.reader.lua"])
            assert.are.equal(1, counts["settings/plugin_settings.lua"])
            assert.are.equal("return { which = \"live\" }", reader:extractToMemory("settings/settings.reader.lua"))
            reader:close()

            os.execute("rm -rf " .. data_dir)
        end)

        it("extractArchive keeps the first of duplicate entries in legacy archives (issue #23)", function()
            local dest_dir = "/tmp/test_dup_extract_dest"
            os.execute("rm -rf " .. dest_dir)
            local writer = ArchiverMgr.createWriter(test_out, "tar")
            assert.is_true(writer:addMemory("settings/settings.reader.lua", "return { which = \"live\" }"))
            assert.is_true(writer:addMemory("settings/settings.reader.lua", "return { which = \"stale\" }"))
            writer:close()

            local ok, err = ArchiverMgr.extractArchive(test_out, dest_dir)
            assert.is_true(ok, err)
            local f = io.open(dest_dir .. "/settings/settings.reader.lua", "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()
            assert.are.equal("return { which = \"live\" }", content)

            os.execute("rm -rf " .. dest_dir)
        end)

        it("creates backup with patches and tracks patch_list", function()
            local lfs = require("libs/libkoreader-lfs")
            local data_dir = "/tmp/test_patch_backup_data"
            os.execute("mkdir -p " .. data_dir .. "/patches")
            local pf = io.open(data_dir .. "/patches/2-test-patch.lua", "w")
            if pf then
                pf:write("-- test patch")
                pf:close()
            end

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_patch_backup",
                data_dir = data_dir,
                components = {
                    patches = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            os.execute("rm -rf " .. data_dir)
        end)

        it("creates backup with custom icons when icons component is enabled", function()
            local lfs = require("libs/libkoreader-lfs")
            local data_dir = "/tmp/test_icons_backup_data"
            os.execute("mkdir -p " .. data_dir .. "/icons")
            local ic_f = io.open(data_dir .. "/icons/bookmark.svg", "w")
            if ic_f then
                ic_f:write("<svg>custom-icon</svg>")
                ic_f:close()
            end

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_icons_backup",
                data_dir = data_dir,
                components = {
                    icons = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            assert.is_not_nil(content:find("icons/bookmark%.svg"))

            os.execute("rm -rf " .. data_dir)
        end)

        it("excludes bookinfo_cache.sqlite3 and statistics.sqlite3 from settings", function()
            local lfs = require("libs/libkoreader-lfs")
            local data_dir = "/tmp/test_stats_backup_data"
            os.execute("mkdir -p " .. data_dir .. "/settings")
            local sf = io.open(data_dir .. "/settings.reader.lua", "w")
            if sf then sf:write("return {}"); sf:close() end
            local stat_f = io.open(data_dir .. "/settings/statistics.sqlite3", "w")
            if stat_f then stat_f:write("fake_statistics_db"); stat_f:close() end
            local vocab_f = io.open(data_dir .. "/settings/vocabulary_builder.sqlite3", "w")
            if vocab_f then vocab_f:write("fake_vocab_db"); vocab_f:close() end
            local bookinfo_f = io.open(data_dir .. "/settings/bookinfo_cache.sqlite3", "w")
            if bookinfo_f then bookinfo_f:write("fake_coverbrowser_cache"); bookinfo_f:close() end
            local bookinfo_wal = io.open(data_dir .. "/settings/bookinfo_cache.sqlite3-wal", "w")
            if bookinfo_wal then bookinfo_wal:write("fake_wal"); bookinfo_wal:close() end

            -- 1. Backup with only SETTINGS: should NOT include any sqlite3 files
            local settings_only_out = "/tmp/test_settings_only.tar"
            local ok1, res1 = ArchiverMgr.createBackup{
                archive_path = settings_only_out,
                format = "tar",
                backup_name = "test_settings_only",
                data_dir = data_dir,
                components = { settings = true, history = false },
            }
            assert.is_true(ok1)
            local f1 = io.open(settings_only_out, "rb")
            local c1 = f1:read("*all")
            f1:close()
            os.remove(settings_only_out)

            assert.is_not_nil(c1:find("settings/settings.reader.lua"))
            assert.is_nil(c1:find("statistics.sqlite3"))
            assert.is_nil(c1:find("vocabulary_builder.sqlite3"))
            assert.is_nil(c1:find("bookinfo_cache.sqlite3"))

            -- 2. Backup with HISTORY: should include statistics.sqlite3 and vocabulary_builder.sqlite3, but NOT bookinfo_cache
            local history_out = "/tmp/test_history.tar"
            local ok2, res2 = ArchiverMgr.createBackup{
                archive_path = history_out,
                format = "tar",
                backup_name = "test_history",
                data_dir = data_dir,
                components = { settings = false, history = true },
            }
            assert.is_true(ok2)
            local f2 = io.open(history_out, "rb")
            local c2 = f2:read("*all")
            f2:close()
            os.remove(history_out)

            assert.is_not_nil(c2:find("settings/statistics.sqlite3"))
            assert.is_not_nil(c2:find("settings/vocabulary_builder.sqlite3"))
            assert.is_nil(c2:find("bookinfo_cache.sqlite3"))

            os.execute("rm -rf " .. data_dir)
        end)

        it("archives a consistent VACUUM INTO snapshot of history databases instead of db + wal", function()
            local lfs = require("libs/libkoreader-lfs")
            local data_dir = "/tmp/test_stats_snapshot_data"
            os.execute("mkdir -p " .. data_dir .. "/settings")
            local function write(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
            write(data_dir .. "/settings/statistics.sqlite3", "SQLite format 3\0live_db")
            write(data_dir .. "/settings/statistics.sqlite3-wal", "live_wal_frames")

            local orig_sq3 = package.loaded["ljsqlite3"]
            package.loaded["ljsqlite3"] = {
                open = function(path)
                    return {
                        exec = function(_, sql)
                            local dest = sql:match("^VACUUM INTO '(.*)';$")
                            if dest then write(dest, "SQLite format 3\0consistent_snapshot") end
                        end,
                        close = function() end,
                    }
                end,
            }

            local out = "/tmp/test_history_snapshot.tar"
            local ok, err = ArchiverMgr.createBackup{
                archive_path = out,
                format = "tar",
                backup_name = "test_history_snapshot",
                data_dir = data_dir,
                components = { history = true },
            }
            package.loaded["ljsqlite3"] = orig_sq3
            assert.is_true(ok, tostring(err))

            local f = io.open(out, "rb")
            local c = f:read("*all")
            f:close()
            os.remove(out)

            assert.is_not_nil(c:find("consistent_snapshot", 1, true))
            assert.is_nil(c:find("live_db", 1, true))
            assert.is_nil(c:find("statistics.sqlite3-wal", 1, true))
            -- temporary snapshot directory is removed after the archive is written
            assert.is_nil(lfs.attributes(data_dir .. "/cache/backup_db_snapshot", "mode"))

            os.execute("rm -rf " .. data_dir)
        end)

        it("never leaks gsub's match count into book folder lists", function()
            local lfs = require("libs/libkoreader-lfs")
            local home = "/tmp/test_home_dir_fallback"
            os.execute("mkdir -p " .. home)
            local orig_read = _G.G_reader_settings.readSetting
            _G.G_reader_settings.readSetting = function(self, key)
                if key == "home_dir" then return home .. "/" end
                if key == "backup_settings" then return nil end
                return orig_read(self, key)
            end
            -- no valid custom dirs -> falls back to home_dir
            local dirs = ArchiverMgr.getEffectiveBooksDirs({ "/definitely/not/here" })
            _G.G_reader_settings.readSetting = orig_read
            os.execute("rm -rf " .. home)
            assert.are.same({ home }, dirs)
        end)

        it("sanitizeDirList repairs folder lists saved with a stray 0", function()
            assert.are.same({ "/a", "/b", "/c" }, ArchiverMgr.sanitizeDirList({ "/a", 0, "/b", "", "/c" }))
            assert.are.same({ "/a", "/c" }, ArchiverMgr.sanitizeDirList({ [1] = "/a", [3] = "/c" }))
            assert.is_nil(ArchiverMgr.sanitizeDirList(nil))
        end)

        it("Manifest.create keeps only real paths in books_dirs", function()
            local Manifest = require("backup_manifest")
            local m = Manifest.create{ books_dirs = { "/lib", 0, "/other" } }
            assert.are.same({ "/lib", "/other" }, m.device.books_dirs)
            assert.are.equal("/lib", m.device.books_dir)
            assert.is_nil(Manifest.create{}.device.books_dirs)
        end)

        it("loads KOReader's SQLite binding under its real module name first", function()
            local real = { open = function() end }
            local fallback = { open = function() end }
            local orig_real, orig_fb = package.loaded["lua-ljsqlite3/init"], package.loaded["ljsqlite3"]
            package.loaded["lua-ljsqlite3/init"] = real
            package.loaded["ljsqlite3"] = fallback
            local got = ArchiverMgr.loadSqlite()
            package.loaded["lua-ljsqlite3/init"] = nil
            local got_fallback = ArchiverMgr.loadSqlite()
            package.loaded["lua-ljsqlite3/init"], package.loaded["ljsqlite3"] = orig_real, orig_fb
            assert.are.equal(real, got)
            assert.are.equal(fallback, got_fallback)
        end)

        it("gracefully fails when given invalid archive path", function()
            local ok, err = ArchiverMgr.createBackup{
                archive_path = nil,
            }
            assert.is_false(ok)
            assert.is_not_nil(err)
        end)

        it("streams dictionary files in chunks and reports progress", function()
            local data_dir = "/tmp/test_dict_chunk_data"
            os.execute("mkdir -p " .. data_dir .. "/data/dict")
            local dummy_dict_file = data_dir .. "/data/dict/large_stardict.dict.dz"
            local df = io.open(dummy_dict_file, "wb")
            if df then
                -- Write 200KB of dummy dictionary data (> 2 chunks of 64KB)
                local chunk_data = string.rep("D", 65536)
                df:write(chunk_data)
                df:write(chunk_data)
                df:write(chunk_data)
                df:close()
            end

            local dict_out = "/tmp/test_dict_backup.tar"
            local progress_calls = 0
            local last_bytes = 0

            local ok, res = ArchiverMgr.createBackup{
                archive_path = dict_out,
                format = "tar",
                backup_name = "test_dict_backup",
                data_dir = data_dir,
                components = { dictionaries = true },
                on_progress = function(curr_files, total_files, curr_bytes, total_bytes, path)
                    progress_calls = progress_calls + 1
                    last_bytes = curr_bytes
                end,
            }

            assert.is_true(ok)
            assert.is_true(progress_calls >= 3)
            assert.is_true(last_bytes >= 196608)

            os.remove(dict_out)
            os.execute("rm -rf " .. data_dir)
        end)

        it("aborts backup creation immediately when is_canceled returns true", function()
            local data_dir = "/tmp/test_cancel_data"
            os.execute("mkdir -p " .. data_dir .. "/data/dict")
            local dummy_dict_file = data_dir .. "/data/dict/large_stardict.dict.dz"
            local df = io.open(dummy_dict_file, "wb")
            if df then
                local chunk_data = string.rep("X", 65536)
                for i = 1, 5 do df:write(chunk_data) end
                df:close()
            end

            local cancel_out = "/tmp/test_cancel_backup.tar"
            local chunks_seen = 0

            local ok, res = ArchiverMgr.createBackup{
                archive_path = cancel_out,
                format = "tar",
                backup_name = "test_cancel_backup",
                data_dir = data_dir,
                components = { dictionaries = true },
                is_canceled = function()
                    return chunks_seen >= 2
                end,
                on_progress = function(curr_files, total_files, curr_bytes, total_bytes, path)
                    chunks_seen = chunks_seen + 1
                end,
            }

            assert.is_false(ok)
            assert.are.equal("canceled", res)

            -- Verify partial archive file is cleaned up from disk
            local f = io.open(cancel_out, "rb")
            assert.is_nil(f)

            os.execute("rm -rf " .. data_dir)
        end)
    end)

    describe("Native libarchive streaming writer", function()
        local orig_archiver = package.loaded["ffi/archiver"]
        local orig_ffi = package.loaded["ffi"]
        local test_file = "/tmp/test_native_stream.txt"
        local test_archive = "/tmp/test_native_archive.zip"

        after_each(function()
            package.loaded["ffi/archiver"] = orig_archiver
            package.loaded["ffi"] = orig_ffi
            package.loaded["backup_archiver"] = nil
            os.remove(test_file)
            os.remove(test_archive)
        end)

        it("calls archive_entry_set_mtime with exact C signature (3 arguments) and streams chunks", function()
            package.loaded["ffi"] = {
                gc = function(obj, finalizer) return obj end,
                string = tostring,
            }

            local f = io.open(test_file, "wb")
            local test_content = string.rep("0123456789abcdef", 5000) -- ~80KB (> 64KB chunk)
            f:write(test_content)
            f:close()

            local mtime_args_received = nil
            local data_chunks_received = {}
            local mock_libarchive = {
                AE_IFREG = 32768,
                ARCHIVE_OK = 0,
                archive_write_new = function() return { handle = 1 } end,
                archive_write_set_format_by_name = function(...) return 0 end,
                archive_write_open_filename = function(...) return 0 end,
                archive_free = function(...) end,
                archive_entry_new = function() return { id = "entry1" } end,
                archive_entry_set_pathname = function(entry, path) end,
                archive_entry_set_size = function(entry, sz) end,
                archive_entry_set_filetype = function(entry, ft) end,
                archive_entry_set_perm = function(entry, p) end,
                archive_entry_set_mtime = function(...)
                    local num_args = select("#", ...)
                    if num_args ~= 3 then
                        error("wrong number of arguments for function call")
                    end
                    local entry, mtime, ns = ...
                    mtime_args_received = { entry = entry, mtime = mtime, ns = ns }
                end,
                archive_write_header = function(arc, entry) return 0 end,
                archive_write_data = function(arc, chunk, len)
                    table.insert(data_chunks_received, chunk)
                    return len
                end,
                archive_entry_free = function(entry) end,
            }

            local mock_archiver = {
                Writer = {
                    new = function(self)
                        local o = { archive = { handle = 1 }, libarchive = mock_libarchive }
                        setmetatable(o, { __index = self })
                        return o
                    end,
                    open = function(self, fp, fmt)
                        -- Keep mock_libarchive in an upvalue so debug.getupvalue finds it
                        local _ = mock_libarchive
                        self.filepath = fp
                        return true
                    end,
                    close = function(self) return true end,
                    addFileFromMemory = function(self, p, c, m) return true end,
                },
                libarchive = mock_libarchive,
            }

            package.loaded["ffi/archiver"] = mock_archiver
            package.loaded["backup_archiver"] = nil
            local FreshArchiverMgr = require("backup_archiver")

            local writer = FreshArchiverMgr.createWriter(test_archive, "zip")
            assert.is_table(writer)
            assert.is_true(writer.native)

            local chunk_bytes = 0
            local ok, err = writer:addDisk("streamed.txt", test_file, 1700000000, function(sz)
                chunk_bytes = chunk_bytes + sz
            end)

            assert.is_true(ok)
            assert.is_nil(err)
            assert.is_not_nil(mtime_args_received)
            assert.are.equal(1700000000, mtime_args_received.mtime)
            assert.are.equal(0, mtime_args_received.ns)
            assert.is_true(#data_chunks_received >= 2)
            assert.are.equal(#test_content, chunk_bytes)

            writer:close()

            -- Verify subsequent call to createWriter reuses cached_libarchive without issue
            local writer2 = FreshArchiverMgr.createWriter(test_archive, "zip")
            assert.is_table(writer2)
            assert.is_true(writer2.native)
            local ok2 = writer2:addDisk("streamed2.txt", test_file)
            assert.is_true(ok2)
            writer2:close()
        end)
    end)

    describe("Reading progress and sidecars (.sdr) archiving", function()
        local test_out = "/tmp/test_reading_progress_backup.tar"
        local books_dir = "/tmp/test_books_env"
        local data_dir = "/tmp/test_data_env"

        before_each(function()
            os.execute("mkdir -p \"" .. books_dir .. "/Fiction/Dune.sdr\"")
            os.execute("mkdir -p \"" .. books_dir .. "/SciFi/Hyperion.sdr\"")
            os.execute("mkdir -p \"" .. books_dir .. "/.koreader\"")
            os.execute("mkdir -p \"" .. books_dir .. "/Android\"")
            os.execute("mkdir -p \"" .. data_dir .. "\"")

            local f1 = io.open(books_dir .. "/Fiction/Dune.sdr/metadata.epub.lua", "w")
            if f1 then f1:write("return { percent_finished = 0.75, bookmark = 42 }"); f1:close() end

            local f2 = io.open(books_dir .. "/SciFi/Hyperion.sdr/metadata.epub.lua", "w")
            if f2 then f2:write("return { percent_finished = 0.30 }"); f2:close() end

            -- File inside excluded folder (should NOT be collected)
            local f_ex = io.open(books_dir .. "/Android/fake.sdr_file", "w")
            if f_ex then f_ex:write("exclude me"); f_ex:close() end

            -- Create history.lua with a book outside books_dir
            local ext_sdr = "/tmp/test_ext_storage/Foundation.sdr"
            os.execute("mkdir -p \"" .. ext_sdr .. "\"")
            local f_ext = io.open(ext_sdr .. "/metadata.epub.lua", "w")
            if f_ext then f_ext:write("return { percent_finished = 0.99 }"); f_ext:close() end

            local hf = io.open(data_dir .. "/history.lua", "w")
            if hf then
                hf:write("return { { file = \"/tmp/test_ext_storage/Foundation.epub\", time = 1234567 } }")
                hf:close()
            end
        end)

        after_each(function()
            os.remove(test_out)
            os.execute("rm -rf \"" .. books_dir .. "\"")
            os.execute("rm -rf \"" .. data_dir .. "\"")
            os.execute("rm -rf /tmp/test_ext_storage")
        end)

        it("archives sidecars from books_dir and history.lua when DOCSETTINGS is selected", function()
            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_docsettings_backup",
                data_dir = data_dir,
                books_dir = books_dir,
                components = {
                    docsettings = true,
                    history = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            -- Relative sidecars under books_dir
            assert.is_not_nil(content:find("docsettings/sidecars/Fiction/Dune.sdr/metadata.epub.lua"))
            assert.is_not_nil(content:find("docsettings/sidecars/SciFi/Hyperion.sdr/metadata.epub.lua"))

            -- External sidecar from history.lua
            assert.is_not_nil(content:find("docsettings/sidecars_abs/tmp/test_ext_storage/Foundation.sdr/metadata.epub.lua"))

            -- Modern history.lua under history/
            assert.is_not_nil(content:find("history/history.lua"))

            -- Excluded folders must not be present
            assert.is_nil(content:find("Android"))
        end)

        it("archives sidecars across multiple book folders without path collisions", function()
            local books_dir_1 = "/tmp/test_books_root1"
            local books_dir_2 = "/tmp/test_books_root2"
            os.execute("mkdir -p \"" .. books_dir_1 .. "/Articles/Research.sdr\"")
            os.execute("mkdir -p \"" .. books_dir_2 .. "/Articles/Research.sdr\"")

            local f1 = io.open(books_dir_1 .. "/Articles/Research.sdr/metadata.epub.lua", "w")
            if f1 then f1:write("return { percent_finished = 0.50, note = 'from root 1' }"); f1:close() end

            local f2 = io.open(books_dir_2 .. "/Articles/Research.sdr/metadata.epub.lua", "w")
            if f2 then f2:write("return { percent_finished = 0.85, note = 'from root 2' }"); f2:close() end

            local multi_out = "/tmp/test_multi_books_backup.tar"
            local ok, res = ArchiverMgr.createBackup{
                archive_path = multi_out,
                format = "tar",
                backup_name = "test_multi_books_backup",
                data_dir = data_dir,
                books_dirs = { books_dir_1, books_dir_2 },
                components = {
                    docsettings = true,
                    history = false,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            local f = io.open(multi_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            -- Root 1 goes to docsettings/sidecars
            assert.is_not_nil(content:find("docsettings/sidecars/Articles/Research.sdr/metadata.epub.lua", 1, true))
            -- Root 2 goes to docsettings/sidecars_roots/2
            assert.is_not_nil(content:find("docsettings/sidecars_roots/2/Articles/Research.sdr/metadata.epub.lua", 1, true))

            -- Content from both sidecars must be present in archive
            assert.is_not_nil(content:find("from root 1", 1, true))
            assert.is_not_nil(content:find("from root 2", 1, true))

            os.remove(multi_out)
            os.execute("rm -rf \"" .. books_dir_1 .. "\"")
            os.execute("rm -rf \"" .. books_dir_2 .. "\"")
        end)

        it("de-duplicates nested book folders and resolves effective books dirs", function()
            local parent_dir = "/tmp/test_books_parent"
            local sub_dir = parent_dir .. "/subfolder"
            local standalone_dir = "/tmp/test_books_standalone"

            os.execute("mkdir -p \"" .. sub_dir .. "\"")
            os.execute("mkdir -p \"" .. standalone_dir .. "\"")

            local resolved = ArchiverMgr.getEffectiveBooksDirs({ parent_dir, sub_dir, standalone_dir })
            assert.is_table(resolved)
            assert.are.equal(2, #resolved)
            assert.are.equal(parent_dir, resolved[1])
            assert.are.equal(standalone_dir, resolved[2])

            -- Calling getEffectiveBooksDir returns the primary
            local primary = ArchiverMgr.getEffectiveBooksDir({ parent_dir, sub_dir })
            assert.are.equal(parent_dir, primary)

            os.execute("rm -rf \"" .. parent_dir .. "\"")
            os.execute("rm -rf \"" .. standalone_dir .. "\"")
        end)

        it("omits sidecars when DOCSETTINGS is false", function()
            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_no_docsettings",
                data_dir = data_dir,
                books_dir = books_dir,
                components = {
                    docsettings = false,
                    history = false,
                },
            }
            assert.is_true(ok)

            local f = io.open(test_out, "rb")
            local content = f:read("*all")
            f:close()

            assert.is_nil(content:find("docsettings/sidecars"))
            assert.is_nil(content:find("history/history.lua"))
        end)

        it("includes profiles.lua and gestures.lua when SETTINGS is true", function()
            local lfs = require("libs/libkoreader-lfs")
            local custom_data_dir = "/tmp/test_profiles_backup_data"
            os.execute("mkdir -p " .. custom_data_dir .. "/settings")

            local pf = io.open(custom_data_dir .. "/settings/profiles.lua", "w")
            if pf then
                pf:write("return { NightMode = { settings = { name = 'NightMode', qm_show = true } } }")
                pf:close()
            end

            local gf = io.open(custom_data_dir .. "/settings/gestures.lua", "w")
            if gf then
                gf:write("return { swipe_up = { action = 'profile_exec_NightMode' } }")
                gf:close()
            end

            local sf = io.open(custom_data_dir .. "/settings.reader.lua", "w")
            if sf then
                sf:write("return { profiles_autoexec = { onWake = { 'NightMode' } } }")
                sf:close()
            end

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_profiles_backup",
                data_dir = custom_data_dir,
                components = {
                    settings = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            assert.is_not_nil(content:find("settings/profiles.lua"))
            assert.is_not_nil(content:find("settings/gestures.lua"))
            assert.is_not_nil(content:find("settings/settings.reader.lua"))

            os.execute("rm -rf " .. custom_data_dir)
        end)

        it("includes user quickmenu.koplugin under plugins component", function()
            local lfs = require("libs/libkoreader-lfs")
            local custom_data_dir = "/tmp/test_qm_plugin_backup_data"
            os.execute("mkdir -p " .. custom_data_dir .. "/plugins/quickmenu.koplugin")

            local mf = io.open(custom_data_dir .. "/plugins/quickmenu.koplugin/main.lua", "w")
            if mf then
                mf:write("-- mock quickmenu plugin")
                mf:close()
            end

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_qm_plugin_backup",
                data_dir = custom_data_dir,
                components = {
                    plugins = true,
                },
            }
            assert.is_true(ok)
            assert.is_table(res)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            assert.is_not_nil(content:find("plugins/quickmenu.koplugin/main.lua"))

            os.execute("rm -rf " .. custom_data_dir)
        end)

        it("discovers available plugins, patches, fonts, and dictionaries", function()
            local test_dir = "/tmp/test_discovery_backup_data"
            os.execute("mkdir -p " .. test_dir .. "/plugins/myplugin.koplugin")
            os.execute("mkdir -p " .. test_dir .. "/plugins/statistics.koplugin") -- core plugin, should be skipped
            os.execute("mkdir -p " .. test_dir .. "/plugins/__MACOSX") -- mac junk, should be skipped
            os.execute("mkdir -p " .. test_dir .. "/plugins/Floating-Dictionary.koplugin-main") -- not a .koplugin, should be skipped
            os.execute("mkdir -p " .. test_dir .. "/patches")
            os.execute("mkdir -p " .. test_dir .. "/fonts")
            os.execute("mkdir -p " .. test_dir .. "/data/dict")
            os.execute("mkdir -p " .. test_dir .. "/dict/subfolder-dict")

            local pf = io.open(test_dir .. "/patches/1-mypatch.lua", "w")
            if pf then pf:write("patch") pf:close() end

            local ff = io.open(test_dir .. "/fonts/MyFont.ttf", "w")
            if ff then ff:write("font") ff:close() end

            local df = io.open(test_dir .. "/data/dict/stardict-test.ifo", "w")
            if df then df:write("dict") df:close() end

            local plugins = ArchiverMgr.getAvailablePlugins(test_dir)
            assert.are.equal(1, #plugins)
            assert.are.equal("myplugin.koplugin", plugins[1])

            local patches = ArchiverMgr.getAvailablePatches(test_dir)
            assert.are.equal(1, #patches)
            assert.are.equal("1-mypatch.lua", patches[1])

            local fonts = ArchiverMgr.getAvailableFonts(test_dir)
            assert.are.equal(1, #fonts)
            assert.are.equal("MyFont.ttf", fonts[1])

            local dicts = ArchiverMgr.getAvailableDictionaries(test_dir)
            assert.are.equal(2, #dicts)
            assert.are.equal("stardict-test.ifo", dicts[1])
            assert.are.equal("subfolder-dict", dicts[2])

            os.execute("rm -rf " .. test_dir)
        end)

        it("filters items selectively using selected_plugins, selected_patches, selected_fonts", function()
            local test_dir = "/tmp/test_selective_backup_data"
            os.execute("mkdir -p " .. test_dir .. "/plugins/pluginA.koplugin")
            os.execute("mkdir -p " .. test_dir .. "/plugins/pluginB.koplugin")
            os.execute("mkdir -p " .. test_dir .. "/patches")

            local p1 = io.open(test_dir .. "/plugins/pluginA.koplugin/main.lua", "w")
            if p1 then p1:write("pA") p1:close() end

            local p2 = io.open(test_dir .. "/plugins/pluginB.koplugin/main.lua", "w")
            if p2 then p2:write("pB") p2:close() end

            local pt1 = io.open(test_dir .. "/patches/1-patchA.lua", "w")
            if pt1 then pt1:write("ptA") pt1:close() end

            local pt2 = io.open(test_dir .. "/patches/2-patchB.lua", "w")
            if pt2 then pt2:write("ptB") pt2:close() end

            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_selective_backup",
                data_dir = test_dir,
                components = {
                    plugins = true,
                    patches = true,
                },
                selected_plugins = {
                    ["pluginA.koplugin"] = true,
                    ["pluginB.koplugin"] = false,
                },
                selected_patches = {
                    ["1-patchA.lua"] = false,
                    ["2-patchB.lua"] = true,
                },
            }
            assert.is_true(ok)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            -- pluginA should be included, pluginB excluded
            assert.is_not_nil(content:find("plugins/pluginA.koplugin/main.lua", 1, true))
            assert.is_nil(content:find("plugins/pluginB.koplugin/main.lua", 1, true))

            -- patchB should be included, patchA excluded
            assert.is_not_nil(content:find("patches/2-patchB.lua", 1, true))
            assert.is_nil(content:find("patches/1-patchA.lua", 1, true))

            os.execute("rm -rf " .. test_dir)
        end)

        it("includes patches installed after the selection was saved, unless saved as false", function()
            local test_dir = "/tmp/test_new_item_selection"
            os.execute("rm -rf " .. test_dir)
            os.execute("mkdir -p " .. test_dir .. "/patches")
            for _, name in ipairs({"1-old-on.lua", "2-old-off.lua", "3-new.lua"}) do
                local fh = io.open(test_dir .. "/patches/" .. name, "w")
                if fh then fh:write(name) fh:close() end
            end

            -- Saved before 3-new.lua existed: 1 on, 2 off
            local ok, res = ArchiverMgr.createBackup{
                archive_path = test_out,
                format = "tar",
                backup_name = "test_new_item_selection",
                data_dir = test_dir,
                components = { patches = true },
                selected_patches = {
                    ["1-old-on.lua"] = true,
                    ["2-old-off.lua"] = false,
                },
            }
            assert.is_true(ok)

            local f = io.open(test_out, "rb")
            assert.is_not_nil(f)
            local content = f:read("*all")
            f:close()

            assert.is_not_nil(content:find("patches/1-old-on.lua", 1, true))
            assert.is_nil(content:find("patches/2-old-off.lua", 1, true))
            assert.is_not_nil(content:find("patches/3-new.lua", 1, true))

            os.execute("rm -rf " .. test_dir)
        end)

        it("resolveSelection marks new items on and keeps explicit false", function()
            assert.is_nil(ArchiverMgr.resolveSelection(nil, {"a", "b"}))

            local sel = ArchiverMgr.resolveSelection({ a = false, gone = true }, {"a", "b"})
            assert.is_false(sel.a)
            assert.is_true(sel.b)
            assert.is_nil(sel.gone)
        end)

        it("filters out non-font files like README.md in getAvailableFonts", function()
            local test_dir = "/tmp/test_font_scan_dir"
            os.execute("mkdir -p " .. test_dir .. "/fonts/fontFamilyDir")
            local f1 = io.open(test_dir .. "/fonts/Custom-Font.ttf", "w")
            if f1 then f1:write("ttf"); f1:close() end
            local f2 = io.open(test_dir .. "/fonts/Other-Font.otf", "w")
            if f2 then f2:write("otf"); f2:close() end
            local f3 = io.open(test_dir .. "/fonts/README.md", "w")
            if f3 then f3:write("readme"); f3:close() end
            local f4 = io.open(test_dir .. "/fonts/notes.txt", "w")
            if f4 then f4:write("notes"); f4:close() end

            local fonts = ArchiverMgr.getAvailableFonts(test_dir)
            assert.is_table(fonts)
            assert.are.equal(3, #fonts)
            assert.are.equal("Custom-Font.ttf", fonts[1])
            assert.are.equal("Other-Font.otf", fonts[2])
            assert.are.equal("fontFamilyDir", fonts[3])

            os.execute("rm -rf " .. test_dir)
        end)
    end)

    describe("Book files backup and USTAR format", function()
        it("handles POSIX USTAR 255-char paths with split prefix and name", function()
            local test_tar = "/tmp/test_ustar_longpath.tar"
            os.remove(test_tar)

            local writer = ArchiverMgr.TarWriter:new()
            assert.is_not_nil(writer)
            local ok, open_err = writer:open(test_tar)
            assert.is_true(ok, open_err)

            local long_dir = "books/primary/very_long_author_name_directory_exceeding_standard_tar_limits_for_nested_collections"
            local long_file = "extraordinarily_long_ebook_title_volume_one_complete_annotated_edition.epub"
            local full_path = long_dir .. "/" .. long_file
            assert.is_true(#full_path > 100)
            assert.is_true(#full_path < 256)

            local content = "dummy-epub-binary-stream-data-for-ustar-testing"
            local add_ok, add_err = writer:addFileFromMemory(full_path, content)
            assert.is_true(add_ok, add_err)
            writer:close()

            local reader = ArchiverMgr.TarReader:new()
            assert.is_not_nil(reader)
            local r_ok, r_err = reader:open(test_tar)
            assert.is_true(r_ok, r_err)
            local entries = reader.entries
            assert.are.equal(1, #entries)
            assert.are.equal(full_path, entries[1].path)

            local extracted_content = reader:extractToMemory(full_path)
            assert.are.equal(content, extracted_content)
            reader:close()
            os.remove(test_tar)
        end)

        it("correctly identifies book formats and precompression status", function()
            assert.is_true(ArchiverMgr.isBookFile("/path/to/book.epub"))
            assert.is_true(ArchiverMgr.isBookFile("/path/to/book.PDF"))
            assert.is_true(ArchiverMgr.isBookFile("/path/to/book.cbz"))
            assert.is_true(ArchiverMgr.isBookFile("/path/to/book.fb2"))
            assert.is_false(ArchiverMgr.isBookFile("/path/to/book.txt.bak"))
            assert.is_false(ArchiverMgr.isBookFile("/path/to/book.lua"))

            assert.is_true(ArchiverMgr.isPrecompressedBook("book.epub"))
            assert.is_true(ArchiverMgr.isPrecompressedBook("book.cbz"))
            assert.is_true(ArchiverMgr.isPrecompressedBook("book.pdf"))
            assert.is_false(ArchiverMgr.isPrecompressedBook("book.fb2"))
            assert.is_false(ArchiverMgr.isPrecompressedBook("book.txt"))
        end)

        it("filters out finished and abandoned books based on SDR metadata", function()
            local test_dir = "/tmp/test_in_progress_scan"
            os.execute("rm -rf " .. test_dir)
            os.execute("mkdir -p " .. test_dir .. "/book1.sdr")
            os.execute("mkdir -p " .. test_dir .. "/book2.sdr")
            os.execute("mkdir -p " .. test_dir .. "/book3.sdr")

            -- book1: reading / in progress
            local f1 = io.open(test_dir .. "/book1.epub", "w")
            if f1 then f1:write("book1"); f1:close() end
            local m1 = io.open(test_dir .. "/book1.sdr/metadata.epub.lua", "w")
            if m1 then
                m1:write("return { [\"summary\"] = { [\"status\"] = \"reading\", [\"percent_finished\"] = 0.42 } }")
                m1:close()
            end

            -- book2: complete
            local f2 = io.open(test_dir .. "/book2.epub", "w")
            if f2 then f2:write("book2"); f2:close() end
            local m2 = io.open(test_dir .. "/book2.sdr/metadata.epub.lua", "w")
            if m2 then
                m2:write("return { [\"summary\"] = { [\"status\"] = \"complete\", [\"percent_finished\"] = 1.0 } }")
                m2:close()
            end

            -- book3: abandoned
            local f3 = io.open(test_dir .. "/book3.pdf", "w")
            if f3 then f3:write("book3"); f3:close() end
            local m3 = io.open(test_dir .. "/book3.sdr/metadata.pdf.lua", "w")
            if m3 then
                m3:write("return { [\"summary\"] = { [\"status\"] = \"abandoned\", [\"percent_finished\"] = 0.1 } }")
                m3:close()
            end

            -- book4: unread in SDR, but recorded in reading history
            local f4 = io.open(test_dir .. "/book4.epub", "w")
            if f4 then f4:write("book4"); f4:close() end
            local hf = io.open(test_dir .. "/history.lua", "w")
            if hf then
                hf:write("return { { [\"file\"] = \"" .. test_dir .. "/book4.epub\" } }")
                hf:close()
            end

            assert.is_false(ArchiverMgr.isBookFinishedOrAbandoned(test_dir .. "/book1.sdr"))
            assert.is_true(ArchiverMgr.isBookFinishedOrAbandoned(test_dir .. "/book2.sdr"))
            assert.is_true(ArchiverMgr.isBookFinishedOrAbandoned(test_dir .. "/book3.sdr"))
            assert.is_false(ArchiverMgr.isBookFinishedOrAbandoned(test_dir .. "/book4.sdr"))

            local scanned = ArchiverMgr.scanInProgressBooks(test_dir, { test_dir })
            assert.are.equal(2, #scanned) -- book1 (reading SDR) and book4 (active in history)
            local basenames = {}
            for _, b in ipairs(scanned) do
                table.insert(basenames, b.disk_path:match("([^/]+)$"))
            end
            table.sort(basenames)
            assert.are.same({ "book1.epub", "book4.epub" }, basenames)

            os.execute("rm -rf " .. test_dir)
        end)

        it("records books_summary in manifest when BOOKS component is archived", function()
            local test_dir = "/tmp/test_books_archive_create"
            os.execute("rm -rf " .. test_dir)
            os.execute("mkdir -p " .. test_dir .. "/books")
            os.execute("mkdir -p " .. test_dir .. "/dest")

            local book_path = test_dir .. "/books/sample.epub"
            local fb = io.open(book_path, "w")
            if fb then fb:write(string.rep("A", 1024)); fb:close() end

            local archive_out = test_dir .. "/dest/backup_books_test.tar"
            local ok, err = ArchiverMgr.createBackup{
                archive_path = archive_out,
                format = "tar",
                components = {
                    [Constants.COMPONENTS.SETTINGS] = false,
                    [Constants.COMPONENTS.PLUGINS] = false,
                    [Constants.COMPONENTS.BOOKS] = true,
                },
                book_mode = "all",
                books_dirs = { test_dir .. "/books" },
            }
            assert.is_true(ok, err)

            local mf, mf_err = ArchiverMgr.readManifest(archive_out)
            assert.is_not_nil(mf, mf_err)
            assert.is_not_nil(mf.books_summary)
            assert.are.equal(1, mf.books_summary.count)
            assert.are.equal(1024, mf.books_summary.total_size)

            os.execute("rm -rf " .. test_dir)
        end)
    end)

    describe("Selected Subfolders book mode (issue #25)", function()
        local test_dir = "/tmp/test_selected_book_folders"
        local lib = test_dir .. "/storage/library"
        local lib2 = test_dir .. "/storage/second"

        local function writeFile(path)
            local f = assert(io.open(path, "w"))
            f:write("book")
            f:close()
        end

        before_each(function()
            os.execute("rm -rf " .. test_dir)
            os.execute("mkdir -p " .. lib .. "/Fiction/SciFi " .. lib .. "/Fiction2 " .. lib2 .. "/Comics " .. test_dir .. "/dest")
            writeFile(lib .. "/top.epub")
            writeFile(lib .. "/Fiction/novel.epub")
            writeFile(lib .. "/Fiction/SciFi/space.epub")
            writeFile(lib .. "/Fiction2/other.epub")
            writeFile(lib2 .. "/Comics/comic.cbz")
        end)

        after_each(function()
            os.execute("rm -rf " .. test_dir)
        end)

        local function pathsFor(selected, books_dirs)
            local summary = ArchiverMgr.getBooksSummary(test_dir, books_dirs or { lib }, nil, {
                book_mode = Constants.BOOK_BACKUP_MODES.FOLDERS,
                selected_folders = selected,
            })
            local paths = {}
            for _, f in ipairs(summary.files) do table.insert(paths, f.archive_path) end
            table.sort(paths)
            return paths
        end

        local fiction = {
            "books/primary/Fiction/SciFi/space.epub",
            "books/primary/Fiction/novel.epub",
        }
        local everything = {
            "books/primary/Fiction/SciFi/space.epub",
            "books/primary/Fiction/novel.epub",
            "books/primary/Fiction2/other.epub",
            "books/primary/top.epub",
        }

        it("matches the full paths saved by the folder picker", function()
            assert.are.same(fiction, pathsFor({ [lib .. "/Fiction"] = true }))
        end)

        it("matches paths relative to the library root", function()
            assert.are.same(fiction, pathsFor({ Fiction = true }))
        end)

        it("includes only the selected nested folder", function()
            assert.are.same({ "books/primary/Fiction/SciFi/space.epub" },
                pathsFor({ [lib .. "/Fiction/SciFi"] = true }))
        end)

        it("includes only direct books when the library root is selected", function()
            assert.are.same({ "books/primary/top.epub" }, pathsFor({ [lib] = true }))
        end)

        it("includes the whole library when a parent of the root is selected", function()
            assert.are.same(everything, pathsFor({ [test_dir .. "/storage"] = true }))
            assert.are.same(everything, pathsFor({ ["/"] = true }))
        end)

        it("matches folders in a second library root", function()
            assert.are.same({ "books/roots/2/Comics/comic.cbz" },
                pathsFor({ [lib2 .. "/Comics"] = true }, { lib, lib2 }))
        end)

        it("tolerates trailing slashes on the root and the selection", function()
            assert.are.same(fiction, pathsFor({ [lib .. "/Fiction/"] = true }, { lib .. "/" }))
        end)

        it("includes nothing for an empty or unmatched selection", function()
            assert.are.same({}, pathsFor({}))
            assert.are.same({}, pathsFor({ [lib .. "/Fiction"] = false }))
            assert.are.same({}, pathsFor({ [test_dir .. "/elsewhere"] = true }))
        end)

        it("writes the selected books into the archive", function()
            local archive_out = test_dir .. "/dest/backup.tar"
            local ok, err = ArchiverMgr.createBackup{
                archive_path = archive_out,
                format = "tar",
                data_dir = test_dir,
                components = { [Constants.COMPONENTS.BOOKS] = true },
                book_mode = Constants.BOOK_BACKUP_MODES.FOLDERS,
                selected_folders = { [lib .. "/Fiction"] = true },
                books_dirs = { lib },
            }
            assert.is_true(ok, err)

            local reader = ArchiverMgr.TarReader:new()
            assert.is_true(reader:open(archive_out))
            local books = {}
            for _, e in ipairs(reader.entries) do
                if e.path:match("^books/") then table.insert(books, e.path) end
            end
            reader:close()
            table.sort(books)
            assert.are.same(fiction, books)

            local mf = ArchiverMgr.readManifest(archive_out)
            assert.are.equal(2, mf.books_summary.count)
        end)
    end)
end)
