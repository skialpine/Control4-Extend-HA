-- The installer's names for the alarm's arm modes, saved in the driver's own package.
local T = require("testlib")
local fixtures = require("ha_fixtures")
require("drivers-common-public.global.handlers")
require("lib.utils")

local PACKAGE = "HA.Alarm.Panel.c4z"
local STANDARD = "Home,Away,Night,Vacation,Custom Bypass"
local XML = "<devicedata><arm_states>" .. STANDARD .. "</arm_states></devicedata>"

T.section("The alarm's own names")
local installs, timer, setup = {}, nil, STANDARD
-- As on a controller, installing puts the new driver.xml in place and leaves the screens' names until a restart.
local driverXml = XML
local ownPackage = {
  read = function(name)
    return name == "driver.xml" and driverXml or ""
  end,
}
package.loaded["lib.own-package"] = ownPackage
local function install(package, name, contents)
  installs[#installs + 1] = package .. " " .. name
  driverXml = contents
  return resolve(nil)
end
ownPackage.install = install
function SetTimer(_, _, fn)
  timer = fn
end
function C4:GetDeviceID()
  return 100
end
local panels = { [100] = "Alarm" }
function C4:GetDevicesByC4iName(name)
  return name == PACKAGE and panels or nil
end
function C4:GetBoundConsumerDevices(_, binding)
  return binding == 5002 and { [102] = "Security" } or nil
end
ShimSetUIRequest(function(id, request)
  return id == 102 and request == "GET_SETUP" and "<setup><arm_types>" .. setup .. "</arm_types></setup>" or ""
end)

local told
local notifications = require("ha.notifications")
function notifications.deviceName()
  return "Alarm"
end
function notifications.notify(_, subject, message)
  told = { subject, message }
end

local rig
local function start()
  if rig then
    rig.owner:destroy()
  end
  package.loaded["ha.alarm-names"], package.loaded["ha.alarm-adapter"] = nil, nil
  rig = fixtures.adapter("ha.alarm-adapter", "alarm_control_panel.fixture", { project = true })
  rig.send("snapshot", "disarmed", { supported_features = 63 })
end
local function release()
  driverXml = XML
end
local function set(mode, name)
  Properties["Name for arm " .. mode] = name
  OPC["Name_for_arm_" .. mode:gsub(" ", "_")](name)
end
local function typed(mode, name)
  set(mode, name)
  timer()
end
local function status()
  return Properties["Arm mode names"]
end
local function installed()
  return driverXml:match("<arm_states>(.-)</arm_states>")
end
local function armed(name)
  local before = #rig.requests
  ReceivedFromProxy(5002, "PARTITION_ARM", { ArmType = name })
  return rig.requests[before + 1] and rig.lastRequest().service
end

function C4:UpdateProperty(name, value)
  Properties[name] = value
end
local KEEP = ". Keep Home (or Stay) and Away for Control4's own Programming"
local function warning(modes)
  return ". Warning: Control4's own Programming for armed " .. modes .. " stops working"
end
local WARNING = warning("home and away")

Properties["Arm mode names"] = ""
release()
start()
T.eq("empty names leave the package alone", { #installs, status() }, { 0, "In use" .. KEEP })

set("home", "Family")
set("away", " Leaving ")
T.eq("nothing is saved while the installer is typing", #installs, 0)
T.eq("who is warned at once", status(), "Saves 15 seconds after your last change" .. WARNING)
timer()
T.eq("then all of them are saved at once", installs, { PACKAGE .. " driver.xml" })
T.eq("in the order Control4 reads them", installed(), "Family,Leaving,Night,Vacation,Custom Bypass")
start()
T.eq(
  "the new names wait for a restart",
  { #installs, status() },
  { 1, "Restart the controller to show the new names" .. WARNING }
)
T.eq("the screens' names still arm until then", armed("Home"), "alarm_arm_home")
rig.send("state", "armed_home", { supported_features = 63 })
T.eq("and are reported", rig.lastNote("PARTITION_STATE").TYPE, "Home")

setup = installed()
start()
T.eq("a restart shows them", status(), "In use" .. WARNING)
T.eq("a new name arms its mode", { armed("Family"), armed("Leaving") }, { "alarm_arm_home", "alarm_arm_away" })
T.eq("Programming with the standard name still arms", armed("Away"), "alarm_arm_away")
rig.send("state", "armed_home", { supported_features = 63 })
T.eq("the partition reports the new name", rig.lastNote("PARTITION_STATE").TYPE, "Family")
T.eq("and so do notifications", told, { "Alarm: Armed Family", "Alarm is armed Family." })
rig.send("state", "disarmed", { supported_features = 63 })
rig.send("state", "armed_custom_bypass", { supported_features = 63 })
T.eq("which keep a standard one", told, { "Alarm: Armed custom bypass", "Alarm is armed custom bypass." })

release()
start()
T.eq("an update puts the names in again", { #installs, installed() }, { 2, setup })
start()
T.eq("once", { #installs, status() }, { 2, "In use" .. WARNING })

T.section("Names that can't be used")
typed("night", "home")
T.eq(
  "another mode's standard name",
  status(),
  "Not saved. Arm night can't be called home: that name belongs to arm home"
)
typed("night", "Family")
T.eq("a name given twice", status(), "Not saved. Arm night can't be called Family: that name belongs to arm home")
typed("night", "Stay")
T.eq(
  "Stay, which Control4 takes for Home",
  status(),
  "Not saved. Arm night can't be called Stay: that name belongs to arm home"
)
for _, character in ipairs({ ",", "&", "<", ">", '"', "\n" }) do
  typed("night", "Bed" .. character .. "late")
  T.eq("a name with " .. character, status(), "Not saved. The name for arm night can't have , & < > or \" in it")
end
T.eq("none is saved", #installs, 2)
typed("night", "Dormir à l'étage")
T.eq("any other letters are fine", installed(), "Family,Leaving,Dormir à l'étage,Vacation,Custom Bypass")

T.section("Names that don't stay saved are not saved forever")
installs = {}
function ownPackage.install()
  installs[#installs + 1] = PACKAGE
  return resolve(nil)
end
release()
typed("night", "Bedtime")
start()
start()
T.eq("one try", { #installs, status() }, { 1, "Not saved. The keypad keeps its old names. Change one to try again" })
ownPackage.install = install
typed("night", "Bedtime")
T.eq("a change tries again", installed(), "Family,Leaving,Bedtime,Vacation,Custom Bypass")
driverXml, installs = "", {}
start()
T.eq("a driver.xml that can't be read is left alone", #installs, 0)
release()

T.section("A restart before the update is sent")
function ownPackage.install()
  installs[#installs + 1] = PACKAGE
  return require("deferred").new()
end
installs = {}
typed("night", "Sleep")
T.eq(
  "the names are being saved",
  status(),
  "Saving the names. This takes about 5 minutes. Don't change settings or restart until then" .. WARNING
)
start()
T.eq("the next start saves them again", #installs, 2)

T.section("A save that fails")
function ownPackage.install()
  return reject("no room")
end
typed("night", "Late")
T.eq("is shown", status(), "Not saved. The keypad keeps its old names. Change one to try again")
ownPackage.NEWER = "newer"
function ownPackage.install()
  return reject(ownPackage.NEWER)
end
typed("night", "Later")
T.eq("a newer version is waiting", status(), "A newer version is waiting to load. The names are saved when it does")
ownPackage.install, installs = install, {}
start()
T.eq("and the next start saves them", #installs, 1)

T.section("A BP alarm updated in place")
-- The screens keep its four modes until the restart.
setup = "Home,Away,Night,Vacation"
typed("night", "Late")
start()
T.eq("shows its own names until the restart", { armed("Night"), armed("Late") }, { "alarm_arm_night" })
T.contains("and asks for it", status(), "Restart the controller to show the new names")
setup = "Family,Leaving,Night,Vacation,Custom Bypass"

T.section("Names Control4 counts on")
set("away", "")
for name, advice in pairs({ [""] = "", stay = "", Family = warning("home") }) do
  set("home", name)
  T.eq("Home as '" .. name .. "'", status(), "Saves 15 seconds after your last change" .. advice)
end
set("home", "")
set("away", "Leaving")
T.eq("Away as 'Leaving'", status(), "Saves 15 seconds after your last change" .. warning("away"))
set("home", "Family")

T.section("A second panel")
panels = { [99] = "First", [100] = "Second" }
installs = {}
start()
T.eq(
  "uses the first one's names",
  { #installs, status(), armed("Family") },
  { 0, "Not used. Type the names on the project's first HA Alarm Panel", "alarm_arm_home" }
)
set("night", "Late")
T.eq(
  "and says so as soon as a name is typed",
  status(),
  "Not used. Type the names on the project's first HA Alarm Panel"
)
rig.owner:destroy()

T.section("One list of modes")
local file = assert(io.open(require("c4_fixtures").repoRoot() .. "/drivers/alarm/driver.xml"))
T.contains("driver.xml lists the standard names", file:read("*a"), "<arm_states>" .. STANDARD .. "</arm_states>")
file:close()
T.eq("in the order the driver uses", table.concat(require("ha.alarm-names").standard, ","), STANDARD)
T.finish()
