-- Home Assistant's side of a fan: percentages, presets and oscillation. extend.fan owns the Control4 side.
require("lib.utils")
local bit = require("bit")
local contract = require("ha.contract")
local codec = require("ha.codec")
local Adapter = require("ha.endpoint-adapter")
local values = require("lib.values")
local persist = require("lib.persist")
local Fan = require("extend.fan")

local proxy = 5001
local presetKey = "HA.Fan.PresetSpeed"
local services = { on = "turn_on", off = "turn_off", toggle = "toggle" }
local definition = { family = "fan" }
local setSpeedFeature, oscillateFeature, presetFeature = 1, 2, 8
local oscillationOn, oscillationOff, presetPrefix = "Oscillation on", "Oscillation off", "Preset · "

-- Legacy fan thresholds and power-on setting carry over during migration.
definition.migrationSettings = {
  domain = "fan",
  properties = {
    ["Speed thresholds"] = function(value)
      return type(value) == "string" and #value <= 64 and (value == "" or value:match("^[%d,]+$") ~= nil)
    end,
    ["Power on speed"] = { ["Previous speed"] = true, ["Preset speed"] = true },
  },
}

function definition.supports(entity)
  return contract.entityDomain(entity) == "fan"
end

local function percent(value)
  if type(value) == "number" and value >= 0 and value <= 100 and value == math.floor(value) then
    return value
  end
end

local function reportedFeatures(features)
  if type(features) ~= "number" or features < 0 or features > 2147483647 or features ~= math.floor(features) then
    return 0
  end
  return features
end

-- The Control4 side of this driver's one fan.
local fan

local function speeds()
  return fan:speeds()
end

-- The speed settings choose among two or more speeds; the on/off package hides them.
definition.managedProperties = { "Speed thresholds", "Power on speed", "Toggle and button speed" }
function definition.offersProperty()
  return speeds() >= 2
end

