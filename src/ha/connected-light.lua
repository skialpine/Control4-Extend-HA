local Observed = require("extend.observed_light")
local Settle = require("extend.settle")
-- A connected Control4 light owns its own level, presets, scenes and ramps.
local contract = require("ha.contract")
local ids = require("ha.identities")
local foundation = require("ha.foundation")
local metrics = require("ha.performance").shared
local deviceData = require("ha.device-data")
require("lib.utils")

local Target = {}
Target.__index = Target
local CLASS = "BUTTON_LINK"
local POWER, CAPS = Observed.POWER, Observed.CAPS
local ROLES = { "top", "toggle", "bottom" }
local RETRY_TIMER = "HA.Connected.Target"
local RELEASE_RETRIES = 3
local TRACE_LABEL = "Linked light trace"
-- Why a command was not sent to the linked light: the trace's words, and the
-- result Last Command Result explains (ha.setup-page).
local NOT_SENT = {
  unreachable = { "the linked light has no current state", "connected_unreachable" },
  level = { "the requested brightness is missing or invalid", "connected_level_invalid" },
  rate = { "the requested transition time is out of range", "connected_rate_invalid" },
  onOff = { "the linked light supports only on and off", "connected_no_fade" },
  ramp = { "the linked light does not support timed brightness changes", "connected_no_fade" },
  color = { "the color request is invalid or unsupported by the linked light", "connected_color_unsupported" },
  stop = { "the linked light does not support stopping that transition", "connected_stop_unsupported" },
  command = { "unsupported command", "connected_not_sent" },
  busy = { "another linked command is being sent", "connected_not_sent" },
  selection = { "the selected connection changed", "connected_links_changed" },
  unverified = { "the connections could not be verified", "connected_links_changed" },
  links = { "the connections changed", "connected_links_changed" },
  director = { "Director did not accept the command", "connected_not_sent" },
}

local boolean = Observed.boolean

local function own()
  return tonumber(C4:GetDeviceID())
end

local function peers(ownIds)
  local me = own()
  local bindings = GetDeviceBindings(me, nil, false, nil, CLASS)
  local result = {}
  for _, role in ipairs(ROLES) do
    local id = ids.targetLinks[role]
    local binding = bindings[id]
    local peer = binding and binding.boundprovider and binding.boundprovider.bound
    local device = peer and tonumber(peer.deviceid)
    local targetBinding = peer and tonumber(peer.bindingid)
    if
      contract.integer(device)
      and device ~= me
      and not (ownIds and ownIds[device])
      and contract.integer(targetBinding)
    then
      result[role] = { role = role, binding = id, device = device, targetBinding = targetBinding }
    end
  end
  return result
end

local function samePeer(a, b)
  return a and b and a.binding == b.binding and a.device == b.device and a.targetBinding == b.targetBinding
end

-- A failed lookup leaves ownership unknown. A successful lookup can rule out
-- the old peer and retire its cleanup without sending a release.
local function currentPeer(link, ownIds)
  local ok, live = pcall(peers, ownIds)
  if ok then
    return samePeer(link, live[link.role]) == true
  end
end

local function sameLinks(left, right)
  for _, role in ipairs(ROLES) do
    if (left[role] or right[role]) and not samePeer(left[role], right[role]) then
      return false
    end
  end
  return true
end

local function stillBound(link)
  return tonumber(C4:GetBoundProviderDevice(own(), link.binding)) == link.device
end

local function read(device, variable)
  local ok, value = pcall(C4.GetDeviceVariable, C4, device, variable)
  if ok then
    return value, true
  end
  return nil, false
end

local function ownProxySet()
  local result = { [own()] = true }
  for _, id in ipairs({ C4:GetProxyDevicesById(own()) }) do
    result[tonumber(id) or id] = true
  end
  return result
end

local function rootOf(device)
  local found = C4:GetDevices({ DeviceIds = tostring(device) }) or {}
  local item = found[device] or found[tostring(device)]
  local protocol = item and type(item.protocol) == "table" and next(item.protocol)
  return tonumber(protocol) or device
