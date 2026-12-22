-- Straightaway Dashboard Feature
-- Menubar light for the Straightaway app: website, last release, tests on main,
-- and recent production errors. Display only; ~/scripts/sa-uptime does alerting.
--
-- Each check ends as ok, warn, error (the app has a problem) or unknown
-- (can't check: we couldn't find out). The dot shows the worst one. Access
-- reuses the `gh` login and `keyfor`, so no secrets live in this file.

local M = {}

-- ----------------------------------------------------------------------------
-- Config
-- ----------------------------------------------------------------------------

local CONFIG = {
  refreshSeconds = 120,
  -- Each health probe can wake the production database, which costs compute.
  uptimeSeconds = 900,
  commandTimeoutSeconds = 30,
  probeTimeoutSeconds = 20,
  -- Answers "Success" whenever this Mac is online.
  onlineUrl = "https://captive.apple.com/hotspot-detect.html",
  gh = "/opt/homebrew/bin/gh",
  keyfor = os.getenv("HOME") .. "/scripts/keyfor",
  sentryKeyName = "SENTRY_AUTH_TOKEN",
  repoOwner = "straightaway-cocktails",
  repoName = "straightaway-next",
  -- main is what production runs.
  ciWorkflow = "ci.yml",
  ciBranch = "main",
  productionUrl = "https://straightaway-next.vercel.app",
  healthPath = "/api/health",
  sentryOrg = "straightaway-yr",
  sentryProject = "straightaway-next",
  sentryProjectId = "4512579334504448",
  sentryQuery = "is%3Aunresolved+lastSeen%3A-24h",
  sentryErrorCount = 10,
}

local REPO = CONFIG.repoOwner .. "/" .. CONFIG.repoName

-- ----------------------------------------------------------------------------
-- State
-- ----------------------------------------------------------------------------

local menubarItem = nil
local refreshTimer = nil
local ctxRef = nil

local uptimeTimer = nil
local tasks = {} -- running hs.task objects, held so they are not collected

-- state[key] = { status = "ok"|"warn"|"error"|"unknown", detail, url, checkedAt }
local state = {}

local STATUS_ICON = {
  ok = "✅",
  warn = "⚠️",
  error = "❌",
  unknown = "⚪",
}

-- Worst-status-wins ordering for the aggregate menubar icon.
local STATUS_RANK = { error = 3, warn = 2, unknown = 1, ok = 0 }

-- Dot colors for the menubar status icon.
local STATUS_COLOR = {
  ok = { red = 0.30, green = 0.78, blue = 0.35, alpha = 1 },
  warn = { red = 0.98, green = 0.74, blue = 0.18, alpha = 1 },
  error = { red = 0.90, green = 0.27, blue = 0.24, alpha = 1 },
  unknown = { red = 0.55, green = 0.55, blue = 0.55, alpha = 1 },
}

local ICON_SIZE = 16
local iconCache = {}

-- Render a filled circle for `status` as an hs.image. Cached per status, so a
-- refresh that doesn't change the aggregate reuses the same image object.
local function statusIcon(status)
  if iconCache[status] then
    return iconCache[status]
  end
  local canvas = hs.canvas.new({ x = 0, y = 0, w = ICON_SIZE, h = ICON_SIZE })
  if not canvas then
    error("statusIcon: hs.canvas.new failed for status " .. tostring(status))
  end
  canvas[1] = {
    type = "circle",
    action = "fill",
    fillColor = STATUS_COLOR[status] or STATUS_COLOR.unknown,
    center = { x = ICON_SIZE / 2, y = ICON_SIZE / 2 },
    radius = ICON_SIZE / 2 - 3,
  }
  local img = canvas:imageFromCanvas()
  canvas:delete()
  iconCache[status] = img
  return img
end

-- ----------------------------------------------------------------------------
-- Helpers
-- ----------------------------------------------------------------------------

local function log(msg)
  if ctxRef and ctxRef.log then
    ctxRef.log.console.log("[Straightaway] " .. msg)
  end
end

-- Request URLs make menu rows unreadably long.
local function withoutUrls(text)
  return (text:gsub(" %(https?://%S+%)", ""):gsub(" %- https?://[^%s%)]+", ""))
end

local function cantCheck(reason)
  return { status = "unknown", detail = "can't check: " .. withoutUrls(reason) }
end

local function firstLine(text)
  return (text or ""):match("[^\r\n]+")
end

local function decode(body)
  local ok, data = pcall(hs.json.decode, body)
  if ok and type(data) == "table" then
    return data
  end
  return nil
end

