--[[
Uploading to the cloud.

The upload paths with their retries, the pending queue and the
flush/reconcile run, and the Status panel that reports both. Everything
was moved out of main.lua unchanged; the folder and server getters stay
on the plugin class.
]]

local Cover = require("tomedown_cover")
local Handwritten = require("tomedown_handwritten")
local Konnotation = require("tomedown_konnotation")
local Snapshot = require("tomedown_snapshot")
local Device = require("device")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local util = require("util")
local ffiUtil = require("ffi/util")
local md5 = require("ffi/sha2").md5
local lfs = require("libs/libkoreader-lfs")
local T = ffiUtil.template
local _ = require("tomedown_i18n")
local merge = require("tomedown_merge")
local render = require("tomedown_render")
local shared = require("tomedown_shared")

local INDEX_FILENAME = shared.INDEX_FILENAME
local DIGEST_FILENAME = shared.DIGEST_FILENAME
local getSetting = shared.getSetting
local setSetting = shared.setSetting
local getNotesTitle = shared.getNotesTitle
local getBookPreserve = shared.getBookPreserve
local getIndexPreserve = shared.getIndexPreserve
local getCoversFolder = shared.getCoversFolder
local getDrawingsFolder = shared.getDrawingsFolder
local getSnapshotsFolder = shared.getSnapshotsFolder
local readIfExists = shared.readIfExists
local ownCopy = shared.ownCopy
local isZoned = shared.isZoned
local normalizeBackups = shared.normalizeBackups
local keepSafety = shared.keepSafety

local M = {}

-- upload retry: up to 3 attempts, wait doubling
-- each time (2s, 4s), to absorb transient network blips without
-- having to trigger "Upload all files again" by hand.
local UPLOAD_MAX_ATTEMPTS = 3
local UPLOAD_LOCK_MAX_ATTEMPTS = 5 -- 2s + 4s + 8s + 16s = 30s for 423/429 locks
local UPLOAD_RETRY_BASE_DELAY = 2 -- seconds

local function maxAttemptsFor(code)
    if code == 423 or code == 429 then
        return UPLOAD_LOCK_MAX_ATTEMPTS
    end
    return UPLOAD_MAX_ATTEMPTS
end

-- only transient failures are worth retrying: network errors (code
-- not a number), temporarily unavailable resources (5xx), timeouts,
-- WebDAV file locks (423) and too many requests (429) from the server.
-- Other 4xx (wrong credentials, missing folder) and missing local files
-- fail on the first shot: retrying them only wastes time.
local function isTransient(code)
    if type(code) == "string" and code:find("No such file or directory", 1, true) then
        return false
    end
    if type(code) ~= "number" then
        return true
    end
    return code >= 500 or code == 408 or code == 423 or code == 429
end

-- Shared upload coordination across plugin instances (ReaderUI and
-- FileManager each hold their own Tomedown table during book close/open).
local upload_state = {
    flushing = false,
    flush_fn = nil,
    flush_scheduled = false,
    flush_deferred = false,
    uploading = false,
    in_sync = false,
    active_fn = nil,
    close_pending = false,
    close_fn = nil,
    queue = {},
}

local function isScheduledAlive(fn)
    if not fn then
        return false
    end
    if type(UIManager._task_queue) == "table" then
        for __, item in ipairs(UIManager._task_queue) do
            if item.action == fn then
                return true
            end
        end
        return false
    end
    if type(UIManager.scheduled) == "table" then
        for __, item in ipairs(UIManager.scheduled) do
            if item.fn == fn then
                return true
            end
        end
        return false
    end
    return true
end

local function syncUploadState()
    if upload_state.uploading and not upload_state.in_sync
            and not isScheduledAlive(upload_state.active_fn) then
        upload_state.uploading = false
        upload_state.active_fn = nil
        upload_state.queue = {}
    end
    if upload_state.flushing and not upload_state.in_sync
            and not upload_state.uploading then
        upload_state.flushing = false
    end
    if upload_state.flush_scheduled and not isScheduledAlive(upload_state.flush_fn) then
        upload_state.flush_scheduled = false
        upload_state.flush_fn = nil
    end
    if upload_state.close_pending and not isScheduledAlive(upload_state.close_fn) then
        upload_state.close_pending = false
        upload_state.close_fn = nil
    end
end

function M:setCloseExportPending(active, fn)
    if active then
        upload_state.close_pending = true
        upload_state.close_fn = fn
    else
        upload_state.close_pending = false
        upload_state.close_fn = nil
    end
end

function M:finishDeferredFlush()
    syncUploadState()
    if upload_state.flush_deferred and not upload_state.uploading
            and not upload_state.flushing and not upload_state.close_pending then
        upload_state.flush_deferred = false
        self:schedulePendingFlush()
    end
end

function M:queuedUploadPaths()
    local queued_paths = {}
    for __, job in ipairs(upload_state.queue) do
        for ___, p in ipairs(job.paths or {}) do
            queued_paths[p] = true
        end
    end
    return queued_paths
end

