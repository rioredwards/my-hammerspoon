-- Run the display toggle without blocking Hammerspoon or its cue.

local M = {}
local ctx
local task

function HK_toggleMacBookDisplay()
  if task then return end

  local scriptPath = ctx.constants.MACBOOK_DISPLAY_TOGGLE_SCRIPT:gsub("^~", os.getenv("HOME"))
  task = hs.task.new(scriptPath, function(code, stdout, stderr)
    task = nil
    if code ~= 0 then
      ctx.log.console.error("MacBook display toggle: " .. stderr)
      ctx.notify("MacBook display toggle failed", "error")
      return
    end
    ctx.log.console.success("MacBook display: " .. stdout:gsub("%s+$", ""))
  end)
  if task then
    local env = task:environment()
    env.PATH = "/opt/homebrew/bin:" .. env.PATH
    task:setEnvironment(env)
    if task:start() then return end
  end
  task = nil
  ctx.log.all.error("Could not start the MacBook display toggle")
end

function M.init(context)
  ctx = context
  return require("core.utils.result").ok()
end

return M
