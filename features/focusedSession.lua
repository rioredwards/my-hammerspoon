-- Focused agent session: which Claude Code or Codex chat is on screen right now.
-- Writes it to a state file any tool can read (FOCUSED_SESSION_FILE).
--
-- State file: the last agent session that was in front, kept when focus moves to
-- another app (so a picker that steals focus still knows it):
--   { v = 1, agent = "claude" | "codex", session = id, title, frontmost = true when that session's app is still in front,
--     focused_at = when it became the focused session, updated_at,
--     recent = [{ agent, session, focused_at }] newest first, capped at FOCUSED_SESSION_RECENT_MAX }
-- Keys are absent when unknown (no agent session seen yet, or no Codex thread
-- matched the window title).
--
-- Claude desktop: the window title is always "Claude", so the session comes from
-- the app's own session store, where `lastFocusedAt` is bumped each time a
-- session is switched into. Codex (inside ChatGPT.app): the window title is the
-- thread name.

local M = {}

local ctx = nil
local appWatcher = nil
local storeWatcher = nil
local claudeTask = nil
local pendingPaths = {}
local scanPending = true
local chatgptFilter = nil
local statePath = nil
local last = nil -- { agent, session, title, focusedAt }
local writtenKey = nil

-- path -> { focusedAt, title, session }
local claudeSessions = {}

-- "agent|session" -> ISO focus time (UTC ISO strings sort by time). Codex has no
-- focus store, so its entries only come from this history, kept across reloads.
local recent = {}

local function mostRecentClaudeSession()
  local best = nil
  for _, s in pairs(claudeSessions) do
    if not best or s.focusedAt > best.focusedAt then
      best = s
    end
  end
  return best
end

