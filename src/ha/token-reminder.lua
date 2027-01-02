-- Says that Home Assistant rejected the access token: once when it happens, then
-- once a day for a week until the Coordinator connects again. Only a token that
-- worked before counts, so a mistake during setup sends nothing.
local persist = require("lib.persist")
local notifications = require("ha.notifications")

local M = { SETTING = "Notify when the access token is rejected" }

-- The timer, and the saved state: "accepted" once the token has worked, then
-- { due = os.time() of the next notification, left = how many } once rejected.
local KEY = "HA.TokenReminder"
-- Daily notifications after the first.
local DAYS = 7
local DAY = 24 * 60 * 60

local function send()
  local name = notifications.deviceName()
  notifications.notify(
    M.SETTING,
    "Home Assistant rejected the access token",
    name
      .. " can't sign in to Home Assistant, so Control4 can't control its devices. Create a new long-lived access token"
      .. " in Home Assistant, then enter it in HA Token in the Properties of "
      .. name
      .. " in Composer, or ask your installer to."
  )
end

-- Sends the notification that is due and waits for the next. Days the
-- controller was off count as one.
local function schedule()
  local saved = persist:get(KEY)
  if type(saved) ~= "table" then
    return
  end
  local now = os.time()
  local due = saved.due <= now
  if due then
    saved.left = saved.left - 1
    saved.due = now + DAY
  end
  -- A time saved while the clock ran ahead is never more than a day away.
  saved.due = math.min(saved.due, now + DAY)
  if saved.left > 0 then
    persist:set(KEY, saved)
    SetTimer(KEY, (saved.due - now) * 1000, schedule)
  else
    M.stop()
    persist:delete(KEY)
  end
  if due then
    send()
  end
end

-- Stops the timer. What is still owed stays saved for the next start.
function M.stop()
  CancelTimer(KEY)
end

-- The installer entered another token, which has not worked yet. Notifications
-- already owed go on until one does.
function M.edited()
  if persist:get(KEY) == "accepted" then
    persist:delete(KEY)
  end
end

-- Follows the connection to Home Assistant.
function M.connection(state)
  if state == "connected" then
    M.stop()
    if persist:get(KEY) ~= "accepted" then
      persist:set(KEY, "accepted")
    end
  elseif state == "rejected" then
    if persist:get(KEY) == "accepted" then
      persist:set(KEY, { due = os.time(), left = 1 + DAYS })
    end
    schedule()
  elseif state == "disconnected" then
    -- The installer disconnected it.
    M.stop()
    persist:delete(KEY)
  end
end

return M
