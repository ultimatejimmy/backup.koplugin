--[[--
backup_conductor.lua
Zero-dependency bridge to Storefront's Memory Conductor (storefront_conductor).
Provides lazy load-order-safe registration, foreground UI/task tracking,
two-tier cache eviction, priority slot supervision, and pre-fork heap stabilization.
--]]

local BackupConductor = {}

local _registered = false
local _probed_post_init = false
local _active_tasks = 0
local _active_fg_tasks = 0
local _bg_prune_canceled = false
local _tracked_widgets = setmetatable({}, { __mode = "k" })

--- Resolves storefront_conductor lazily without creating a hard dependency.
-- Checks package.loaded first; only probes require() when allow_probe is true
-- and we have not already confirmed its absence post-init.
function BackupConductor.getConductor(allow_probe)
    local loaded = package.loaded["storefront_conductor"]
    if type(loaded) == "table" then
        return loaded
    end
    if not allow_probe or _probed_post_init then
        return nil
    end
    local ok, mod = pcall(require, "storefront_conductor")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

--- Tracks an active foreground Backup widget/dialog.
function BackupConductor.trackWidget(widget)
    if widget ~= nil then
        _tracked_widgets[widget] = true
    end
end

--- Untracks a closed Backup widget/dialog.
function BackupConductor.untrackWidget(widget)
    if widget ~= nil then
        _tracked_widgets[widget] = nil
    end
end

--- Returns true if Backup currently owns an active foreground window or task.
function BackupConductor.isForeground()
    if _active_fg_tasks > 0 then
        return true
    end

    local ui_mod = package.loaded["ui/uimanager"]
    local has_shown_check = ui_mod and type(ui_mod.isWidgetShown) == "function"

    for w, _ in pairs(_tracked_widgets) do
        if has_shown_check then
            local ok_shown, is_shown = pcall(ui_mod.isWidgetShown, ui_mod, w)
            if ok_shown and not is_shown then
                _tracked_widgets[w] = nil
            else
                return true
            end
        else
            return true
        end
    end

    local sched = package.loaded["backup_scheduler"]
    if sched and type(sched.hasActiveDialog) == "function" and sched.hasActiveDialog() then
        return true
    end

    return false
end

--- Reclaims in-memory caches when Backup is idle.
-- @param level string: "soft" or "critical"
-- @return boolean: true if caches were reclaimed, false if skipped (foreground/busy)
function BackupConductor.reclaimCaches(level)
    if BackupConductor.isForeground() or _active_tasks > 0 then
        return false
    end

    local ui_mod = package.loaded["backup_ui"]
    if ui_mod and type(ui_mod._resetSettingsCache) == "function" then
        pcall(ui_mod._resetSettingsCache)
    end

    local cloud_mod = package.loaded["backup_cloud"]
    if cloud_mod and type(cloud_mod.clearMemoryCaches) == "function" then
        pcall(cloud_mod.clearMemoryCaches)
    end

    local oauth_mod = package.loaded["backup_cloud_oauth"]
    if oauth_mod and type(oauth_mod.clearMemoryCache) == "function" then
        pcall(oauth_mod.clearMemoryCache)
    end

    local gdrive_mod = package.loaded["backup_cloud_gdrive"]
    if gdrive_mod and type(gdrive_mod.clearFolderCache) == "function" then
        pcall(gdrive_mod.clearFolderCache)
    end

    local onedrive_mod = package.loaded["backup_cloud_onedrive"]
    if onedrive_mod and type(onedrive_mod.clearFolderCache) == "function" then
        pcall(onedrive_mod.clearFolderCache)
    end

    local beam_mod = package.loaded["backup_beam"]
    if beam_mod and type(beam_mod.clearMemoryCaches) == "function" then
        pcall(beam_mod.clearMemoryCaches)
    end

    if level == "critical" then
        local loc_mod = package.loaded["localization_backup"]
        if loc_mod and type(loc_mod.evictCache) == "function" then
            pcall(loc_mod.evictCache, loc_mod)
        end
        if ui_mod and type(ui_mod._clearAssetCache) == "function" then
            pcall(ui_mod._clearAssetCache)
        end
        local fp_mod = package.loaded["backup_folder_picker"]
        if fp_mod and type(fp_mod._clearAssetCache) == "function" then
            pcall(fp_mod._clearAssetCache)
        end
    end

    return true
end

--- Cancels pending background timers and background cloud operations.
-- @param reason string|nil: why the Conductor stopped a job (Conductor API 3). Nil when
--   called by Backup itself (suspend, close) or by an older Storefront.
function BackupConductor.cancelBackgroundWork(reason)
    _bg_prune_canceled = true
    -- Only one job was stopped for "low_memory", "lease_expired" or "preempted":
    -- keep the scheduled-backup reminder timer, which nothing would re-arm.
    if reason ~= nil and reason ~= "suspend" then
        return
    end
    local sched = package.loaded["backup_scheduler"]
    if sched and type(sched.cancelGracePeriodTimer) == "function" then
        pcall(sched.cancelGracePeriodTimer)
    end