-- Optional installer thresholds: the highest percentage of each speed below
-- the top one, as the legacy fan drivers saved them. Blank uses even steps.
local function thresholds(count)
  local raw = Properties["Speed thresholds"]
  if type(raw) ~= "string" or raw == "" or count < 2 then
    return nil
  end
  local list, last = {}, 0
  for item in (raw .. ","):gmatch("%s*([^,]*)%s*,") do
    local value = tonumber(item)
    if not value or value ~= math.floor(value) or value <= last or value >= 100 then
      return nil
    end
    list[#list + 1], last = value, value
  end
  return #list == count - 1 and list or nil
end

-- Even thresholds for count speeds, such as "33,66" for three, to show the format.
local function example(count)
  local steps = {}
  for speed = 1, count - 1 do
    steps[speed] = math.floor(speed * 100 / count)
  end
  return table.concat(steps, ",")
end

local function percentFor(speed, count)
  local steps = thresholds(count)
  if steps then
    return steps[speed] or 100
  end
  -- Home Assistant maps each ordered speed to its integer percentage boundary.
  return math.floor(speed * 100 / count)
end

-- Each speed covers the percentages up to its boundary, as Home Assistant maps them.
local function speedFor(percentage, count)
  for speed = 1, count - 1 do
    if percentage <= percentFor(speed, count) then
      return speed
    end
  end
  return count
end

local function presetModes(features, raw)
  if bit.band(features, presetFeature) == 0 or not codec.isArray(raw) or #raw > 64 then
    return {}
  end
  local names, seen = {}, {}
  for _, name in ipairs(raw) do
    if type(name) == "string" and #name > 0 and #name <= 120 and not name:find("%c") and not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names, seen
end

function definition.decode(raw, attributes)
  if raw ~= "on" and raw ~= "off" then
    return nil
  end
  local features = reportedFeatures(attributes.supported_features)
  -- A fan without speed control turns on at any speed.
  local onOff = bit.band(features, setSpeedFeature) == 0
  local on = raw == "on"
  local percentage, speed
  if not on then
    percentage, speed = 0, 0
  elseif onOff then
    speed = 1
  else
    local reported = percent(attributes.percentage)
    if reported and reported > 0 then
      percentage = reported
      speed = speedFor(percentage, speeds())
    end
  end
  local label = not on and "Off" or percentage and ("On · " .. percentage .. "%") or "On"
  local canOscillate = bit.band(features, oscillateFeature) ~= 0
  local oscillating
  if canOscillate and type(attributes.oscillating) == "boolean" then
    oscillating = attributes.oscillating
  end
  local presets, known = presetModes(features, attributes.preset_modes)
  return {
    on = on,
    percentage = percentage,
    speed = speed,
    onOff = onOff,
    label = label,
    canOscillate = canOscillate,
    oscillating = oscillating,
    presets = presets,
    preset = known and known[attributes.preset_mode] and attributes.preset_mode or nil,
  }
end

function definition.same(current, previous)
  return current.on == previous.on
    and current.percentage == previous.percentage
    and current.speed == previous.speed
    and current.onOff == previous.onOff
    and current.canOscillate == previous.canOscillate
    and current.oscillating == previous.oscillating
    and current.preset == previous.preset
    and table.concat(current.presets, "\n") == table.concat(previous.presets, "\n")
end

local function options(state)
  local list = {}
  if state then
    if state.canOscillate then
      list[#list + 1] = oscillationOn
      list[#list + 1] = oscillationOff
    end
    for _, name in ipairs(state.presets) do
      list[#list + 1] = presetPrefix .. name
    end
  end
  return list
end

local CANNOT_OSCILLATE = "This fan can't oscillate."

-- Why the fan can't take an option: it can't oscillate, or it has no such preset.
local function optionRefusal(adapter, state, option)
  if option == oscillationOn or option == oscillationOff then
    return adapter:refuse(CANNOT_OSCILLATE)
  elseif type(option) ~= "string" then
    return adapter:refuse("Choose an option for this fan.")
  elseif #state.presets == 0 then
    return adapter:refuse("This fan has no presets.")
  end
  local name = option:sub(1, #presetPrefix) == presetPrefix and option:sub(#presetPrefix + 1) or option
  return adapter:refuse(
    ("%s is not a preset this fan offers. Choose one of: %s."):format(name, table.concat(state.presets, ", "))
  )
end

local function setOption(adapter, option)
  local state = adapter:confirmed()
  if not state then
    return adapter:unready()
  end
  if state.canOscillate and (option == oscillationOn or option == oscillationOff) then
    return adapter:command("oscillate", { oscillating = option == oscillationOn })
  end
  for _, name in ipairs(state.presets) do
    if option == presetPrefix .. name then
      return adapter:command("set_preset_mode", { preset_mode = name })
    end
  end
  return optionRefusal(adapter, state, option)
end

-- The speed a power-on request starts at: nil lets Home Assistant resume.
local function onPercentage(state, fromButton)
  if not state or state.onOff then
    return nil
  end
  -- BP Fan sent full speed from Toggle and the Top button link.
  if fromButton and Properties["Toggle and button speed"] == "Full speed" then
    return 100
  end
  -- The legacy fans could start at the Control4 preset speed.
  if Properties["Power on speed"] == "Preset speed" then
    return percentFor(fan:preset(), speeds())
  end
end

-- Without a chosen starting speed, Home Assistant's own on and toggle apply.
local function powerAction(adapter, action, fromButton)
  local state = adapter:confirmed()
  local percentage = action ~= "off" and onPercentage(state, fromButton or action == "toggle")
  if not percentage then
    return adapter:command(services[action], {})
  elseif action == "toggle" and state.on then
    return adapter:command("turn_off", {})
  end
  return adapter:command("set_percentage", { percentage = percentage })
end

-- What extend.fan asks of this fan.
local function requests(adapter)
  local side = {}
  function side.state()
    return adapter:confirmed()
  end
  function side.request(_, change)
    if change.power then
      return powerAction(adapter, change.power, change.press)
    end
    return adapter:command("set_percentage", { percentage = percentFor(change.speed, speeds()) })
  end
  function side.refuse(_, message)
    return adapter:refuse(message)
  end
  function side.unready()
    return adapter:unready()
  end
  return side
end

local seededKey = "HA.Fan.SpeedsSeeded"

-- On the first suite start of a device updated from BP, keep BP's full-speed
-- Toggle and button. A device Quick Setup adds starts without an entity.
local function seedPredecessor()
  if persist:get(seededKey) then
    return
  end
  persist:set(seededKey, true)
  if (Properties["Entity ID"] or "") ~= "" then
    UpdateProperty("Toggle and button speed", "Full speed")
  end
end

-- New thresholds move the speed Control4 shows for the same percentage.
local function rethreshold(adapter)
  local state = adapter.state
  if not state or not state.percentage then
    return
  end
  local previous = {}
  for key, value in pairs(state) do
    previous[key] = value
  end
  state.speed = speedFor(state.percentage, speeds())
  adapter:publish(state, previous, "state")
end

function definition.install(adapter)
  seedPredecessor()
  fan = Fan.new(proxy, requests(adapter), { preset = presetKey })
  fan:bind(function(...)
    adapter:handle(...)
  end)
  adapter:handle(OPC, "Speed_thresholds", function()
    local count = speeds()
    if count >= 2 and (Properties["Speed thresholds"] or "") ~= "" and not thresholds(count) then
      adapter:refuse(
        ("Speed thresholds needs %d whole numbers from 1 to 99, each higher than the one before, such as %s."):format(
          count - 1,
          example(count)
        ) .. " The fan uses even steps until then."
      )
    end
    rethreshold(adapter)
  end)
  for name, action in pairs({ Turn_On = "on", Turn_Off = "off", Toggle = "toggle" }) do
    adapter:handle(EC, name, function()
      return powerAction(adapter, action)
    end)
  end
  adapter:handle(GCPL, "Set_Fan_Option", function(parameter)
    return parameter == "Option" and options(adapter:confirmed()) or {}
  end)
  adapter:handle(EC, "Set_Fan_Option", function(params)
    return setOption(adapter, params.Option)
  end)
  -- The legacy fans' Programming commands, kept under their names.
  adapter:handle(EC, "Oscillate", function(params)
    local state = adapter:confirmed()
    if not state then
      return adapter:unready()
    end
    local value = params.Oscillation
    if not state.canOscillate then
      return adapter:refuse(CANNOT_OSCILLATE)
    elseif value ~= "True" and value ~= "False" then
      return adapter:refuse("Choose True or False for Oscillation.")
    end
    return adapter:command("oscillate", { oscillating = value == "True" })
  end)
  adapter:handle(GCPL, "Set_Preset", function(parameter)
    local state = adapter:confirmed()
    return parameter == "Preset" and state and state.presets or {}
  end)
  adapter:handle(EC, "Set_Preset", function(params)
    return setOption(adapter, presetPrefix .. tostring(params.Preset))
  end)
  adapter:handle(TC, "IS_AVAILABLE", function()
    return adapter:confirmed() ~= nil
  end)
end

function definition.publish(state, previous, kind)
  values:update("Speed Reported", state ~= nil and state.percentage ~= nil, "BOOL")
  if state and state.percentage ~= nil then
    values:update("Speed Percent", state.percentage, "NUMBER")
  end
  if
    (state and state.canOscillate)
    or (previous and previous.canOscillate)
    or (kind == "initial" and values:getValue("Oscillation state"))
  then
    local oscillating = state and state.oscillating
    local status = oscillating == true and "On" or oscillating == false and "Off" or "Unavailable"
    values:update("Oscillation state", status, "STRING")
  end
  if
    (state and #state.presets > 0)
    or (previous and #previous.presets > 0)
    or (kind == "initial" and values:getValue("Fan preset"))
  then
    values:update("Fan preset", state and state.preset or "", "STRING")
  end
  fan:publish(state, previous)
  if kind == "lost" then
    C4:FireEventByID(1002)
  end
end

return {
  new = function()
    return Adapter.new(definition)
  end,
}