-- Run a command without blocking. onOutput(stdout) on success; otherwise the
-- check is reported as "can't check" through done().
local function run(path, args, done, onOutput)
  local name = path:match("[^/]+$")
  local task, timeout
  local timedOut = false
  task = hs.task.new(path, function(exitCode, stdOut, stdErr)
    if timeout then
      timeout:stop()
    end
    tasks[task] = nil
    if timedOut then
      done(cantCheck(name .. " timed out"))
    elseif exitCode ~= 0 then
      done(cantCheck(firstLine(stdErr) or (name .. " exited " .. exitCode)))
    else
      onOutput(stdOut)
    end
  end, args)
  if not task or not task:start() then
    done(cantCheck(name .. " could not start (" .. path .. ")"))
    return
  end
  tasks[task] = true
  timeout = hs.timer.doAfter(CONFIG.commandTimeoutSeconds, function()
    timedOut = true
    task:terminate()
  end)
end

local function httpGet(url, headers, onResponse)
  hs.http.doAsyncRequest(url, "GET", nil, headers, function(httpStatus, body)
    onResponse(httpStatus, body or "")
  end, "ignoreLocalCache")
end

-- httpGet that gives up after probeTimeoutSeconds, answering with status -1.
local function probe(url, onResponse)
  local finished = false
  local timeout
  local function finish(httpStatus, body)
    if not finished then
      finished = true
      timeout:stop()
      onResponse(httpStatus, body)
    end
  end
  timeout = hs.timer.doAfter(CONFIG.probeTimeoutSeconds, function()
    finish(-1, "timed out")
  end)
  httpGet(url, {}, finish)
end

-- ----------------------------------------------------------------------------
-- Checks
-- ----------------------------------------------------------------------------
-- check(done) calls done({ status, detail, url? }) exactly once.

local function checkUptime(done)
  probe(CONFIG.productionUrl .. CONFIG.healthPath, function(httpStatus, body)
    if httpStatus < 0 then
      local reason = withoutUrls(firstLine(body) or tostring(httpStatus))
      probe(CONFIG.onlineUrl, function(onlineStatus, onlineBody)
        if onlineStatus == 200 and onlineBody:find("Success", 1, true) then
          done({ status = "error", detail = "down (" .. reason .. ")" })
        else
          done(cantCheck("this Mac is offline"))
        end
      end)
      return
    end
    local data = decode(body)
    if httpStatus == 200 and data and data.ok == true then
      done({ status = "ok", detail = "up" })
    else
      done({ status = "error", detail = "unhealthy (HTTP " .. httpStatus .. ")" })
    end
  end)
end

-- Vercel records each production deploy on GitHub, so `gh` covers this on a
-- Mac with no Vercel login.
local function checkDeploy(done)
  local query = string.format(
    '{repository(owner:"%s",name:"%s"){deployments(environments:["Production"],first:1,'
      .. "orderBy:{field:CREATED_AT,direction:DESC}){nodes{latestStatus{state logUrl}}}}}",
    CONFIG.repoOwner,
    CONFIG.repoName
  )
  run(CONFIG.gh, { "api", "graphql", "-f", "query=" .. query }, done, function(out)
    local data = decode(out)
    local repo = data and data.data and data.data.repository
    local node = repo and repo.deployments.nodes[1]
    if not node then
      done(cantCheck("no production deploy found"))
      return
    end
    local latest = node.latestStatus or { state = "PENDING" }
    local result
    if latest.state == "SUCCESS" then
      result = { status = "ok", detail = "live" }
    elseif latest.state == "FAILURE" or latest.state == "ERROR" then
      result = { status = "error", detail = "failed" }
    elseif latest.state == "PENDING" or latest.state == "QUEUED" or latest.state == "IN_PROGRESS" then
      result = { status = "warn", detail = "building" }
    else
      result = cantCheck("unexpected deploy state " .. latest.state)
    end
    result.url = latest.logUrl
    done(result)
  end)
end

local function checkCi(done)
  local args = {
    "run", "list", "-R", REPO,
    "--workflow", CONFIG.ciWorkflow,
    "--branch", CONFIG.ciBranch,
    "--status", "completed",
    "--limit", "20",
    "--json", "conclusion,url",
  }
  run(CONFIG.gh, args, done, function(out)
    for _, ciRun in ipairs(decode(out) or {}) do
      local conclusion = ciRun.conclusion
      -- cancelled means a newer push superseded the run.
      if conclusion ~= "skipped" and conclusion ~= "cancelled" then
        local result
        if conclusion == "success" then
          result = { status = "ok", detail = "passing" }
        else
          result = { status = "error", detail = "failing (" .. conclusion .. ")" }
        end
        result.url = ciRun.url
        done(result)
        return
      end
    end
    done(cantCheck("no finished run on " .. CONFIG.ciBranch))
  end)
end

local function checkSentry(done)
  run(CONFIG.keyfor, { CONFIG.sentryKeyName }, done, function(out)
    local url = string.format(
      "https://sentry.io/api/0/projects/%s/%s/issues/?query=%s&environment=production",
      CONFIG.sentryOrg,
      CONFIG.sentryProject,
      CONFIG.sentryQuery
    )
    local headers = { Authorization = "Bearer " .. out:gsub("%s+$", "") }
    httpGet(url, headers, function(httpStatus, body)
      local issues = httpStatus == 200 and decode(body)
      if not issues then
        done(cantCheck("Sentry answered HTTP " .. httpStatus))
        return
      end
      local count = #issues
      local status = "ok"
      if count >= CONFIG.sentryErrorCount then
        status = "error"
      elseif count > 0 then
        status = "warn"
      end
      local detail = count == 0 and "none in the last 24 hours" or (count .. " seen in the last 24 hours")
      done({ status = status, detail = detail })
    end)
  end)