end

--- Stops an in-flight remote prune without touching other background work.
function BackupConductor.cancelBgPrune()
    _bg_prune_canceled = true
end

--- Resets or queries background prune cancellation state.
function BackupConductor.resetBgPruneCancel()
    _bg_prune_canceled = false
end

function BackupConductor.isBgPruneCanceled()
    return _bg_prune_canceled == true
end

--- Registers Backup's persistent profile with storefront_conductor if available.
-- @param is_post_init boolean: true when called after plugin init (e.g. onReaderReady)
function BackupConductor.ensureRegistered(is_post_init)
    if _registered then
        return true
    end

    local Conductor = BackupConductor.getConductor(true)
    if Conductor and type(Conductor.registerPlugin) == "function" then
        local ok = pcall(Conductor.registerPlugin, {
            plugin = "backup",
            is_foreground = BackupConductor.isForeground,
            on_reclaim = BackupConductor.reclaimCaches,
            on_cancel_bg = BackupConductor.cancelBackgroundWork,
        })
        if ok then
            _registered = true
            return true
        end
    elseif is_post_init then
        _probed_post_init = true
    end

    return false
end

--- Wraps a slot's run/cancel so Backup's own task counters are released exactly once,
-- whether the task finishes, throws, or is cancelled by the Conductor (lease expiry,
-- suspend, preemption). Without this a cancelled or failing task would leave
-- _active_tasks raised and reclaimCaches() would refuse to run for the session.
local function makeSlotState(run_fn, is_fg, cleanup_gc, user_cancel)
    local state = { started = false, finished = false }

    local function release(upstream_done)
        if state.finished then return end
        state.finished = true
        if state.started then
            _active_tasks = math.max(0, _active_tasks - 1)
            if is_fg then
                _active_fg_tasks = math.max(0, _active_fg_tasks - 1)
            end
        end
        if type(upstream_done) == "function" then
            pcall(upstream_done)
        end
        if cleanup_gc then
            collectgarbage("step", 256)
        end
    end

    function state.run(upstream_done, sync)
        if state.finished then return end
        state.started = true
        _active_tasks = _active_tasks + 1
        if is_fg then
            _active_fg_tasks = _active_fg_tasks + 1
        end
        local function done() release(upstream_done) end
        local ok, err = pcall(run_fn, done)
        if sync or not ok then
            done()
        end
        if not ok then
            error(err, 0)
        end
    end

    function state.cancel()
        -- The Conductor has already retired the slot; only release our own bookkeeping
        release(nil)
        if type(user_cancel) == "function" then
            user_cancel()
        end
    end

    return state
end

--- Runs a task under Memory Conductor slot supervision when available,
-- or executes directly in standalone mode when Storefront is not installed.
function BackupConductor.requestSlot(opts)
    opts = opts or {}
    local run_fn = opts.run
    if type(run_fn) ~= "function" then
        return nil
    end

    BackupConductor.ensureRegistered(true)
    local Conductor = BackupConductor.getConductor(false)
    local is_fg = (opts.priority == "foreground")
    local slot = makeSlotState(run_fn, is_fg, opts.cleanup_gc == true, opts.cancel)

    if Conductor and type(Conductor.requestSlot) == "function" then
        local slot_opts = {}
        for k, v in pairs(opts) do
            slot_opts[k] = v
        end
        slot_opts.plugin = slot_opts.plugin or "backup"
        slot_opts.cleanup_gc = nil
        slot_opts.run = function(conductor_done)
            slot.run(conductor_done, slot_opts.sync)
        end
        slot_opts.cancel = slot.cancel
        return Conductor.requestSlot(slot_opts)
    end

    -- Standalone fallback when Storefront is not installed
    slot.run(nil, opts.sync)
    return nil
end

--- Stabilizes LuaJIT heap before raw io.popen / os.execute fork() calls
-- (which bypass ffiutil.runInSubProcess).
function BackupConductor.prepareForSubProcess()
    local Conductor = BackupConductor.getConductor(false)
    if not Conductor then
        return
    end

    -- Prefer the Conductor's own debounced implementation
    if type(Conductor.stabilizeBeforeFork) == "function" then
        pcall(Conductor.stabilizeBeforeFork, "backup")
        return
    end

    if type(Conductor.getMemoryStatus) == "function" then
        local ok_st, st = pcall(Conductor.getMemoryStatus)
        if ok_st and type(st) == "table" and st.available_kb and st.thresholds and st.thresholds.soft_min_free_kb then
            if st.available_kb < st.thresholds.soft_min_free_kb and type(Conductor.reclaimMemory) == "function" then
                pcall(Conductor.reclaimMemory, "soft", "backup")
            end
        end
    end
    collectgarbage("collect")
end

--- Test helper to reset internal state between unit tests.
function BackupConductor._resetForTests()
    _registered = false
    _probed_post_init = false
    _active_tasks = 0
    _active_fg_tasks = 0
    _bg_prune_canceled = false
    _tracked_widgets = setmetatable({}, { __mode = "k" })
end

return BackupConductor
