-- keepingyouawake-ha.lua
-- Bridge KeepingYouAwake activation state to a Home Assistant webhook.
--
-- KeepingYouAwake stays running in the menu bar; its Activated state is
-- represented by the child `caffeinate` process it spawns. This module
-- subscribes to KeepingYouAwake's SleepWakeTimer os_log events and uses
-- `hs.application.watcher` + a slow reconciliation check as a safety net.

local CONFIG_PATH = os.getenv("HOME") .. "/.config/keepingyouawake-ha/webhook"
local LOG_PATH = os.getenv("HOME") .. "/Library/Logs/KeepingYouAwakeHA.log"
local STATE_KEY = "keepingyouawakeHA.lastSentState"
local BUNDLE_ID = "info.marcel-dierkes.KeepingYouAwake"
local RECONCILE_INTERVAL = 300 -- seconds
local RETRY_INTERVAL = 10 -- seconds
local STREAM_RESTART_DELAY = 5 -- seconds

local log = hs.logger.new("keepingyouawake-ha", "info")

local function logline(level, fmt, ...)
  local msg = string.format(fmt, ...)
  if level == "e" then
    log.e(msg)
  elseif level == "w" then
    log.w(msg)
  else
    log.i(msg)
  end
  local f = io.open(LOG_PATH, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S"), " ", string.upper(level), " ", msg, "\n")
    f:close()
  end
end

local function readWebhookURL()
  local f = io.open(CONFIG_PATH, "r")
  if not f then
    return nil
  end
  local url = f:read("*l")
  f:close()
  if not url then
    return nil
  end
  url = url:gsub("^%s+", ""):gsub("%s+$", "")
  if url == "" then
    return nil
  end
  return url
end

local webhookURL = readWebhookURL()
if not webhookURL then
  logline("e", "missing webhook URL in %s; bridge disabled", CONFIG_PATH)
  return {}
end

local function checkActiveSync()
  local cmd = [[
for p in $(/usr/bin/pgrep -x KeepingYouAwake); do
  /usr/bin/pgrep -P "$p" -x caffeinate >/dev/null 2>&1 && exit 0
done
exit 1
]]
  local _, _, _, rc = hs.execute(cmd)
  return rc == 0
end

local lastSentState = hs.settings.get(STATE_KEY)
local observedState = nil
local inFlight = false
local nextAttemptAt = 0
local retryTimer = nil
local logStreamTask = nil
local logStreamBuffer = ""
local restartTimer = nil
local reconcileTimer = nil
local watcher = nil
local stopping = false

local reconcileSend

local function observe(state)
  if observedState == state then
    return
  end
  observedState = state
  logline("i", "observed state: %s", state)
  reconcileSend()
end

reconcileSend = function()
  if stopping or inFlight or observedState == nil or lastSentState == nil then
    return
  end
  if observedState == lastSentState then
    return
  end
  local now = hs.timer.secondsSinceEpoch()
  if now < nextAttemptAt then
    if not retryTimer then
      retryTimer = hs.timer.doAfter(nextAttemptAt - now, function()
        retryTimer = nil
        reconcileSend()
      end)
    end
    return
  end

  inFlight = true
  local target = observedState
  local body = hs.json.encode({ state = target })
  logline("i", "posting state=%s", target)
  hs.http.asyncPost(webhookURL, body, { ["Content-Type"] = "application/json" }, function(status, responseBody)
    inFlight = false
    if type(status) == "number" and status >= 200 and status < 300 then
      lastSentState = target
      hs.settings.set(STATE_KEY, target)
      nextAttemptAt = 0
      logline("i", "sent state=%s (HTTP %d)", target, status)
      reconcileSend()
    else
      local detail = tostring(status)
      if responseBody and responseBody ~= "" then
        detail = detail .. " " .. tostring(responseBody):sub(1, 200)
      end
      logline("w", "post failed state=%s: %s", target, detail)
      nextAttemptAt = hs.timer.secondsSinceEpoch() + RETRY_INTERVAL
      reconcileSend()
    end
  end)
end

local function startLogStream()
  if stopping or (logStreamTask and logStreamTask:isRunning()) then
    return
  end
  logStreamBuffer = ""
  local args = {
    "stream",
    "--style", "compact",
    "--level", "debug",
    "--predicate", 'subsystem == "info.marcel-dierkes.KeepingYouAwake" AND category == "SleepWakeTimer"',
  }
  local task
  task = hs.task.new("/usr/bin/log", function(exitCode, stdout, stderr)
    if logStreamTask == task then
      logStreamTask = nil
    end
    if not stopping then
      if stderr and stderr ~= "" then
        logline("w", "log stream stderr: %s", tostring(stderr):sub(1, 300))
      end
      logline("w", "log stream exited (code %s); restarting in %ds", tostring(exitCode), STREAM_RESTART_DELAY)
      restartTimer = hs.timer.doAfter(STREAM_RESTART_DELAY, function()
        restartTimer = nil
        startLogStream()
      end)
    end
  end, function(_, stdout)
    if stdout and #stdout > 0 then
      logStreamBuffer = logStreamBuffer .. stdout
      while true do
        local nl = logStreamBuffer:find("\n", 1, true)
        if not nl then
          break
        end
        local line = logStreamBuffer:sub(1, nl - 1)
        logStreamBuffer = logStreamBuffer:sub(nl + 1)
        if line:find("will activate", 1, true) then
          observe("activated")
        elseif line:find("did deactivate", 1, true) then
          observe("deactivated")
        end
      end
    end
    return true
  end, args)

  if not task then
    logline("e", "failed to create log stream task")
    return
  end
  logStreamTask = task
  if not task:start() then
    logStreamTask = nil
    logline("e", "failed to start log stream task")
  end
end

local initialState = checkActiveSync() and "activated" or "deactivated"
observedState = initialState

if lastSentState == nil then
  lastSentState = initialState
  hs.settings.set(STATE_KEY, lastSentState)
  logline("i", "baseline state: %s", lastSentState)
else
  logline("i", "loaded state: %s; current: %s", lastSentState, initialState)
  if initialState ~= lastSentState then
    reconcileSend()
  end
end

startLogStream()

watcher = hs.application.watcher.new(function(name, event, app)
  if event == hs.application.watcher.launched then
    if name == "KeepingYouAwake" then
      observe(checkActiveSync() and "activated" or "deactivated")
    end
  elseif event == hs.application.watcher.terminated then
    local isKya = false
    if app then
      local ok, bid = pcall(function()
        return app:bundleID()
      end)
      isKya = ok and bid == BUNDLE_ID
    end
    if isKya or observedState == "activated" then
      observe(checkActiveSync() and "activated" or "deactivated")
    end
  end
end)
watcher:start()

reconcileTimer = hs.timer.doEvery(RECONCILE_INTERVAL, function()
  observe(checkActiveSync() and "activated" or "deactivated")
end)

local previousShutdownCallback = hs.shutdownCallback
hs.shutdownCallback = function()
  stopping = true
  if watcher then
    watcher:stop()
    watcher = nil
  end
  if reconcileTimer then
    reconcileTimer:stop()
    reconcileTimer = nil
  end
  if retryTimer then
    retryTimer:stop()
    retryTimer = nil
  end
  if restartTimer then
    restartTimer:stop()
    restartTimer = nil
  end
  if logStreamTask then
    logStreamTask:terminate()
    logStreamTask = nil
  end
  if type(previousShutdownCallback) == "function" then
    previousShutdownCallback()
  end
end

return {}
