-- My Controls HUD toggle via deep link

local M = {}

local ctx = nil

-- Links go straight to the running app's control channel, never through macOS
-- link routing: every checkout's dev Electron shares one app id, so a routed
-- link can open a bare Electron window from another checkout. If the app does
-- not answer, start it under pm2, wait until it is ready, then post again.
local ENSURE = os.getenv("HOME") .. "/dev/my-controls/scripts/ensure-running.sh"
local DEEPLINK = "http://127.0.0.1:7357/deeplink"
local POST_TIMEOUT = 0.5
local HEADERS = { ["content-type"] = "application/json" }

-- onDown runs when the app does not answer; nil means report the failure.
local function post(url, label, onDown)
  local settled = false
  local function down(why)
    if onDown then return onDown() end
    hs.alert.show("My Controls did not take " .. label .. ": " .. why)
    ctx.log.console.error("My Controls: " .. label .. ": " .. why)
  end
  local timer = hs.timer.doAfter(POST_TIMEOUT, function()
    if settled then return end
    settled = true
    down("no answer")
  end)
  hs.http.asyncPost(DEEPLINK, hs.json.encode({ url = url }), HEADERS, function(status, body)
    if settled then return end
    settled = true
    timer:stop()
    if status == 200 then
      ctx.log.console.log("My Controls: " .. label)
    elseif status < 0 then
      down("not running")
    else
      -- The app answered and refused the link: a real error, never a restart.
      hs.alert.show("My Controls rejected " .. label .. ": " .. tostring(body))
      ctx.log.console.error("My Controls: " .. label .. ": " .. tostring(body))
    end
  end)
end

local function openLink(url, label)
  post(url, label, function()
    hs.task.new("/bin/zsh", function(code, _, stderr)
      if code ~= 0 then
        hs.alert.show("My Controls did not start: " .. stderr)
        ctx.log.console.error("My Controls: " .. stderr)
        return
      end
      post(url, label)
    end, { "-lc", "'" .. ENSURE .. "'" }):start()
  end)
end

function HK_myControlsToggle()
  openLink("mycontrols-dev://window/toggle", "toggle")
end

function HK_agentAudioReader()
  openLink("mycontrols-dev://reader/toggle", "toggle Agent Audio reader")
end

function M.init(context)
  local result = require "core.utils.result"
  ctx = context
  ctx.log.console.success("My Controls feature initialized")
  return result.ok()
end

return M