end

local function backedBySuite(device)
  local root = rootOf(device)
  local model = deviceData.get(root, "model")
  return model == ids.packages.interimLight.model
    or (
      model == ids.packages.light.model
      and GetDeviceBindings(root, nil, false, nil, ids.coordinatorClass)[ids.lightCoordinatorBinding] ~= nil
    )
end

local function resolve(link, ownIds)
  local device = link.device
  local valid, seen = {}, {}
  local function consider(candidate)
    candidate = tonumber(candidate)
    if contract.integer(candidate) and not ownIds[candidate] and not seen[candidate] then
      seen[candidate] = true
      if boolean(read(candidate, POWER)) ~= nil and not backedBySuite(candidate) then
        valid[#valid + 1] = candidate
      end
    end
  end
  for _, id in ipairs({ C4:GetProxyDevicesById(device) }) do
    consider(id)
  end
  if #valid == 0 then
    consider(device)
  end
  return #valid == 1 and valid[1] or nil, #valid > 1
end

function Target.new(changed, releaseFailed)
  return setmetatable({ changed = changed, releaseFailed = releaseFailed, links = {}, held = {} }, Target)
end

function Target:linked()
  return next(self.links) ~= nil
end

function Target:_tracing()
  return foundation.canLogDiagnostic(TRACE_LABEL)
end

function Target:_trace(message)
  foundation.logDiagnostic(TRACE_LABEL, message)
end

function Target:_unwatch()
  local previous = self.target
  self.target = nil
  if not previous then
    return
  end
  Settle.cancel(previous.device)
  local debugFlags = OWVC.suppressDebug[previous.device]
  for variable in pairs(previous.watch) do
    pcall(UnregisterVariableListener, previous.device, variable)
    if debugFlags then
      debugFlags[variable] = nil
    end
  end
  if debugFlags and not next(debugFlags) then
    OWVC.suppressDebug[previous.device] = nil
  end
end

function Target:_publish()
  local state = self:state()
  local previous = self.current
  self.current = state
  if self:_tracing() and previous and previous.id == state.id then
    local report, before = state.report, previous.report
    if report and (not before or before.on ~= report.on or before.level ~= report.level) then
      local level = report.level and (" at %g%%"):format(report.level * 100) or ""
      self:_trace("Linked light reported " .. (report.on and "On" or "Off") .. level)
    end
  end
  self.changed(state)
end

function Target:_seed(target)
  target.loading = true
  for _, variable in ipairs(Observed.variables) do
    if self.target ~= target then
      return
    end
    local value, readable = read(target.device, variable)
    target.values[variable] = value
    if (value ~= nil or not readable) and not target.watch[variable] then
      local flags = OWVC.suppressDebug[target.device] or {}
      OWVC.suppressDebug[target.device] = flags
      flags[variable] = true
      target.watch[variable] = true
      local ok = pcall(RegisterVariableListener, target.device, variable, function(_, _, current)
        if self.target ~= target or not stillBound(target.link) then
          return
        end
        local timing = metrics:start("connected.feedback")
        -- Not the level, which can arrive while the light still shows as off.
        if variable == POWER and boolean(current) ~= boolean(target.values[POWER]) then
          Settle.reported(target.device)
        end
        target.values[variable] = current
        if not target.loading then
          if variable == CAPS then
            self:_seed(target)
          else
            self:_publish()
          end
        end
        metrics:finish(timing, "ok")
      end)
      if not ok then
        pcall(UnregisterVariableListener, target.device, variable)
        target.watch[variable] = nil
        flags[variable] = nil
      end
    end
  end
  target.loading = false
  self:_publish()
end

function Target:readLinks()
  self.ownIds = ownProxySet()
  local current = peers(self.ownIds)
  if not sameLinks(current, self.links) then
    CancelTimer(RETRY_TIMER)
    self.retries = 0
  end
  self.links = current
  return self:linked()
end

function Target:setEnabled(value)
  if value and self.destroyed then
    return
  end
  local previous = self.enabled
  self.enabled = value
  if not value then
    CancelTimer(RETRY_TIMER)
    self:_unwatch()
    self.reason, self.name, self.current, self.retries = nil, nil, nil, 0
    self:release()
  elseif not previous then
    self:refresh(true)
  end
end

function Target:refresh(resolveLinks)
  if not self.enabled then
    return
  end
  if resolveLinks then
    local ownIds, target, ambiguous = self.ownIds or ownProxySet(), nil, false
    local chosen = self.links[self.preferredAppRole]
    if chosen then
      target, ambiguous = resolve(chosen, ownIds)
    elseif not self.preferredAppRole then
      local byDevice = {}
      for _, role in ipairs(ROLES) do
        local link = self.links[role]
        if link and not byDevice[link.device] then
          byDevice[link.device] = true
          local candidate, multiple = resolve(link, ownIds)
          if multiple or (chosen and (not candidate or candidate ~= target)) then
            ambiguous = true
          elseif not chosen then
            target, chosen = candidate, link
          end
        end
      end
    end
    if ambiguous then
      self.reason, target = "choose_link", nil
    elseif chosen then
      self.reason = "waiting_target"
    else
      self.reason = self.preferredAppRole and "choose_paddle" or "choose_link"
    end
    self.name = chosen and not ambiguous and C4:GetDeviceDisplayName(chosen.device) or nil
    if target then
      CancelTimer(RETRY_TIMER)
      self.retries = 0
    elseif self.reason == "waiting_target" and (self.retries or 0) < 3 then
      self.retries = (self.retries or 0) + 1
      SetTimer(RETRY_TIMER, 500 * self.retries, function()
        self:readLinks()
        self:refresh(true)
      end)
    end
    if not self.target or self.target.device ~= target or not samePeer(self.target.link, chosen) then
      self:_unwatch()
      if target then
        self.target = {
          device = target,
          link = chosen,
          name = C4:GetDeviceDisplayName(target),
          values = {},
          watch = {},
        }
        local created = self.target
        Settle.wait(rootOf(target), target, function()
          if self.target == created then
            self:_publish()
          end
        end)
      end
    else
      return
    end
  end
  if self.target then
    self:_seed(self.target)
  else
    self:_publish()
  end
end

function Target:state()
  local target = self.target
  if not target then
    return { reason = self.reason, name = self.name }
  end
  if not target.caps or target.capsSource ~= target.values[CAPS] then
    target.capsSource = target.values[CAPS]
    target.caps = Observed.capabilities(target.capsSource, target.device)
  end
  local state = Observed.state(target.values, target.caps, Settle.ready(target.device))
  state.id, state.name = target.device, target.name
  state.reason = not state.ready and self.reason or nil
  return state
end

function Target:_send(operation, command, parameters)
  local target = self.target
  if self.sending then
    return false, "busy"
  end
  if not target or not samePeer(target.link, self.links[target.link.role]) then
    return false, "selection"
  end
  local readOK, live = pcall(peers, self.ownIds)
  if not readOK then
    return false, "unverified"
  end
  if not sameLinks(self.links, live) then
    return false, "links"
  end
  local span = metrics:start(operation)
  self.sending = true
  local ok, result = pcall(SendToDevice, target.device, command, parameters or {})
  self.sending = false
  local sent = ok and result ~= false
  metrics:finish(span, sent and "accepted" or "failed")
  return sent, not sent and "director" or nil
end

Target.handlesCommand = Observed.handles

function Target:isAppTarget(device)
  local target = self.target
  return target ~= nil and (target.device == device or target.link.device == device)
end

-- Returns whether the command was sent, the On preset it used, and, when it
-- was not sent, the result that explains why in Last Command Result.
function Target:command(command, params, onPreset)
  local operation, forwarded, data, preset = Observed.route(self.current, command, params, onPreset)
  local sent, reason = false, forwarded
  if operation then
    sent, reason = self:_send("connected." .. operation, forwarded, data)
  end
  local why = not sent and NOT_SENT[reason] or nil
  if self:_tracing() and Target.handlesCommand(command) then
    local request = command .. Observed.details(command, params)
    if sent then
      self:_trace(request .. " forwarded as " .. forwarded .. (data and Observed.details(forwarded, data) or ""))
    else
      self:_trace(request .. " not forwarded: " .. why[1])
    end
  end
  return sent, preset, why and why[2]
end

function Target:traceOnColorSkipped()
  if self:_tracing() then
    self:_trace("SET_COLOR_TARGET not forwarded: the linked light applies its own On preset")
  end
end

function Target:_paddle(link, command)
  local span = metrics:start("connected.paddle")
  local ok, result = pcall(SendToProxy, link.binding, command, {}, "COMMAND")
  local sent = ok and result ~= false
  metrics:finish(span, sent and "accepted" or "failed")
  if self:_tracing() then
    self:_trace(link.role .. " button " .. command .. (sent and " forwarded" or " failed"))
  end
  return sent
end

-- Leaving connected mode blocks new presses but does not retire cleanup for
-- a press already sent. Each retry checks the actual original binding.
function Target:_release(role, hold, peerUnknown)
  if self.held[role] ~= hold then
    return
  end
  local timer = "HA.Connected.Release." .. role
  CancelTimer(timer)
  self.held[role] = nil
  local matches
  if not peerUnknown then
    matches = currentPeer(hold.link, self.ownIds)
  end
  if matches == false then
    return
  end
  local sent = matches and self:_paddle(hold.link, "DO_RELEASE")
  if sent or self.held[role] or self.destroyed or not samePeer(hold.link, self.links[role]) then
    return
  end
  self.held[role] = hold
  hold.retries = (hold.retries or 0) + 1
  if hold.retries <= RELEASE_RETRIES then
    SetTimer(timer, 100 * hold.retries, function()
      self:_release(role, hold)
    end)
  elseif hold.retries == RELEASE_RETRIES + 1 and self.releaseFailed then
    self.releaseFailed()
  end
end

function Target:release(buttonId)
  for role, hold in pairs(self.held) do
    if not buttonId or hold.buttonId == buttonId then
      self:_release(role, hold)
    end
  end
end

-- Feedback uses the selected paddle, which may control a different light than the app.
function Target:feedbackLink(role)
  local link = self.links[role]
  return self.enabled and link and currentPeer(link, self.ownIds) and link or nil
end

function Target:button(role, action, buttonId)
  local link = self.links[role]
  if not self.enabled or not link then
    return false
  end
  local held = self.held[role]
  local matches = currentPeer(link, self.ownIds)
  if not matches then
    if matches == nil and action == "release" and held and held.buttonId == buttonId then
      self:_release(role, held, true)
    end
    return false
  end
  if held and not samePeer(held.link, link) then
    self:_release(role, held)
    held = nil
  end
  if held and held.retries and action ~= "release" then
    self:_release(role, held)
    return false
  end
  if (action == "press" or action == "click") and not held then
    held = { link = link, buttonId = buttonId }
    self.held[role] = held
    local sent = self:_paddle(link, "DO_PUSH")
    if self.held[role] ~= held or not self.enabled or not samePeer(link, self.links[role]) then
      return false
    end
    if not sent then
      self:release(buttonId)
      return false
    end
    if action == "press" then
      return true
    end
    -- DO_PUSH may run programming before returning. Complete a tap only
    -- after making sure its original peer is still on the binding.
    if not currentPeer(link, self.ownIds) then
      self:_release(role, held)
      return false
    end
  end
  if held and held.buttonId == buttonId and (action == "click" or action == "release") then
    self.held[role] = nil
    local sent = self:_paddle(link, action == "click" and "DO_CLICK" or "DO_RELEASE")
    if not sent and not self.held[role] and not self.destroyed and samePeer(link, self.links[role]) then
      self.held[role] = held
      self:release(buttonId)
    end
    return sent
  end
  return false
end

function Target:destroy()
  self.destroyed = true
  self.releaseFailed = nil
  self:setEnabled(false)
  self.changed = function() end
end

return Target