function M:cleanupUploadedAssets(ok_paths, dir, include_covers)
    if type(ok_paths) ~= "table" or #ok_paths == 0 then
        return
    end
    local queued_paths = self:queuedUploadPaths()
    local deletable = {}
    for __, p in ipairs(ok_paths) do
        if not queued_paths[p] then
            deletable[#deletable + 1] = p
        end
    end
    if #deletable == 0 then
        return
    end
    if include_covers and getSetting("covers", false) then
        local cf = getCoversFolder()
        Cover.deleteUploaded(deletable, dir, cf)
        if cf ~= "covers" then
            Cover.deleteUploaded(deletable, dir, "covers")
        end
    end
    -- not gated on "Handwritten notes": board images land here too
    local df = getDrawingsFolder()
    Handwritten.deleteUploaded(deletable, dir, df)
    if df ~= "drawings" then
        Handwritten.deleteUploaded(deletable, dir, "drawings")
    end
    local sf = getSnapshotsFolder()
    Snapshot.deleteUploaded(deletable, dir, sf)
    if sf ~= "snapshots" then
        Snapshot.deleteUploaded(deletable, dir, "snapshots")
    end
    local stf = shared.getStickersFolder()
    Konnotation.deleteUploaded(deletable, dir, stf)
    if stf ~= "stickers" then
        Konnotation.deleteUploaded(deletable, dir, "stickers")
    end
end


-- upload to the cloud

function M:cloudProvider(server)
    local cloud = self.ui and self.ui.cloudstorage
    if not (cloud and server and server.type and cloud.providers) then
        return nil
    end
    return cloud.providers[server.type]
end

-- Where our uploads live, identified by server + folder: the hashes
-- below only make sense against the same destination.
local function cloudScope(server)
    local remote_folder = getSetting("remote_folder")
    return table.concat({
        server.type or "?",
        server.url or server.address or "?",
        remote_folder or "",
    }, "|")
end

--- What each file looked like the last time we uploaded it (nil when
-- this server/folder never saw an upload from us: a first export into
-- an existing cloud folder, an upgrade from tomedown 0.8).
function M:cloudBase(server)
    local store = getSetting("cloud_base")
    if not store or not server or store.scope ~= cloudScope(server) then
        return nil
    end
    return store.files
end

function M:cloudAssets(server)
    local store = getSetting("cloud_base")
    if not store or not server or store.scope ~= cloudScope(server) then
        return nil
    end
    return store.assets
end

function M:cloudFolders(server)
    local store = getSetting("cloud_base")
    if not store or not server or store.scope ~= cloudScope(server) then
        return nil
    end
    return store.folders
end

local function ensureCloudStore(server)
    local store = getSetting("cloud_base")
    local scope = cloudScope(server)
    if not store or store.scope ~= scope then
        store = { scope = scope, files = {}, assets = {}, folders = {} }
    else
        store.files = store.files or {}
        store.assets = store.assets or {}
        store.folders = store.folders or {}
    end
    return store
end

function M:markCloudFolder(server, subdir)
    if not server or type(subdir) ~= "string" or subdir == "" then
        return
    end
    local store = ensureCloudStore(server)
    local changed = false
    local walked
    for seg in subdir:gmatch("[^/]+") do
        walked = walked and (walked .. "/" .. seg) or seg
        if not store.folders[walked] then
            store.folders[walked] = true
            changed = true
        end
    end
    if changed then
        setSetting("cloud_base", store)
    end
end

function M:clearCloudFolder(server, subdir)
    local store = getSetting("cloud_base")
    if not store or not server or store.scope ~= cloudScope(server)
            or type(store.folders) ~= "table" then
        return
    end
    if not subdir then
        store.folders = {}
        setSetting("cloud_base", store)
        return
    end
    local changed = false
    local prefix = subdir .. "/"
    for k in pairs(store.folders) do
        if k == subdir or k:sub(1, #prefix) == prefix then
            store.folders[k] = nil
            changed = true
        end
    end
    if changed then
        setSetting("cloud_base", store)
    end
end

function M:prepareProviderServer(server)
    local srv = util.tableDeepCopy(server)
    local remote_folder = getSetting("remote_folder")
    if remote_folder and remote_folder ~= "" then
        srv.url = remote_folder
    end
    -- servers taken from AnnotationSync have "address", not "url"
    if not srv.url and srv.address then
        srv.url = srv.address
    end
    return srv
end

--- Remember the content just uploaded for the local file `path`: the
-- next export compares `.md` hashes with the cloud copy to tell "still
-- ours" from "edited somewhere else in between", and remembers uploaded
-- binary assets + created remote subfolders so auto-exports never have to
-- re-extract, re-create, or re-upload unchanged covers/drawings/snapshots.
function M:markUploaded(server, path, dir)
    local rel = path:sub(1, #dir + 1) == dir .. "/" and path:sub(#dir + 2)
    if not rel then
        return
    end
    local content = readIfExists(path)
    if not content then
        return
    end
    local store = ensureCloudStore(server)
    if rel:sub(-3) == ".md" or rel:sub(-7) == ".canvas" then
        store.files[rel] = md5(content)
        if rel:sub(-7) == ".canvas" then
            -- The snapshot matching these bytes is the ancestor of any later
            -- cloud edit. Note: stored on exports[file] (not per server in
            -- cloud_base), so switching cloud servers keeps the previous
            -- server's snapshot until the next upload completes.
            local exports = getSetting("exports", {})
            for __, rec in pairs(exports) do
                if type(rec) == "table" and rec.base
                        and rec.base .. ".canvas" == rel
                        and rec.canvas_disk == store.files[rel] then
                    rec.canvas_cloud_snap = util.tableDeepCopy(rec.canvas_snap)
                    setSetting("exports", exports)
                    break
                end
            end
        end
    elseif rel:sub(-4) ~= ".txt" then
        store.assets[rel] = md5(content)
    end
    local subdir = rel:match("^(.*)/[^/]+$")
    if subdir then
        local walked
        for seg in subdir:gmatch("[^/]+") do
            walked = walked and (walked .. "/" .. seg) or seg
            store.folders[walked] = true
        end
    end
    setSetting("cloud_base", store)
end

--- The copy of the local file `path` currently in the cloud (nil when
-- there is none: nothing there, no download support, any failure — the
-- caller keeps the local file). One GET per file being exported, and
-- only while the reader has a connection.
--
-- The second return value names why there is no content, and only the
-- flush below cares: "unsupported" (this server cannot download, so a
-- push is the only move), "absent" (nothing there to lose), "failed"
-- (a transient error — the export keeps its local file, the flush
-- refuses to push over a copy it never got to see). nil means a copy
-- was returned.
function M:fetchRemote(server, path, dir)
    local provider = self:cloudProvider(server)
    if not (provider and provider.downloadFile) then
        return nil, "unsupported"
    end
    if not NetworkMgr:isConnected() then
        return nil, "failed"
    end
    local srv = self:prepareProviderServer(server)
    local rel = path:sub(1, #dir + 1) == dir .. "/" and path:sub(#dir + 2)
        or ffiUtil.basename(path)
    local subdir = rel:match("^(.*)/[^/]+$")
    local url = srv.url or ""
    if subdir then
        url = (url:gsub("/+$", "")) .. "/" .. subdir
    end
    -- providers download to <url>/<basename>
    url = (url:gsub("/+$", "")) .. "/" .. ffiUtil.basename(path)
    local tmp = os.tmpname()
    local prev_base = provider.base
    provider.base = srv
    if server.type == "dropbox" and type(provider.genAccessToken) == "function" then
        local ok_tok, tok = pcall(provider.genAccessToken)
        if not ok_tok or not tok then
            provider.base = prev_base
            os.remove(tmp)
            logger.warn("tomedown: fetchRemote token refresh failed for", rel)
            return nil, "failed"
        end
    end
    local ok_call, ret = pcall(provider.downloadFile, url, tmp)
    provider.base = prev_base
    local code = type(ret) == "number" and ret or nil
    local ok = ok_call and code ~= nil and code >= 200 and code < 300
    if not ok then
        os.remove(tmp)
        if ok_call and (code == 404
                or (server.type == "dropbox" and code == 409)
                or (server.type == "ftp" and code == 550)) then
            return nil, "absent"
        end
        logger.warn("tomedown: fetchRemote failed for", rel, ":", tostring(ret))
        return nil, "failed"
    end
    local content = readIfExists(tmp)
    os.remove(tmp)
    if not content or content == "" then
        return nil, "absent"
    end
    return content
end

-- upload through the provider (webdav/dropbox/ftp) instead of via
-- Cloud:uploadFile, which does not exist in every KOReader version.
--
-- Each file is retried up to UPLOAD_MAX_ATTEMPTS times, with an
-- exponential backoff wait (UPLOAD_RETRY_BASE_DELAY * 2^(n-1))
-- between one attempt and the next, before being marked as a
-- permanent failure. It absorbs transient network blips (WiFi reconnecting,
-- slow DNS, etc.) without needing an "Upload all files again"
-- by hand every time.
local function runUploadJob(self, server, paths, callback)
    local provider = self:cloudProvider(server)
    -- remembered for the Status panel; every upload path funnels here
    local function recordUpload(uploaded, errors)
        if #paths > 0 then
            logger.info(string.format("tomedown: upload done: ok=%d errors=%d",
                uploaded, errors))
            setSetting("last_upload", {
                at = os.time(),
                uploaded = uploaded,
                errors = errors,
            })
        end
    end
    local function finishJob(ok_count, fail_count, failed)
        recordUpload(ok_count, fail_count)
        if callback then
            local ok_cb, cb_err = pcall(callback, ok_count, fail_count, failed)
            if not ok_cb then
                logger.warn("tomedown: upload callback error:", tostring(cb_err))
            end
        end
        local next_job = table.remove(upload_state.queue, 1)
        if next_job then
            runUploadJob(next_job.plugin, next_job.server, next_job.paths, next_job.callback)
        else
            upload_state.uploading = false
            upload_state.active_fn = nil
            self:finishDeferredFlush()
        end
    end
    local unique_paths = {}
    local seen_paths = {}
    for __, p in ipairs(paths or {}) do
        if not seen_paths[p] then
            seen_paths[p] = true
            unique_paths[#unique_paths + 1] = p
        end
    end
    paths = unique_paths
    if #paths > 0 then
        logger.info(string.format("tomedown: upload start: %d files -> %s",
            #paths, server.name or server.type or "?"))
    end
    if not (provider and provider.uploadFile and provider.run) then
        finishJob(0, #paths, paths)
        return
    end
    local i, ok_count, fail_count, failed = 0, 0, 0, {}
    local dir = self:getLocalDir()
    local srv = self:prepareProviderServer(server)
    local made_folders = {}

    local function attemptUpload(path, attempt, on_done)
        local rel = path:sub(1, #dir + 1) == dir .. "/" and path:sub(#dir + 2) or nil
        if lfs.attributes(path, "mode") ~= "file" then
            local assets = rel and rel:sub(-3) ~= ".md" and rel:sub(-4) ~= ".txt"
                and rel:sub(-7) ~= ".canvas"
                and self:cloudAssets(server) or nil
            if assets and assets[rel] ~= nil then
                on_done(true)
                return
            end
            logger.warn("tomedown: upload failed (local file missing, not retryable):", path)
            on_done(false)
            return
        end

        local function failOrRetry(code)
            local max_attempts = maxAttemptsFor(code)
            if attempt < max_attempts and isTransient(code) then
                local delay = UPLOAD_RETRY_BASE_DELAY * (2 ^ (attempt - 1))
                logger.warn("tomedown: upload failed (attempt", attempt, "of", max_attempts,
                    "), retrying in", delay, "s:", path, tostring(code))
                local retry_fn
                retry_fn = function()
                    upload_state.in_sync = true
                    attemptUpload(path, attempt + 1, on_done)
                    upload_state.in_sync = false
                end
                upload_state.active_fn = retry_fn
                UIManager:scheduleIn(delay, retry_fn)
            else
                logger.warn("tomedown: upload failed after", attempt,
                    isTransient(code) and "attempts:" or "attempt (error not retryable):",
                    path, tostring(code))
                on_done(false)
            end
        end

        -- Never enter `provider.run` while disconnected: KOReader's WebDav.run
        -- and Ftp.run call `NetworkMgr:willRerunWhenConnected`, which queues a
        -- second untracked callback outside `upload_state` that later races
        -- against `onNetworkConnected -> flushPendingUploads`.
        if not NetworkMgr:isConnected() then
            failOrRetry("Network disconnected")
            return
        end

        -- KOReader's providers upload to <url>/<basename>, dropping any
        -- local subfolder: a cover in covers/ would land flattened in the
        -- remote root and the markdown would link to a folder that does
        -- not exist. The subfolder joins the url instead, and is created
        -- once per server scope before the first upload into it.
        local base_url = srv.url or ""
        local subdir = rel and rel:match("^(.*)/[^/]+$")
        local upload_url = base_url
        if subdir then
            upload_url = (base_url:gsub("/+$", "")) .. "/" .. subdir
        end

        local function ensureRemoteSubdir(force_create)
            if not (subdir and provider.createFolder) then
                return false
            end
            local known = not force_create and self:cloudFolders(server) or nil
            local skipped_any = false
            local created_any = false
            local parent = (base_url:gsub("/+$", ""))
            local walked
            for seg in subdir:gmatch("[^/]+") do
                walked = walked and (walked .. "/" .. seg) or seg
                local key = base_url .. "/" .. walked
                if force_create or (not made_folders[key] and not (known and known[walked])) then
                    made_folders[key] = true
                    provider.base = srv
                    local ok_mk, mk_res = pcall(provider.createFolder, parent, seg)
                    if ok_mk and mk_res then
                        self:markCloudFolder(server, walked)
                    end
                    created_any = true
                else
                    skipped_any = true
                end
                parent = parent .. "/" .. seg
            end
            return skipped_any and not created_any
        end

        local ran = false
        local prev_base = provider.base
        provider.base = srv
        local ok_run, run_err = pcall(provider.run, function()
            ran = true
            local skipped_mkcol = ensureRemoteSubdir(false)
            provider.base = srv
            local ok_call, code = pcall(provider.uploadFile, upload_url, path, nil, true)
            local success = ok_call and type(code) == "number" and code >= 200 and code < 300
            if not success and subdir and skipped_mkcol
                    and (code == 404 or code == 409 or code == 550 or code == 553) then
                -- Remote subfolder may have been deleted out-of-band: recreate once and retry.
                self:clearCloudFolder(server, subdir)
                ensureRemoteSubdir(true)
                provider.base = srv
                ok_call, code = pcall(provider.uploadFile, upload_url, path, nil, true)
                success = ok_call and type(code) == "number" and code >= 200 and code < 300
            end
            provider.base = prev_base
            if success then
                -- remembered, so the next export can tell the cloud copy
                -- we wrote from one edited elsewhere in the meantime
                self:markUploaded(server, path, dir)
                on_done(true)
                return
            end
            failOrRetry(ok_call and code or tostring(code))
        end)
        provider.base = prev_base
        if not ok_run or not ran then
            failOrRetry(not ok_run and tostring(run_err) or "provider did not run")
        end
    end

    local step
    step = function()
        upload_state.in_sync = true
        i = i + 1
        if i > #paths then
            upload_state.in_sync = false
            finishJob(ok_count, fail_count, failed)
            return
        end
        local path = paths[i]
        attemptUpload(path, 1, function(success)
            if success then
                ok_count = ok_count + 1
            else
                fail_count = fail_count + 1
                failed[#failed + 1] = path
            end
            upload_state.active_fn = step
            UIManager:scheduleIn(0, step)
        end)
        upload_state.in_sync = false
    end
    step()
end

function M:uploadPaths(server, paths, callback)
    syncUploadState()
    if upload_state.uploading then
        upload_state.queue[#upload_state.queue + 1] = {
            plugin = self,
            server = server,
            paths = paths,
            callback = callback,
        }
        return
    end
    upload_state.uploading = true
    runUploadJob(self, server, paths, callback)
end

-- export

-- files written locally but not yet in the cloud (offline export, upload
-- failure, export during suspend): remembered across restarts so that the
-- next connection can upload only those
function M:markPendingUploads(paths)
    local pending = getSetting("pending_uploads", {})
    local changed = false
    for __, path in ipairs(paths) do
        if not pending[path] then
            pending[path] = true
            changed = true
        end
    end
    if changed then
        setSetting("pending_uploads", pending)
        if G_reader_settings.flush then
            G_reader_settings:flush()
        end
    end
end

function M:clearPendingUploads(paths)
    local pending = getSetting("pending_uploads", {})
    local changed = false
    for __, path in ipairs(paths) do
        if pending[path] then
            pending[path] = nil
            changed = true
        end
    end
    if changed then
        setSetting("pending_uploads", pending)
    end
end

-- Status panel: the state that otherwise lives only in the toast
-- history — network, server, queued uploads and the outcome of the
-- last export/upload with their timestamps — on a single screen.
-- statusLines() is separated from showStatus() so the tests can read
-- the text without any widget.

function M:statusLines()
    local lines = {}
    lines[#lines + 1] = NetworkMgr:isConnected()
        and _("Network: connected")
        or _("Network: offline")
    local server = self:getServer()
    if server then
        local desc = server.name or server.type or "?"
        local folder = self:getRemoteFolder()
        if folder ~= "" then
            desc = desc .. " → " .. folder
        end
        lines[#lines + 1] = T(_("Server: %1"), desc)
    else
        lines[#lines + 1] = _("Server: not set")
    end

    local pending_count = 0
    for __ in pairs(getSetting("pending_uploads", {})) do
        pending_count = pending_count + 1
    end
    if pending_count > 0 then
        lines[#lines + 1] = T(_("Upload pending: %1 files"), pending_count)
    end

    local last_export = getSetting("last_export")
    if last_export and last_export.at then
        local outcome = T(_("%1 exported, %2 skipped"),
            last_export.exported, last_export.skipped)
        if (last_export.backups or 0) > 0 then
            outcome = outcome .. " · "
                .. T(_("%1 files backed up (.bak)"), last_export.backups)
        end
        if (last_export.errors or 0) > 0 then
            outcome = outcome .. " · " .. T(_("%1 errors"), last_export.errors)
        end
        lines[#lines + 1] = T(_("Last export: %1 — %2"),
            os.date("%d/%m/%Y %H:%M", last_export.at), outcome)
    else
        lines[#lines + 1] = _("Last export: never")
    end

    local last_upload = getSetting("last_upload")
    if last_upload and last_upload.at then
        local outcome = T(_("%1 uploaded"), last_upload.uploaded)
        if (last_upload.errors or 0) > 0 then
            outcome = outcome .. " · " .. T(_("%1 errors"), last_upload.errors)
        end
        lines[#lines + 1] = T(_("Last upload: %1 — %2"),
            os.date("%d/%m/%Y %H:%M", last_upload.at), outcome)
    else
        lines[#lines + 1] = _("Last upload: never")
    end

    if pending_count > 0 then
        if not getSetting("upload", false) then
            lines[#lines + 1] = _("Next upload: disabled in settings")
        elseif not NetworkMgr:isConnected() then
            lines[#lines + 1] = _("Next upload: at the next connection")
        elseif self._flushing or upload_state.flushing or upload_state.uploading then
            lines[#lines + 1] = _("Next upload: in progress")
        else
            lines[#lines + 1] = _("Next upload: any moment now")
        end
    end
    return lines
end

function M:showStatus()
    local Screen = Device.screen
    local Geom = require("ui/geometry")
    local Size = require("ui/size")
    local Blitbuffer = require("ffi/blitbuffer")
    local Button = require("ui/widget/button")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local GestureRange = require("ui/gesturerange")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local LineWidget = require("ui/widget/linewidget")
    local MovableContainer = require("ui/widget/container/movablecontainer")
    local TextWidget = require("ui/widget/textwidget")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")

    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local frame_w = math.min(math.floor(sw * 0.86), Screen:scaleBySize(460))
    local pad = Screen:scaleBySize(22)
    local content_w = frame_w - pad * 2
    local gap_s = Screen:scaleBySize(8)
    local gap_m = Screen:scaleBySize(14)

    local function divider()
        return LineWidget:new{
            dimen = Geom:new{ w = content_w, h = (Size.line and Size.line.thin) or 1 },
            background = Blitbuffer.COLOR_LIGHT_GRAY,
        }
    end

    local function ptfRow(label, value)
        return TextBoxWidget:new{
            text = TextBoxWidget.PTF_HEADER
                .. TextBoxWidget.PTF_BOLD_START .. label .. TextBoxWidget.PTF_BOLD_END
                .. " " .. tostring(value or ""),
            face = Font:getFace("cfont", 14),
            width = content_w,
        }
    end

    local last_export = getSetting("last_export")
    local column = VerticalGroup:new{ align = "center" }

    -- 1. Header: Title + timestamp
    column[#column + 1] = TextWidget:new{
        text = _("Last export"),
        face = Font:getFace("tfont", 22),
        bold = true,
    }
    column[#column + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
    local subtitle = _("Last export: never")
    if last_export and last_export.at then
        subtitle = render.fmtDateLiterary(os.date("%Y-%m-%d", last_export.at))
            .. "  ·  " .. os.date("%H:%M", last_export.at)
    end
    column[#column + 1] = TextWidget:new{
        text = subtitle,
        face = Font:getFace("cfont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    -- 2. 3-column KPI stat bar (Exported | Skipped | Errors or Backups)
    if last_export and last_export.at then
        column[#column + 1] = VerticalSpan:new{ width = gap_m }
        column[#column + 1] = divider()
        column[#column + 1] = VerticalSpan:new{ width = gap_m }

        local col_w = math.floor(content_w / 3)
        local function kpiTile(num, caption)
            return CenterContainer:new{
                dimen = Geom:new{ w = col_w, h = Screen:scaleBySize(54) },
                VerticalGroup:new{
                    align = "center",
                    TextWidget:new{
                        text = tostring(num or 0),
                        face = Font:getFace("tfont", 24),
                        bold = true,
                    },
                    VerticalSpan:new{ width = Screen:scaleBySize(2) },
                    TextWidget:new{
                        text = caption,
                        face = Font:getFace("cfont", 12),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    },
                },
            }
        end

        local third_num = last_export.errors or 0
        local third_lbl = _("Errors")
        if third_num == 0 and (last_export.backups or 0) > 0 then
            third_num = last_export.backups
            third_lbl = _("Backups")
        end

        column[#column + 1] = HorizontalGroup:new{
            align = "center",
            kpiTile(last_export.exported or 0, _("Exported")),
            kpiTile(last_export.skipped or 0, _("Skipped")),
            kpiTile(third_num, third_lbl),
        }
    end

    column[#column + 1] = VerticalSpan:new{ width = gap_m }
    column[#column + 1] = divider()
    column[#column + 1] = VerticalSpan:new{ width = gap_m }

    -- 3. Details block (left-aligned)
    local details = VerticalGroup:new{ align = "left" }
    local fmt_labels = {
        md = _("Markdown (.md)"),
        txt = _("Plain text (.txt)"),
        both = _("Both (.md and .txt)"),
    }
    local style_labels = {
        obsidian   = _("Obsidian"),
        standard   = _("Standard"),
        commonmark = _("CommonMark"),
    }
    local cur_fmt = shared.getExportFormat()
    local fmt_desc = fmt_labels[cur_fmt] or fmt_labels.md
    if cur_fmt ~= "txt" then
        fmt_desc = fmt_desc .. " · " .. (style_labels[shared.getMarkdownStyle()] or style_labels.obsidian)
    end
    details[#details + 1] = ptfRow(_("Format:"), fmt_desc)
    details[#details + 1] = VerticalSpan:new{ width = gap_s }
    details[#details + 1] = ptfRow(_("Folder:"), self:getLocalDir())

    -- Cloud summary
    local server = self:getServer()
    local upload_on = getSetting("upload", false) == true
    local pending_count = 0
    for __ in pairs(getSetting("pending_uploads", {})) do
        pending_count = pending_count + 1
    end
    details[#details + 1] = VerticalSpan:new{ width = gap_s }
    if not upload_on and not server and pending_count == 0 then
        details[#details + 1] = ptfRow(_("Cloud") .. ":", _("Disabled"))
    else
        local cloud_parts = {}
        cloud_parts[#cloud_parts + 1] = NetworkMgr:isConnected() and _("online") or _("offline")
        if server then
            cloud_parts[#cloud_parts + 1] = server.name or server.url or server.type
        end
        if pending_count > 0 then
            cloud_parts[#cloud_parts + 1] = T(_("Upload pending: %1 files"), pending_count)
        end
        details[#details + 1] = ptfRow(_("Cloud") .. ":", table.concat(cloud_parts, " · "))
    end

    -- 4. Recently exported books (up to 5 titles so the card stays crisp on 6" e-readers)
    if last_export and type(last_export.titles) == "table" and #last_export.titles > 0 then
        details[#details + 1] = VerticalSpan:new{ width = gap_m }
        details[#details + 1] = TextBoxWidget:new{
            text = TextBoxWidget.PTF_HEADER
                .. TextBoxWidget.PTF_BOLD_START .. _("Exported books") .. TextBoxWidget.PTF_BOLD_END,
            face = Font:getFace("cfont", 14),
            width = content_w,
        }
        details[#details + 1] = VerticalSpan:new{ width = Screen:scaleBySize(4) }
        local shown_n = math.min(#last_export.titles, 5)
        local book_lines = {}
        for i = 1, shown_n do
            book_lines[#book_lines + 1] = "• " .. tostring(last_export.titles[i])
        end
        local extra = (last_export.exported or 0) - shown_n
        if extra > 0 then
            book_lines[#book_lines + 1] = T(_("+ %1 more"), extra)
        end
        details[#details + 1] = TextBoxWidget:new{
            text = table.concat(book_lines, "\n"),
            face = Font:getFace("cfont", 13),
            width = content_w,
        }
    end

    column[#column + 1] = details
    column[#column + 1] = VerticalSpan:new{ width = gap_m }
    column[#column + 1] = divider()
    column[#column + 1] = VerticalSpan:new{ width = gap_m }

    -- 5. Action buttons
    local dialog
    local btn_specs = {
        {
            text = _("Export updated"),
            callback = function()
                UIManager:close(dialog)
                self:runExport(self:listBookFiles(), { only_updated = true })
            end,
        },
    }
    if pending_count > 0 and upload_on then
        btn_specs[#btn_specs + 1] = {
            text = _("Upload now"),
            callback = function()
                UIManager:close(dialog)
                self:flushPendingUploads()
            end,
        }
    end
    btn_specs[#btn_specs + 1] = {
        text = _("Close"),
        callback = function()
            UIManager:close(dialog)
        end,
    }

    local btn_gap = Screen:scaleBySize(10)
    local btn_w = math.floor((content_w - btn_gap * (#btn_specs - 1)) / #btn_specs)
    local btn_row = HorizontalGroup:new{ align = "center" }
    local created_btns = {}
    for idx, spec in ipairs(btn_specs) do
        if idx > 1 then
            btn_row[#btn_row + 1] = HorizontalSpan:new{ width = btn_gap }
        end
        local b = Button:new{
            text = spec.text,
            width = btn_w,
            bordersize = (Size.border and Size.border.button) or 1,
            radius = (Size.radius and Size.radius.button) or 4,
            text_font_face = "cfont",
            text_font_size = 15,
            callback = spec.callback,
        }
        created_btns[#created_btns + 1] = b
        btn_row[#btn_row + 1] = b
    end
    column[#column + 1] = btn_row

    local frame = FrameContainer:new{
        radius = Size.radius.window,
        padding = pad,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        column,
    }
    local movable = MovableContainer:new{ frame }

    dialog = InputContainer:new{
        align = "center",
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            movable,
        },
    }
    for __, b in ipairs(created_btns) do
        b.show_parent = dialog
    end
    dialog.onShow = function()
        UIManager:setDirty(dialog, function()
            return "ui", movable.dimen or frame.dimen
        end)
    end
    dialog.onCloseWidget = function()
        UIManager:setDirty(nil, function()
            return "flashui", movable.dimen or frame.dimen
        end)
    end
    if Device:isTouchDevice() then
        dialog.ges_events = {
            TapClose = { GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = sh },
            } },
        }
        dialog.onTapClose = function(self_d, _arg, ges_ev)
            if not frame.dimen or ges_ev.pos:notIntersectWith(frame.dimen) then
                UIManager:close(self_d)
            end
            return true
        end
    end
    if Device:hasKeys() then
        dialog.key_events = { Close = { { Device.input.group.Back } } }
        dialog.onClose = function(self_d)
            UIManager:close(self_d)
            return true
        end
    end

    UIManager:show(dialog)
end

-- pending uploads: flushed when the connection comes back (NetworkConnected),
-- when KOReader wakes up and at plugin start, so an export made offline finds
-- the network at the next opportunity without any prompt

function M:schedulePendingFlush()
    syncUploadState()
    if self._flush_scheduled == false then
        upload_state.flush_scheduled = false
        upload_state.flush_fn = nil
    end
    if self._flushing or upload_state.flushing then
        return
    end
    if not getSetting("upload", false) then
        return
    end
    if next(getSetting("pending_uploads", {})) == nil then
        return
    end
    if not NetworkMgr:isConnected() then
        return
    end
    if upload_state.uploading or upload_state.close_pending then
        upload_state.flush_deferred = true
        return
    end
    if self._flush_scheduled or upload_state.flush_scheduled then
        return
    end
    self._flush_scheduled = true
    upload_state.flush_scheduled = true
    local fn
    fn = function()
        self._flush_scheduled = false
        upload_state.flush_scheduled = false
        upload_state.flush_fn = nil
        self:flushPendingUploads()
    end
    upload_state.flush_fn = fn
    UIManager:scheduleIn(1, fn)
end

--- Decide what a push may do before it sends anything: the flush of the
-- queued files and "Upload all files again" both run it.
-- Returns the paths that are safe to push and the paths held back.
--
-- An offline export wrote the new highlights into the local file while
-- the copy in the cloud sat still — or the other way round, when the
-- reader edited that copy in Obsidian in the meantime. Pushing blind
-- would throw those edits away, so before a file is uploaded the cloud
-- copy is fetched and compared with the one we last sent:
--   - still ours (or gone, or a server that cannot download): push;
--   - moved on: the cloud copy becomes the merge base, so the notes it
--     holds ride along into the file the highlights are then pushed in;
--   - not fetched (a transient error), or a copy the merge cannot fold
--     (broken markers): the file stays pending. Nothing is overwritten
--     and nothing is lost — the copy is still in the cloud and the new
--     highlights are still on the device. "Upload all files again"
--     runs this same comparison before it pushes; a reader who
--     wants the copy on the device to win turns the merge option off.
-- Only a markdown file is folded, the way it works at export time, and
-- only while the reader keeps their edits: with preserve or the merge
-- option off the file is pushed untouched. Preserve goes exactly the
-- way the export decides it: with the global switch on it covers
-- every file, with it off each book follows the choice it stored (and
-- an unknown file the default), and the index its own switch; the
-- heading that names the zone comes from the same place as at export
-- time.
function M:reconcilePending(server, paths, dir)
    local cloud_merge = getSetting("cloud_merge", true)
    -- md path -> book file, so a path can find both the choice its book
    -- made and the name it gave its zone
    local books_by_base = {}
    for file, record in pairs(getSetting("exports", {})) do
        if type(record) == "table" and record.base then
            books_by_base[record.base] = file
        end
    end
    local function bookFor(rel)
        if not rel or rel == INDEX_FILENAME then
            return nil
        end
        if rel:sub(-7) == ".canvas" then
            return books_by_base[rel:sub(1, -8)]
        end
        return books_by_base[rel:sub(1, -4)]
    end
    local function keepMerge(rel)
        if not cloud_merge then
            return false
        end
        if rel == INDEX_FILENAME then
            return getIndexPreserve()
        end
        if rel == DIGEST_FILENAME then
            return false
        end
        -- a path with no book behind it follows the default, the same
        -- way the export decides for a file it does not know
        return getBookPreserve(bookFor(rel))
    end
    -- The name the export gives the zone of this path: a book's own
    -- when it named it, the global one otherwise, and the index its
    -- own title (which runExport writes into it).
    local function zoneTitle(rel)
        if rel == INDEX_FILENAME then
            return getNotesTitle(INDEX_FILENAME)
        end
        return getNotesTitle(bookFor(rel))
    end
    -- what the last export wrote for this path: the proof to tell the
    -- reader's own text from a file this plugin generated
    local function storedDisk(rel)
        if rel == INDEX_FILENAME then
            return getSetting("index_disk")
        end
        local file = bookFor(rel)
        local record = file and getSetting("exports", {})[file]
        return record and record.disk
    end
    local ready, held = {}, {}
    for __, path in ipairs(paths) do
        local rel = path:sub(1, #dir + 1) == dir .. "/" and path:sub(#dir + 2)
        local local_md = readIfExists(path)
        local is_canvas = rel and rel:sub(-7) == ".canvas"
        local remote, status, tried
        if rel and (rel:sub(-3) == ".md" or is_canvas) and keepMerge(rel) and local_md then
            remote, status = self:fetchRemote(server, path, dir)
            tried = true
        end
        if tried and status == "failed" then
            -- the cloud copy may hold the reader's notes and we could
            -- not see it: pushing now is exactly the overwrite this
            -- whole path exists to prevent
            logger.warn("tomedown: holding back", rel or path,
                "(cloud copy not fetched, will retry at the next chance)")
            held[#held + 1] = path
        elseif is_canvas and tried and status ~= "failed" then
            local file = bookFor(rel)
            local exports = getSetting("exports", {})
            local rec = file and exports[file]
            local parked = type(rec) == "table" and rec.canvas_parked
                and readIfExists(path .. ".bak") or nil
            local cloud_base = self:cloudBase(server)
            local ours = remote ~= nil and cloud_base and cloud_base[rel]
                and cloud_base[rel] == md5(remote)
            if (remote and remote ~= local_md and not ours) or parked then
                local dec_local = Handwritten.decodeCanvas(local_md)
                if dec_local then
                    local safe = true
                    if parked and not ownCopy(rec.canvas_disk, local_md) then
                        safe = keepSafety(path, local_md)
                    end
                    if safe then
                        local cloud_anchor = rec and rec.canvas_cloud_snap
                        local base_snap = (parked and rec.canvas_parked.snap)
                            or (rec and rec.canvas_snap)
                        local base_str, prev_snap, merge_opts
                        if remote and not ours then
                            base_str = remote
                            prev_snap = cloud_anchor or base_snap
                            -- without the uploaded snapshot, absence from the
                            -- cloud copy does not mean the node was deleted
                            merge_opts = {
                                local_canvas = parked,
                                local_snap = parked and rec.canvas_parked.snap or nil,
                                cloud_snap = cloud_anchor,
                                keep_unsynced_local = cloud_anchor == nil,
                            }
                        else
                            base_str = parked
                            prev_snap = rec.canvas_parked.snap
                        end
                        local cok, new_snap, encoded, cinfo = Handwritten.writeCanvas(
                            path, base_str, dec_local, prev_snap, merge_opts)
                        if cok and not (cinfo and cinfo.invalid_json) then
                            if type(rec) == "table" then
                                rec.canvas_snap = Handwritten.carryCanvasFlags(new_snap, base_snap)
                                rec.canvas_disk = encoded and md5(encoded) or rec.canvas_disk
                                rec.canvas_preserved = true
                                if parked then
                                    rec.canvas_parked = nil
                                end
                                setSetting("exports", exports)
                            end
                            ready[#ready + 1] = path
                        else
                            logger.warn("tomedown: cannot fold", rel or path,
                                "into the offline canvas, holding it back")
                            held[#held + 1] = path
                        end
                    else
                        held[#held + 1] = path
                    end
                else
                    held[#held + 1] = path
                end
            else
                ready[#ready + 1] = path
            end
        elseif not is_canvas and remote and remote ~= local_md then
            -- A card that ran the beta.1 may hold its notes in .bak.1
            -- behind a plain .bak: repair the slots before this path
            -- touches them (keepSafety below writes .bak.1).
            normalizeBackups(path)
            local cloud_copy = remote
            local safety = remote
            local call_ok, merged, info
            if not isZoned(local_md) and isZoned(remote) then
                local snapshot = readIfExists(path .. ".bak")
                if isZoned(snapshot) then
                    -- The cloud copy moved on and this device holds the
                    -- parked notes it never got: fold them in instead of
                    -- choosing a side. The union is the whole file
                    -- already, so it is written as it is; the next
                    -- export regenerates its block from the annotations.
                    local union = merge.uniteZones(remote, snapshot)
                    if union then
                        if not ownCopy(storedDisk(rel), local_md) then
                            -- the plain file holds the reader's own text:
                            -- that is the copy to keep, not the cloud one
                            safety = local_md
                        end
                        call_ok, merged, info =
                            true, union, { reason = "merged" }
                    else
                        call_ok, merged, info = false, nil,
                            { reason = "recovery" }
                        logger.warn("tomedown: the parked notes of",
                            rel or path,
                            "cannot be folded into the cloud copy, holding it back")
                    end
                end
            end
            if call_ok == nil then
                -- pcall reports its own success first: merged is the text
                -- only when the call went through
                call_ok, merged, info = pcall(merge.apply, remote, local_md,
                    rel == INDEX_FILENAME and getSetting("index_regions") or nil,
                    -- the zone is named the way the export names it
                    { mode = "preserve", notes_title = zoneTitle(rel) })
            end
            if call_ok and merged
                    and (info.reason == "merged" or info.reason == "format") then
                -- the copy in the cloud is the base the next export
                -- will compare against: keep it whole as .bak before
                -- the folded file replaces the local one. Unless it is
                -- the very copy this plugin uploaded last: nothing of
                -- the reader's can sit in it, and it would only take a
                -- slot from a copy that might hold their notes
                local cloud_base = self:cloudBase(server)
                local ours = cloud_base and cloud_base[rel]
                    and cloud_base[rel] == md5(cloud_copy)
                local kept
                if safety == cloud_copy and ours then
                    kept = true
                else
                    kept = keepSafety(path, safety)
                end
                local written_ok = false
                if kept then
                    logger.info("tomedown:", rel,
                        "was edited in the cloud: folding it into the offline export")
                    written_ok = util.writeToFile(merged, path, true, false, true)
                end
                if written_ok then
                    ready[#ready + 1] = path
                else
                    -- the local file still holds the highlights and the
                    -- cloud copy still holds the notes: leave both be
                    logger.warn("tomedown: cannot fold", rel or path,
                        "into the offline export, holding it back")
                    held[#held + 1] = path
                end
            else
                local reason = type(info) == "table" and info.reason or "error"
                logger.warn("tomedown: the cloud copy of", rel or path,
                    "cannot be folded (" .. tostring(reason)
                    .. "), holding it back")
                held[#held + 1] = path
            end
        else
            -- still our copy, nothing there, no download support or the
            -- merge is off: what is on the device goes up as it is
            ready[#ready + 1] = path
        end
    end
    return ready, held
end

function M:flushPendingUploads()
    syncUploadState()
    if self._flushing or upload_state.flushing or not getSetting("upload", false) then
        return
    end
    if upload_state.uploading or upload_state.close_pending then
        if next(getSetting("pending_uploads", {})) ~= nil then
            upload_state.flush_deferred = true
        end
        return
    end
    local pending = getSetting("pending_uploads", {})
    local paths = {}
    for path in pairs(pending) do
        if lfs.attributes(path, "mode") == "file" then
            paths[#paths + 1] = path
        else
            -- the file was deleted locally: nothing to upload
            pending[path] = nil
        end
    end
    if #paths == 0 then
        setSetting("pending_uploads", pending)
        return
    end
    if not NetworkMgr:isConnected() then
        return
    end
    local server = self:getServer()
    if not server then
        return
    end
    local dir = self:getLocalDir()
    table.sort(paths)
    -- before anything is pushed, the cloud copies are compared with the
    -- ones this device last sent: a file edited in Obsidian meanwhile is
    -- folded into the offline export instead of being overwritten (see
    -- reconcilePending; the option lives in Settings → Cloud)
    --
    -- _flushing goes up before the reconcile too: it costs one network
    -- GET per file, and with the flag still down a reconnect or a resume
    -- landing in the middle of that stretch would schedule a second
    -- flush over the same paths. It comes down on every exit below, the
    -- error one included, so a failure inside the reconcile cannot leave
    -- the flush switched off for good.
    self._flushing = true
    upload_state.flushing = true
    upload_state.in_sync = true
    local call_ok, ready, held = pcall(self.reconcilePending, self,
        server, paths, dir)
    upload_state.in_sync = false
    if not call_ok then
        self._flushing = false
        upload_state.flushing = false
        logger.warn("tomedown: reconcile failed, nothing pushed:",
            tostring(ready))
        return
    end
    if #ready == 0 then
        -- everything is held back: the notes stay in the cloud and the
        -- highlights stay on the device, nothing to push right now
        self._flushing = false
        upload_state.flushing = false
        if #held > 0 then
            UIManager:show(InfoMessage:new{
                text = T(_("Cloud: %1 files kept back, will retry"), #held),
            })
        end
        return
    end
    logger.info(string.format("tomedown: flushing %d pending uploads", #ready))
    local upload_info = self:showProgress(T(_("Uploading %1 files to the cloud…"), #ready))
    self:uploadPaths(server, ready, function(ok_count, fail_count, failed)
        UIManager:close(upload_info)
        self._flushing = false
        upload_state.flushing = false
        local failed_set = {}
        for __, path in ipairs(failed) do
            failed_set[path] = true
        end
        local ok_paths = {}
        for __, path in ipairs(ready) do
            if not failed_set[path] then
                ok_paths[#ok_paths + 1] = path
            end
        end
        self:clearPendingUploads(ok_paths)
        self:cleanupUploadedAssets(ok_paths, self:getLocalDir(), true)
        if fail_count > 0 then
            UIManager:show(InfoMessage:new{
                text = T(_("Cloud: %1 uploaded, %2 errors"), ok_count, fail_count),
            })
        else
            UIManager:show(Notification:new{
                text = T(_("Cloud: %1 files uploaded"), ok_count),
                timeout = 3,
            })
        end
    end)
end

--- "Upload all files again": every markdown file and leftover
-- cover in the local folder goes up. The markdown files run through the
-- same reconciliation as the flush first (see reconcilePending): cloud
-- edits are folded into the push and a copy that cannot be read keeps
-- its file out of it, queued for the retry. With preserve or the merge
-- option off the push is blind: the reader has chosen the device to win.
function M:reuploadAll(touchmenu)
    if touchmenu and touchmenu.closeMenu then
        touchmenu:closeMenu()
    end
    local server = self:getServer()
    if not server then
        UIManager:show(InfoMessage:new{ text = _("Choose a cloud server in the settings first.") })
        return
    end
    local dir = self:getLocalDir()
    local paths = {}
    local function listDir(path, match)
        local ok, iter, dir_obj = pcall(lfs.dir, path)
        if not ok or not iter then
            return
        end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." and match(entry) then
                paths[#paths + 1] = path .. "/" .. entry
            end
        end
    end
    local function isNoteFile(entry)
        return entry:sub(-3) == ".md" or entry:sub(-4) == ".txt" or entry:sub(-7) == ".canvas"
    end
    local function isDrawingFile(entry)
        local lower = entry:lower()
        return lower:sub(-4) == ".svg" or lower:sub(-4) == ".png"
            or lower:sub(-4) == ".jpg" or lower:sub(-5) == ".jpeg"
    end
    listDir(dir, isNoteFile)
    local covers_folder = getCoversFolder()
    local drawings_folder = getDrawingsFolder()
    local snapshots_folder = getSnapshotsFolder()
    local stickers_folder = shared.getStickersFolder()
    local covers_root = shared.folderRoot(covers_folder):lower()
    local drawings_root = shared.folderRoot(drawings_folder):lower()
    local snapshots_root = shared.folderRoot(snapshots_folder):lower()
    local stickers_root = shared.folderRoot(stickers_folder):lower()
    local ok_sub, iter_sub, obj_sub = pcall(lfs.dir, dir)
    if ok_sub and iter_sub then
        for entry in iter_sub, obj_sub do
            local low = entry:lower()
            if entry ~= "." and entry ~= ".."
                    and low ~= "covers" and low ~= covers_root
                    and low ~= "drawings" and low ~= drawings_root
                    and low ~= "snapshots" and low ~= snapshots_root
                    and low ~= "stickers" and low ~= stickers_root
                    and lfs.attributes(dir .. "/" .. entry, "mode") == "directory" then
                listDir(dir .. "/" .. entry, isNoteFile)
            end
        end
    end
    -- covers and drawings still sitting on the device (upload was off, or
    -- the upload failed earlier) ride along with "Upload all files again"
    listDir(dir .. "/" .. covers_folder, function(entry)
        return entry:sub(-4) == ".jpg"
    end)
    if covers_folder ~= "covers" then
        listDir(dir .. "/covers", function(entry)
            return entry:sub(-4) == ".jpg"
        end)
    end
    listDir(dir .. "/" .. drawings_folder, isDrawingFile)
    if drawings_folder ~= "drawings" then
        listDir(dir .. "/drawings", isDrawingFile)
    end
    local function isSnapshotFile(entry)
        return entry:lower():sub(-4) == ".png"
    end
    listDir(dir .. "/" .. snapshots_folder, isSnapshotFile)
    if snapshots_folder ~= "snapshots" then
        listDir(dir .. "/snapshots", isSnapshotFile)
    end
    local seen_stickers = {}
    for __, sp in ipairs(Konnotation.listExportedStickers(dir, stickers_folder, lfs)) do
        if not seen_stickers[sp] then
            seen_stickers[sp] = true
            paths[#paths + 1] = sp
        end
    end
    if stickers_folder ~= "stickers" then
        for __, sp in ipairs(Konnotation.listExportedStickers(dir, "stickers", lfs)) do
            if not seen_stickers[sp] then
                seen_stickers[sp] = true
                paths[#paths + 1] = sp
            end
        end
    end
    if #paths == 0 then
        UIManager:show(Notification:new{
            text = _("Nothing to upload, export something first."),
            timeout = 3,
        })
        return
    end

    table.sort(paths)
    if not NetworkMgr:isConnected() then
        -- nothing can go up now: queue everything and let the flush
        -- push it when the connection comes back
        self:markPendingUploads(paths)
        UIManager:show(InfoMessage:new{
            text = T(_("Cloud: %1 files kept back, will retry"), #paths),
        })
        return
    end
    -- the same guard the flush runs: a copy edited in Obsidian meanwhile
    -- is folded into the push, a copy that cannot be read keeps its file
    -- back in the queue instead of being overwritten
    self:clearCloudFolder(server, nil)
    local ready, held = self:reconcilePending(server, paths, dir)
    if #held > 0 then
        self:markPendingUploads(held)
    end
    if #ready == 0 then
        UIManager:show(InfoMessage:new{
            text = T(_("Cloud: %1 files kept back, will retry"), #held),
        })
        return
    end
    local info = self:showProgress(T(_("Uploading %1 files to the cloud…"), #ready))
    self:uploadPaths(server, ready, function(ok_count, fail_count, failed)
        UIManager:close(info)
        local failed_set = {}
        for __, path in ipairs(failed) do
            failed_set[path] = true
        end
        local ok_paths = {}
        for __, path in ipairs(ready) do
            if not failed_set[path] then
                ok_paths[#ok_paths + 1] = path
            end
        end
        self:clearPendingUploads(ok_paths)
        if #failed > 0 then
            -- the failures join the queue too: the flush retries them at
            -- the next chance, the way it already does for the export
            self:markPendingUploads(failed)
        end
        self:cleanupUploadedAssets(ok_paths, dir, true)
        if fail_count > 0 then
            UIManager:show(InfoMessage:new{
                text = T(_("Cloud: %1/%2 files uploaded, %3 errors"), ok_count, #ready, fail_count),
            })
        else
            UIManager:show(Notification:new{
                text = T(_("Cloud: %1 files uploaded"), ok_count),
                timeout = 3,
            })
        end
    end)
end

return M
