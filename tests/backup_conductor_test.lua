--[[--
backup_conductor_test.lua
Unit tests for Storefront Memory Conductor integration (Level 1 & Level 2).
--]]

require("tests/spec_helper")

local UIManager = require("ui/uimanager")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local BackupConductor = require("backup_conductor")
local BackupUI = require("backup_ui")
local BackupScheduler = require("backup_scheduler")
local ArchiverMgr = require("backup_archiver")
local RestoreEngine = require("backup_restore")
local Cloud = require("backup_cloud")
local OAuth = require("backup_cloud_oauth")
local Localization = require("localization_backup")
local Constants = require("backup_constants")

describe("BackupConductor & Memory Conductor Integration", function()
    local orig_conductor
    local orig_show
    local orig_close
    local orig_scheduleIn
    local orig_unschedule
    local orig_isWidgetShown

    before_each(function()
        orig_conductor = package.loaded["storefront_conductor"]
        orig_show = UIManager.show
        orig_close = UIManager.close
        orig_scheduleIn = UIManager.scheduleIn
        orig_unschedule = UIManager.unschedule
        orig_isWidgetShown = UIManager.isWidgetShown

        package.loaded["storefront_conductor"] = nil
        BackupConductor._resetForTests()
        UIManager.show = function() end
        UIManager.close = function() end
        UIManager.isWidgetShown = nil
    end)

    after_each(function()
        package.loaded["storefront_conductor"] = orig_conductor
        UIManager.show = orig_show
        UIManager.close = orig_close
        UIManager.scheduleIn = orig_scheduleIn
        UIManager.unschedule = orig_unschedule
        UIManager.isWidgetShown = orig_isWidgetShown
        BackupConductor._resetForTests()
        BackupScheduler.cancelGracePeriodTimer()
    end)

    describe("Standalone fallback (Storefront absent)", function()
        it("runs requestSlot directly and handles onMemoryReclaim without errors", function()
            local ran = false
            local done_type = nil
            BackupConductor.requestSlot({
                task = "test_standalone",
                priority = "foreground",
                cleanup_gc = true,
                run = function(done)
                    ran = true
                    done_type = type(done)
                    done()
                    done() -- idempotent
                end,
            })

            assert.is_true(ran)
            assert.are.equal("function", done_type)
            assert.is_false(BackupConductor.isForeground())

            package.loaded["main"] = nil
            local Backup = require("main")
            local inst = Backup:new{ ui = { menu = { registerToMainMenu = function() end } } }
            assert.is_false(inst:onMemoryReclaim("soft"))
            assert.is_false(inst:onMemoryReclaim("critical"))
            BackupConductor.prepareForSubProcess()
        end)
    end)

    describe("Delayed load-order registration", function()
        it("registers with storefront_conductor on onReaderReady when Storefront loads after Backup:init", function()
            local registered_profiles = {}
            package.loaded["main"] = nil
            local Backup = require("main")

            -- Storefront not loaded yet during init()
            local inst = Backup:new{ ui = { menu = { registerToMainMenu = function() end } } }
            assert.are.equal(0, #registered_profiles)

            -- Storefront loads afterwards
            package.loaded["storefront_conductor"] = {
                registerPlugin = function(opts)
                    table.insert(registered_profiles, opts)
                end,
            }

            inst:onReaderReady()
            assert.are.equal(1, #registered_profiles)
            assert.are.equal("backup", registered_profiles[1].plugin)
            assert.is_function(registered_profiles[1].is_foreground)
            assert.is_function(registered_profiles[1].on_reclaim)
            assert.is_function(registered_profiles[1].on_cancel_bg)

            -- Calling onReaderReady again should not double-register
            inst:onReaderReady()
            assert.are.equal(1, #registered_profiles)
        end)
    end)

    describe("Two-tier MemoryReclaim cache eviction", function()
        it("clears soft caches on 'soft' while preserving Localization, and clears Localization on 'critical'", function()
            -- Warm caches
            local s = BackupUI.getPluginSettings()
            s._test_marker = "cached"
            Localization:ensureInit()
            Localization.translations["_test_key"] = "cached_translation"

            -- Level 1 soft reclaim
            local cont = BackupConductor.reclaimCaches("soft")
            assert.is_true(cont)
            -- Settings cache was reset (new table on next getPluginSettings)
            assert.is_nil(BackupUI.getPluginSettings()._test_marker)
            -- Localization preserved on soft reclaim
            assert.are.equal("cached_translation", Localization.translations["_test_key"])

            -- Level 2 critical reclaim
            local cont_crit = BackupConductor.reclaimCaches("critical")
            assert.is_true(cont_crit)
            assert.is_nil(Localization.translations["_test_key"])
            assert.is_false(Localization.initialized)

            -- Translating a string transparently re-initializes Localization
            local _ = Localization:getHelper()
            assert.is_string(_("Create Backup"))
            assert.is_true(Localization.initialized)
        end)

        it("skips cache eviction while Backup owns a foreground widget", function()
            local s = BackupUI.getPluginSettings()
            s._test_marker = "keep_me"

            local fake_widget = { name = "backup_dialog" }
            BackupConductor.trackWidget(fake_widget)
            assert.is_true(BackupConductor.isForeground())

            local evicted = BackupConductor.reclaimCaches("critical")
            assert.is_false(evicted)
            assert.are.equal("keep_me", BackupUI.getPluginSettings()._test_marker)

            BackupConductor.untrackWidget(fake_widget)
            assert.is_false(BackupConductor.isForeground())
        end)

        it("auto-prunes stale widgets via UIManager:isWidgetShown", function()
            local fake_widget = { name = "closed_externally" }
            local shown = true
            UIManager.isWidgetShown = function(self, w)
                return w == fake_widget and shown
            end

            BackupConductor.trackWidget(fake_widget)
            assert.is_true(BackupConductor.isForeground())

            shown = false
            assert.is_false(BackupConductor.isForeground())
        end)
    end)

    describe("Scheduled reminder Conductor supervision", function()
        it("requests idle_bg slot with dedupe_key and reschedules 300s on low_memory rejection", function()
            local scheduled = {}
            UIManager.scheduleIn = function(self, delay, action)
                table.insert(scheduled, { delay = delay, action = action })
            end

            local slot_requests = {}
            package.loaded["storefront_conductor"] = {
                registerPlugin = function() end,
                requestSlot = function(opts)
                    table.insert(slot_requests, opts)
                    if opts.on_rejected then
                        opts.on_rejected("low_memory")
                    end
                end,
            }

            local s = BackupUI.getPluginSettings()
            s.auto_backup_enabled = true
            s.auto_backup_grace_period = 150
            s.auto_backup_last_time = 0
            s.auto_backup_snoozed_until = nil

            BackupScheduler.startGracePeriodTimer()
            assert.are.equal(1, #scheduled)
            assert.are.equal(150, scheduled[1].delay)

            -- Trigger grace timer callback
            scheduled[1].action()
            assert.are.equal(1, #slot_requests)
            assert.are.equal("scheduled_reminder_check", slot_requests[1].task)
            assert.are.equal("idle_bg", slot_requests[1].priority)
            assert.are.equal("backup:scheduled_reminder", slot_requests[1].dedupe_key)

            -- Low memory rejection should have deferred by 300s
            assert.are.equal(2, #scheduled)
            assert.are.equal(300, scheduled[2].delay)
        end)
    end)

    describe("Foreground slot chaining & non-cancelable restore guard", function()
        it("releases create_backup slot before requesting cloud_upload, and cloud_upload before cloud_prune_remote", function()
            local slot_events = {}
            package.loaded["storefront_conductor"] = {
                registerPlugin = function() end,
                requestSlot = function(opts)
                    table.insert(slot_events, { event = "start", task = opts.task, priority = opts.priority })
                    opts.run(function()
                        table.insert(slot_events, { event = "done", task = opts.task })
                    end)
                end,
            }

            local orig_isConfigured = Cloud.isConfigured
            local orig_createBackup = ArchiverMgr.createBackup
            local orig_upload = Cloud.upload
            local orig_driver = Cloud.getDriver
            local orig_prune = Cloud.pruneRemote
            local orig_button_new = ButtonDialog.new

            local last_dialog = nil
            ButtonDialog.new = function(self, args)
                local d = orig_button_new(self, args)
                last_dialog = d
                return d
            end

            local s = BackupUI.getPluginSettings()
            s.cloud_provider = Constants.CLOUD_PROVIDERS.WEBDAV
            s.upload_to_cloud = true
            s.retention_limit = 5
            s.cloud_prune_remote = true

            Cloud.isConfigured = function() return true end
            ArchiverMgr.createBackup = function(opts)
                return true, { archive_path = opts.archive_path, file_count = 3, size = 512 }
            end
            local mock_driver = {
                upload = function(path, creds, cb)
                    cb(true, "uploaded")
                end,
            }
            Cloud.getDriver = function() return mock_driver end
            Cloud.pruneRemote = function(limit, cb)
                cb(true, 1)
            end

            BackupUI.showCreateDialog()
            local action_btn = nil
            for _, row in ipairs(last_dialog.buttons) do
                for _, btn in ipairs(row) do
                    if btn.text == "Create & Upload" then action_btn = btn end
                end
            end
            assert.is_not_nil(action_btn)
            action_btn.callback()

            -- Expected sequence:
            -- create_backup start -> create_backup done -> cloud_upload start -> cloud_upload done -> cloud_prune_remote start -> cloud_prune_remote done
            assert.are.equal(6, #slot_events)
            assert.are.same({ event = "start", task = "create_backup", priority = "foreground" }, slot_events[1])
            assert.are.same({ event = "done", task = "create_backup" }, slot_events[2])
            assert.are.same({ event = "start", task = "cloud_upload", priority = "foreground" }, slot_events[3])
            assert.are.same({ event = "done", task = "cloud_upload" }, slot_events[4])
            assert.are.same({ event = "start", task = "cloud_prune_remote", priority = "interactive_bg" }, slot_events[5])
            assert.are.same({ event = "done", task = "cloud_prune_remote" }, slot_events[6])

            Cloud.isConfigured = orig_isConfigured
            ArchiverMgr.createBackup = orig_createBackup
            Cloud.upload = orig_upload
            Cloud.getDriver = orig_driver
            Cloud.pruneRemote = orig_prune
            ButtonDialog.new = orig_button_new
        end)

        it("does not abort restore once Applying changes phase disables cancellation", function()
            local captured_slot = nil
            package.loaded["storefront_conductor"] = {
                registerPlugin = function() end,
                requestSlot = function(opts)
                    captured_slot = opts
                    -- Simulate restore execution where on_applying_phase fires and then Conductor attempts cancel()
                    opts.run(function() end)
                end,
            }

            local orig_inspect = RestoreEngine.inspectArchive
            local orig_execute = RestoreEngine.executeRestore
            local orig_confirm_new = ConfirmBox.new
            local orig_button_new = ButtonDialog.new

            RestoreEngine.inspectArchive = function()
                return {
                    manifest = { backup_name = "test", components = { settings = true } },
                    is_same_device = true,
                    components = { settings = true },
                }
            end

            local cancel_during_apply_result = nil
            RestoreEngine.executeRestore = function(path, opts)
                -- Initially cancelable
                assert.is_false(opts.is_canceled())
                -- Enter applying phase
                opts.on_applying_phase()
                -- Conductor preemption attempts cancel()
                captured_slot.cancel()
                cancel_during_apply_result = opts.is_canceled()
                return true, "ok", {}
            end

            local last_dialog = nil
            ButtonDialog.new = function(self, args)
                local d = orig_button_new(self, args)
                last_dialog = d
                return d
            end

            local last_confirm = nil
            ConfirmBox.new = function(self, args)
                local c = orig_confirm_new(self, args)
                last_confirm = c
                return c
            end

            BackupUI.showArchiveDetailSheet("/tmp/fake.zip")
            local restore_btn = nil
            for _, row in ipairs(last_dialog.buttons) do
                for _, btn in ipairs(row) do
                    if btn.text == "Restore Backup" then restore_btn = btn end
                end
            end
            assert.is_not_nil(restore_btn)
            restore_btn.callback()
            assert.is_not_nil(last_confirm)
            last_confirm.ok_callback()

            assert.is_false(cancel_during_apply_result)

            RestoreEngine.inspectArchive = orig_inspect
            RestoreEngine.executeRestore = orig_execute
            ConfirmBox.new = orig_confirm_new
            ButtonDialog.new = orig_button_new
        end)
    end)

    describe("Slot bookkeeping survives cancellation and errors", function()
        -- Minimal Conductor that records the task so tests can cancel it mid-flight
        local captured
        local function installFakeConductor()
            captured = nil
            package.loaded["storefront_conductor"] = {
                registerPlugin = function() end,
                requestSlot = function(slot_opts)
                    captured = slot_opts
                    local ok = pcall(slot_opts.run, function() captured.conductor_done = true end)
                    captured.run_ok = ok
                    return { id = 1, cancel = function() end }
                end,
            }
        end

        it("releases its active-task count when the Conductor cancels a running slot", function()
            installFakeConductor()
            local user_cancel_called = false
            BackupConductor.requestSlot({
                task = "cloud_prune_remote",
                priority = "interactive_bg",
                cancel = function() user_cancel_called = true end,
                run = function(done) end, -- never finishes on its own (e.g. hung network call)
            })
            -- busy: caches must not be reclaimed
            assert.is_false(BackupConductor.reclaimCaches("soft"))

            -- Conductor lease expiry / suspend cancels the task
            captured.cancel()
            assert.is_true(user_cancel_called)
            assert.is_true(BackupConductor.reclaimCaches("soft"))
        end)

        it("releases a foreground slot whose run function throws", function()
            installFakeConductor()
            BackupConductor.requestSlot({
                task = "create_backup",
                priority = "foreground",
                run = function() error("boom") end,
            })
            assert.is_false(captured.run_ok)
            assert.is_true(captured.conductor_done)
            assert.is_false(BackupConductor.isForeground())
            assert.is_true(BackupConductor.reclaimCaches("soft"))
        end)

        it("ignores a late done() after cancellation without double-decrementing", function()
            installFakeConductor()
            local saved_done
            BackupConductor.requestSlot({
                task = "a", priority = "foreground",
                run = function(done) saved_done = done end,
            })
            local first = captured
            BackupConductor.requestSlot({
                task = "b", priority = "foreground",
                run = function(done) end,
            })
            first.cancel()
            saved_done()
            saved_done()
            -- task "b" is still running, so Backup must still report foreground
            assert.is_true(BackupConductor.isForeground())
        end)

        it("cancelling a remote prune does not cancel the auto-backup grace timer", function()
            local cancelled_timer = false
            local orig_cancel = BackupScheduler.cancelGracePeriodTimer
            BackupScheduler.cancelGracePeriodTimer = function() cancelled_timer = true end
            BackupConductor.resetBgPruneCancel()
            BackupConductor.cancelBgPrune()
            BackupScheduler.cancelGracePeriodTimer = orig_cancel
            assert.is_true(BackupConductor.isBgPruneCanceled())
            assert.is_false(cancelled_timer)
        end)

        it("keeps the reminder timer when the Conductor stops only one job", function()
            local cancels = 0
            local orig_cancel = BackupScheduler.cancelGracePeriodTimer
            BackupScheduler.cancelGracePeriodTimer = function() cancels = cancels + 1 end
            for _, reason in ipairs({ "low_memory", "lease_expired", "preempted" }) do
                BackupConductor.resetBgPruneCancel()
                BackupConductor.cancelBackgroundWork(reason)
                assert.is_true(BackupConductor.isBgPruneCanceled())
            end
            assert.are.equal(0, cancels)
            BackupConductor.cancelBackgroundWork("suspend")
            BackupConductor.cancelBackgroundWork() -- Backup's own suspend/close, or an older Storefront
            BackupScheduler.cancelGracePeriodTimer = orig_cancel
            assert.are.equal(2, cancels)
        end)

        it("prefers the Conductor's debounced stabilizeBeforeFork before subprocesses", function()
            local stabilized_for
            package.loaded["storefront_conductor"] = {
                stabilizeBeforeFork = function(plugin) stabilized_for = plugin end,
                getMemoryStatus = function() error("should not be called") end,
            }
            BackupConductor.prepareForSubProcess()
            assert.are.equal("backup", stabilized_for)
        end)
    end)
end)
