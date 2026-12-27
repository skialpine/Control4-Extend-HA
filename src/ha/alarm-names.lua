-- The installer's names for the arm modes. The security partition takes its names only from arm_states in this driver's
-- driver.xml, and reads them when the controller starts. So a changed name is written into the installed driver.xml, and
-- the screens show it after the next restart. A release brings the standard names back, and `apply` puts these in again.
require("lib.utils")
local log = require("lib.logging")
local persist = require("lib.persist")
local ownPackage = require("lib.own-package")
local file = require("ha.identities").packages.alarm_control_panel.file

local M = {}

local PARTITION = 5002
local STATUS, ATTEMPT = "Arm mode names", "ArmModeNamesAttempt"
local SAVING = "Saving the names. This takes about 5 minutes. Don't change settings or restart until then"
local LATER = "A newer version is waiting to load. The names are saved when it does"
local FAILED = "Not saved. The keypad keeps its old names. Change one to try again"
-- Saving reloads the driver, so it waits this long after a change for the installer to type the next name.
local SETTLE = 15000
local ARM_STATES = "<arm_states>(.-)</arm_states>"
M.standard = { "Home", "Away", "Night", "Vacation", "Custom Bypass" }
-- Control4's own armed home and armed away events, conditions and variables go by these names, in any case.
local COUNTED = { home = "Home", stay = "Home", away = "Away" }
local KEEP = ". Keep Home (or Stay) and Away for Control4's own Programming"
local WARNING = ". Warning: Control4's own Programming for armed %s stops working"
M.properties = {}
for index, standard in ipairs(M.standard) do
  M.properties[index] = "Name for arm " .. standard:lower()
end

local shown = M.standard

local function split(list)
  local names = {}
  for name in (list or ""):gmatch("[^,]+") do
    names[#names + 1] = name
  end
  if #names == 0 or #names > #M.standard then
    return nil
  end
  -- The screens keep the four modes of a BP alarm updated in place until the restart.
  for index = #names + 1, #M.standard do
    names[index] = M.standard[index]
  end
  return names
end

-- The names on the screens now. After a change they stay the old ones until the controller restarts.
local function partitionNames()
  local partition = next(C4:GetBoundConsumerDevices(C4:GetDeviceID(), PARTITION) or {})
  local ok, setup = pcall(SendUIRequest, partition, "GET_SETUP", {})
  return ok and type(setup) == "string" and split(setup:match("<arm_types>(.-)</arm_types>")) or nil
end

local function firstPanel()
  local own = tointeger(C4:GetDeviceID())
  for id in pairs(C4:GetDevicesByC4iName(file) or {}) do
    if tointeger(id) < own then
      return false
    end
  end
  return true
end

-- The names to use, or nil and what is wrong with them. A mode can't take another's standard name: Programming that arms
-- by that name would arm the wrong mode.
local function wanted()
  if not firstPanel() then
    return nil, "Not used. Type the names on the project's first HA Alarm Panel"
  end
  local names, owners = {}, { stay = "Home" }
  for _, standard in ipairs(M.standard) do
    owners[standard:lower()] = standard
  end
  for index, standard in ipairs(M.standard) do
    local name = tostring(Properties[M.properties[index]] or ""):match("^%s*(.-)%s*$")
    name = name == "" and standard or name
    local owner = owners[name:lower()]
    if owner and owner ~= standard then
      local taken = "Not saved. Arm %s can't be called %s: that name belongs to arm %s"
      return nil, taken:format(standard:lower(), name, owner:lower())
    elseif name:find('[%c,&<>"]') then
      return nil, string.format("Not saved. The name for arm %s can't have , & < > or \" in it", standard:lower())
    end
    owners[name:lower()], names[index] = standard, name
  end
  return names
end

-- The warning about a changed name that Control4 counts on, or "" when both are kept.
local function warning(names)
  local lost = {}
  for index, mode in ipairs({ "Home", "Away" }) do
    if COUNTED[names[index]:lower()] ~= mode then
      lost[#lost + 1] = mode:lower()
    end
  end
  return #lost == 0 and "" or WARNING:format(table.concat(lost, " and "))
end

-- Installs the driver again when its names are not the installer's, and says in Arm mode names where they stand.
local function apply()
  local names, problem = wanted()
  if not names then
    return problem
  end
  local list, xml = table.concat(names, ","), ownPackage.read("driver.xml")
  local installed = xml:match(ARM_STATES)
  if installed == list then
    persist:set(ATTEMPT, nil)
    local warned = warning(names)
    if list == table.concat(shown, ",") then
      return "In use" .. (warned == "" and KEEP or warned)
    end
    return "Restart the controller to show the new names" .. warned
  end
  -- Installing reloads the driver. If the names still aren't there afterwards, trying again would reload it forever.
  local attempt = C4:GetDriverConfigInfo("version") .. " " .. list
  if not installed or persist:get(ATTEMPT) == attempt then
    return FAILED
  end
  -- It is an attempt only once the update is sent: a restart during the wait before that loses the update. Without
  -- GetDriverFileName the reload can come before that is known here.
  if not C4.GetDriverFileName then
    persist:set(ATTEMPT, attempt)
  end
  xml = xml:gsub(ARM_STATES, function()
    return "<arm_states>" .. list .. "</arm_states>"
  end)
  UpdateProperty(STATUS, SAVING .. warning(names))
  ownPackage.install(file, "driver.xml", xml):next(function()
    persist:set(ATTEMPT, attempt)
  end, function(reason)
    log:error("The arm mode names could not be saved: %s", tostring(reason))
    -- Nothing was installed, so the next start may try again.
    local later = reason == ownPackage.NEWER
    if later then
      persist:set(ATTEMPT, nil)
    end
    UpdateProperty(STATUS, later and LATER or FAILED)
  end)
end

local function report()
  local status = apply()
  if status then
    UpdateProperty(STATUS, status)
  end
end

function M.start()
  shown = partitionNames() or split(ownPackage.read("driver.xml"):match(ARM_STATES)) or M.standard
  report()
end

function M.changed()
  persist:set(ATTEMPT, nil)
  local names, problem = wanted()
  UpdateProperty(STATUS, problem or "Saves 15 seconds after your last change" .. warning(names))
  SetTimer(STATUS, SETTLE, report)
end

-- What the screens call a mode, by its place in the list.
function M.name(index)
  return shown[index]
end

-- The place of the mode a screen or Programming asks for. Programming saved before a change still has the standard name.
function M.index(name)
  for _, names in ipairs({ shown, M.standard }) do
    for index, known in ipairs(names) do
      if known == name then
        return index
      end
    end
  end
end

-- The installer's name for a mode, or nil when it has the standard one.
function M.custom(index)
  return shown[index] ~= M.standard[index] and shown[index] or nil
end

return M