-- Codex thread id for a window title (the thread's name). Names can repeat, so
-- the most recently updated live thread wins.
local function codexThreadId(name)
  local db = hs.sqlite3.open((ctx.constants.CODEX_STATE_DB:gsub("^~", os.getenv("HOME"))), hs.sqlite3.OPEN_READONLY)
  if not db then
    ctx.log.console.warn("focusedSession: cannot open Codex state db")
    return nil
  end
  local st = db:prepare("select id from threads where name = ? and archived = 0 order by updated_at_ms desc limit 1")
  local id = nil
  if st then
    st:bind_values(name)
    for row in st:nrows() do
      id = row.id
    end
    st:finalize()
  end
  db:close()
  return id
end

-- Returns the focused session ({ agent, session, title }) or nil, plus the app name.
local function currentFocus()
  local app = hs.application.frontmostApplication()
  local appName = app and app:name() or "?"

  if appName == "Claude" then
    local s = mostRecentClaudeSession()
    if s then
      return { agent = "claude", session = s.session, title = s.title }, appName
    end
  elseif appName == "ChatGPT" then
    local win = app:focusedWindow()
    local title = win and win:title() or ""
    if title ~= "" then
      return { agent = "codex", session = codexThreadId(title), title = title }, appName
    end
  end

  return nil, appName
end

local function iso(t)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", t)
end

-- Newest first, capped. Claude entries take the store's lastFocusedAt when newer.
local function recentList()
  local times = {}
  for k, t in pairs(recent) do
    times[k] = t
  end
  for _, s in pairs(claudeSessions) do
    if s.session and s.focusedAt > 0 then
      local k, t = "claude|" .. s.session, iso(math.floor(s.focusedAt / 1000))
      if not times[k] or t > times[k] then
        times[k] = t
      end
    end
  end
  local list = {}
  for k, t in pairs(times) do
    local agent, session = k:match("^([^|]+)|(.+)$")
    list[#list + 1] = { agent = agent, session = session, focused_at = t }
  end
  table.sort(list, function(a, b)
    return a.focused_at > b.focused_at
  end)
  local max = ctx.constants.FOCUSED_SESSION_RECENT_MAX
  for i = #list, max + 1, -1 do
    list[i] = nil
  end
  return list
end

-- Seed the history from the last state file so a reload keeps Codex entries.
local function loadRecent()
  if not hs.fs.attributes(statePath) then
    return
  end
  local data = assert(hs.json.read(statePath), "focusedSession: unreadable " .. statePath)
  for _, r in ipairs(data.recent or {}) do
    recent[r.agent .. "|" .. r.session] = r.focused_at
  end
end

local function writeState(frontmost)
  local now = os.time()
  local state = {
    v = 1,
    agent = last and last.agent,
    session = last and last.session,
    title = last and last.title,
    frontmost = frontmost,
    focused_at = last and iso(last.focusedAt),
    updated_at = iso(now),
    recent = recentList(),
  }
  local tmp = statePath .. ".tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(hs.json.encode(state))
  f:close()
  assert(os.rename(tmp, statePath))
end

local function refresh(forceWrite)
  local focus, appName = currentFocus()
  if appName == "Claude" and not focus and (scanPending or claudeTask) then
    return
  end
  if focus then
    local same = last and last.agent == focus.agent
      and (focus.session and focus.session == last.session or (not focus.session and focus.title == last.title))
    focus.focusedAt = same and last.focusedAt or os.time()
    if not same and focus.session then
      recent[focus.agent .. "|" .. focus.session] = iso(focus.focusedAt)
    end
    last = focus
  end
  local frontmost = focus ~= nil
  local key = last and table.concat({ last.agent, tostring(last.session), tostring(last.title), tostring(frontmost) }, "|")
    or tostring(frontmost)
  if key ~= writtenKey or forceWrite == true then
    writtenKey = key
    writeState(frontmost)
  end

end

-- Serialize worker runs and coalesce watcher events by path. A change observed
-- during a run belongs to the next batch, even if the worker already read it.
local function readClaudeSessions(root)
  if claudeTask or (not scanPending and not next(pendingPaths)) then
    return
  end

  local scan, batch = scanPending, pendingPaths
  local paths = {}
  for path in pairs(batch) do
    paths[#paths + 1] = path
  end
  scanPending, pendingPaths = false, {}

  local function failed(message)
    claudeTask = nil
    scanPending = scan
    for path in pairs(batch) do
      pendingPaths[path] = true
    end
    ctx.log.console.error("focusedSession: " .. message)
  end

  local args = {
    hs.configdir .. "/features/focusedSessionStore.py",
    statePath .. ".claude-index",
    root,
    tostring(os.time() - ctx.constants.FOCUSED_SESSION_SCAN_DAYS * 86400),
  }
  if scan then
    args[#args + 1] = "--scan"
  end

  claudeTask = hs.task.new("/usr/bin/python3", function(code, stdout, stderr)
    if code ~= 0 then
      failed("Claude session reader exited " .. code .. ": " .. stderr)
      return
    end

    local ok, data = pcall(hs.json.decode, stdout)
    if not ok or type(data) ~= "table" or type(data.sessions) ~= "table"
      or type(data.removed) ~= "table" or type(data.scanned) ~= "boolean" then
      failed("Claude session reader returned invalid JSON")
      return
    end

    claudeTask = nil
    local changed = false
    local function remove(path)
      if not pendingPaths[path] and claudeSessions[path] then
        claudeSessions[path] = nil
        changed = true
      end
    end
    for _, path in ipairs(data.removed) do
      remove(path)
    end
    for path in pairs(data.scanned and claudeSessions or batch) do
      if not data.sessions[path] then
        remove(path)
      end
    end
    for path, session in pairs(data.sessions) do
      local previous = claudeSessions[path]
      if not pendingPaths[path] and (not previous or previous.focusedAt ~= session.focusedAt
        or previous.session ~= session.session or previous.title ~= session.title) then
        claudeSessions[path] = session
        changed = true
      end
    end
    readClaudeSessions(root)
    refresh(changed)
  end, args)

  if not claudeTask or not claudeTask:setInput(hs.json.encode(paths) .. "\n"):start() then
    failed("could not start the Claude session reader")
  end
end

function M.init(context)
  local result = require "core.utils.result"
  ctx = context

  local root = ctx.constants.CLAUDE_SESSIONS_DIR:gsub("^~", os.getenv("HOME"))
  if not hs.fs.attributes(root) then
    return result.fail("STORE_MISSING", "Claude session store not found: " .. root, { level = "warn" })
  end

  statePath = ctx.constants.FOCUSED_SESSION_FILE:gsub("^~", os.getenv("HOME"))
  hs.fs.mkdir(statePath:match("^(.*)/[^/]+$"))

  loadRecent()

  storeWatcher = hs.pathwatcher.new(root, function(paths)
    for _, path in ipairs(paths) do
      if path:match("/local_[^/]+%.json$") then
        pendingPaths[path] = true
      end
    end
    readClaudeSessions(root)
  end):start()

  appWatcher = hs.application.watcher.new(function(_, event)
    if event == hs.application.watcher.activated then
      refresh()
    end
  end):start()

  chatgptFilter = hs.window.filter.new(false):setAppFilter("ChatGPT", {})
  chatgptFilter:subscribe({
    hs.window.filter.windowTitleChanged,
    hs.window.filter.windowFocused,
  }, refresh)

  readClaudeSessions(root)
  refresh()
  return result.ok()
end

return M
