-- HA Blinds' Home Assistant side: what a cover reports as extend.blind's state, and its requests as cover
-- services. extend.blind owns the Control4 side.
local Blind = require("extend.blind")
local cover = require("ha.cover-controls")
local M = {}

local proxy = 5001
-- Home Assistant may still have moved the cover after one of these results.
local unanswered = { timeout = true, disconnected = true }

local function report(adapter, state, answer)
  local axis = adapter.coverAxis
  adapter.blind:publish({
    level = cover.level(state, axis),
    moving = cover.movement(state, axis),
    aspect = axis == cover.slats and "tilt" or "lift",
    position = cover.positional(state, axis) and state[axis.level] ~= nil,
    go = cover.canSetPosition(state, axis),
    stop = cover.has(state, axis.stop),
    ends = cover.has(state, axis.open) and cover.has(state, axis.close),
  }, nil, tostring(adapter.entity) .. "/" .. axis.level, answer)
  adapter.coverDirection = adapter.blind.direction
end

local function requests(adapter)
  local side = {}
  function side.request(_, change, refused)
    local action = adapter.coverAxis[change.op == "go" and "set" or change.op]
    local request, parameters = cover.request(adapter:confirmed(), action, change.level)
    adapter.coverSent = adapter:command(request, parameters, function(result)
      if result ~= "accepted" and not unanswered[result] then
        refused()
      end
    end)
  end
  -- Home Assistant sends each new state, so the one held answers a read.
  function side.read()
    -- The library starts its wait for the answer after this returns.
    SetTimer("BlindRead", 1, function()
      local state = adapter:confirmed()
      if state then
        report(adapter, state, true)
      end
    end)
  end
  return side
end

-- definition.move: a command for the axis the proxy shows goes through the
-- library, so it knows the target. The other axis moves without it.
function M.move(adapter, action, parameters)
  local axis, blind = adapter.coverAxis, adapter.blind
  adapter.coverSent = false
  if action == axis.stop then
    blind:stop()
  elseif action == axis.open or action == axis.close then
    blind:go(action == axis.open and 100 or 0)
  elseif action == axis.set then
    blind:go(parameters[axis.parameter])
  else
    return adapter:command(action, parameters)
  end
  return adapter.coverSent
end

function M.publish(adapter, state, kind)
  if kind == "initial" then
    return adapter.blind:start()
  elseif not state then
    adapter.coverDirection = nil
    return adapter.blind:publish(nil)
  end
  adapter.coverAxis = cover.axis(state, true)
  report(adapter, state)
end

function M.install(adapter)
  adapter.blind = Blind.new(proxy, requests(adapter))
  adapter:handle(RFP, proxy, function(_, command, parameters)
    local axis = cover.axis(adapter:confirmed(), true)
    if command == "SET_LEVEL_TARGET" then
      return cover.setLevel(adapter, axis, parameters.LEVEL_TARGET)
    elseif command == "LEVEL_TOGGLE" or command == "TOGGLE" then
      return cover.toggle(adapter, axis)
    end
    local actions = { OPEN = axis.open, UP = axis.open, CLOSE = axis.close, DOWN = axis.close, STOP = axis.stop }
    return cover.command(adapter, actions[command])
  end)
  local function settingChanged()
    local state = adapter:confirmed()
    if state then
      M.publish(adapter, state)
    end
  end
  adapter:handle(OPC, "Position_control", settingChanged)
  adapter:handle(OPC, "Control_method", settingChanged)
  cover.keypad(adapter, { [203] = "step" }, {}, true)
end

return M