end

local SERVICES = {
  { key = "uptime", label = "Website", url = CONFIG.productionUrl, check = checkUptime },
  {
    key = "deploy",
    label = "Last release",
    url = "https://vercel.com/straightaway/" .. CONFIG.repoName .. "/deployments",
    check = checkDeploy,
  },
  {
    key = "ci",
    label = "Tests on " .. CONFIG.ciBranch,
    url = "https://github.com/" .. REPO .. "/actions/workflows/" .. CONFIG.ciWorkflow,
    check = checkCi,
  },
  {
    key = "sentry",
    label = "Errors",
    url = string.format(
      "https://%s.sentry.io/issues/?project=%s&environment=production&query=%s",
      CONFIG.sentryOrg,
      CONFIG.sentryProjectId,
      CONFIG.sentryQuery
    ),
    check = checkSentry,
  },
}

local function runCheck(def)
  state[def.key] = state[def.key] or { status = "unknown", detail = "checking…" }
  def.check(function(result)
    result.url = result.url or def.url
    result.checkedAt = (os.date("%I:%M %p"):gsub("^0", ""))
    state[def.key] = result
    M.updateMenubar()
  end)
end

-- ----------------------------------------------------------------------------
-- Refresh + rendering
-- ----------------------------------------------------------------------------

function M.refreshAll()
  log("refreshing all checks")
  for _, def in ipairs(SERVICES) do
    runCheck(def)
  end
  M.updateMenubar()
end

local function refreshFrequent()
  for _, def in ipairs(SERVICES) do
    -- A website result that isn't ok is rechecked here so it clears quickly.
    if def.key ~= "uptime" or state.uptime.status ~= "ok" then
      runCheck(def)
    end
  end
end

-- Compute the aggregate (worst) status across all services.
local function aggregateStatus()
  local worst = "ok"
  local anyKnown = false
  for _, def in ipairs(SERVICES) do
    local s = state[def.key]
    if s then
      anyKnown = true
      if (STATUS_RANK[s.status] or 0) > (STATUS_RANK[worst] or 0) then
        worst = s.status
      end
    end
  end
  if not anyKnown then
    return "unknown"
  end
  return worst
end

function M.updateMenubar()
  if not menubarItem then
    return
  end
  -- Status rides on the icon, not the title. The title stays constant so
  -- Bartender keeps treating this as the same pinned item; only the icon
  -- pixels change. template=false stops macOS tinting the dot monochrome.
  menubarItem:setIcon(statusIcon(aggregateStatus()), false)
end

local function buildMenu()
  local menu = {}

  local agg = aggregateStatus()
  table.insert(menu, {
    title = STATUS_ICON[agg] .. "  Straightaway Status",
    disabled = true,
  })
  table.insert(menu, { title = "-" })

  for _, def in ipairs(SERVICES) do
    local s = state[def.key] or { status = "unknown", detail = "checking…" }
    local title = string.format("%s  %s: %s", STATUS_ICON[s.status], def.label, s.detail)
    if s.checkedAt then
      title = title .. "  ·  checked " .. s.checkedAt
    end
    local url = s.url or def.url
    table.insert(menu, {
      title = title,
      fn = function()
        hs.urlevent.openURL(url)
      end,
    })
  end

  table.insert(menu, { title = "-" })
  table.insert(menu, {
    title = "Refresh now",
    fn = function()
      M.refreshAll()
    end,
  })

  return menu
end

-- ----------------------------------------------------------------------------
-- Lifecycle
-- ----------------------------------------------------------------------------

function M.init(ctx)
  local result = require "core.utils.result"
  ctxRef = ctx

  menubarItem = hs.menubar.new()
  if not menubarItem then
    return result.fail("INIT_FAILED", "Failed to create menubar item")
  end

  -- Static title so Bartender/macOS can reliably pin this item. A title that
  -- changes with status makes Bartender treat each update as a new, unknown
  -- item and hide it -- so status lives on the icon instead.
  menubarItem:setTitle("🍹")
  menubarItem:setMenu(buildMenu)
  M.updateMenubar()

  -- Checks are async, so the first round can start now. (An unheld
  -- hs.timer.doAfter here can be collected before it fires.)
  M.refreshAll()
  refreshTimer = hs.timer.doEvery(CONFIG.refreshSeconds, refreshFrequent)
  uptimeTimer = hs.timer.doEvery(CONFIG.uptimeSeconds, function()
    runCheck(SERVICES[1])
  end)

  ctx.log.console.success("Straightaway Dashboard feature initialized")
  return result.ok()
end

-- For reading and poking the live light from `hs -c`.
M.config = CONFIG
M.state = state

return M
