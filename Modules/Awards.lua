-- RoS-Tools/Modules/Awards.lua
-- Healer Appreciation Awards: when you heal a Mythic+ key, hand out positive
-- accolades to the four teammates who made it easier.
--
-- Originally Julia's standalone addon, HealerAppreciationAwards 1.0.1.
--
-- Reads Blizzard's own damage meter (C_DamageMeter, Overall session) at key
-- start and again after completion, and subtracts. It never resets the meter
-- and never touches the combat log. Anything missing, secret or inconsistent
-- drops that one award -- a wrong award is worse than no award.
--
-- Results are session-only. The only persisted state is two settings,
-- awardsEnabled and awardsAuto. awardsAuto is OFF by default on purpose: this
-- ships to the whole guild through CurseForge, and nobody's client should
-- start talking in a pug's party chat because an addon updated itself.

local _, ns = ...

local Awards = ns:RegisterModule("Awards")

local STANDALONE = "HealerAppreciationAwards"

local SEND_SPACING    = 1.15 -- seconds between chat lines
local LOCKDOWN_WAIT   = 20   -- how long an announcement waits out a chat lockdown
local SETTLE_DELAY    = 1.5  -- after completion, before the first meter read
local SETTLE_ATTEMPTS = 8    -- one-second retries after that
local RESET_GRACE     = 10   -- a meter reset this early is the key countdown
local MAX_LINE        = 240  -- WoW's limit is 255 bytes; leave a margin

-- Our metric name -> Enum.DamageMeterType member.
local METRICS = {
  avoidable  = "AvoidableDamageTaken",
  interrupts = "Interrupts",
  dispels    = "Dispels",
  damage     = "DamageDone",
  taken      = "DamageTaken",
  deaths     = "Deaths",
}

-- The metrics an award depends on, in the order they are reported missing.
local AWARD_METRICS = { "avoidable", "damage", "interrupts", "dispels", "deaths" }

-- ------------------------------------------------------------------
-- Award rules -- pure, no game API
-- ------------------------------------------------------------------
local function joinNames(list)
  if #list == 1 then return list[1] end
  return table.concat(list, ", ", 1, #list - 1) .. " and " .. list[#list]
end

--- Who wins `metric`. Ties share. mode is "min", "max" or "zero"; a "max" of
--- zero wins nothing. Any unusable amount voids the whole award.
local function winners(players, metric, mode)
  if not metric then return nil end
  local best, selected = nil, {}
  for _, p in ipairs(players) do
    local amount = metric[p.guid]
    if type(amount) ~= "number" or amount < 0 then return nil end
    if mode == "zero" then
      if amount == 0 then selected[#selected + 1] = p.name end
    elseif best == nil or (mode == "min" and amount < best)
        or (mode == "max" and amount > best) then
      best, selected = amount, { p.name }
    elseif amount == best then
      selected[#selected + 1] = p.name
    end
  end
  if #selected == 0 or (mode == "max" and best == 0) then return nil end
  table.sort(selected)
  return joinNames(selected), best
end

function Awards.Build(players, data)
  local out = {}

  local who, amount

  who = winners(players, data.avoidable, "min")
  if who then
    out[#out + 1] = ("Healer's Favorite: %s - Least avoidable damage taken!"):format(who)
  end

  who = winners(players, data.damage, "max")
  if who then
    out[#out + 1] = ("Heavy Hitter: %s - Most damage dealt!"):format(who)
  end

  who, amount = winners(players, data.interrupts, "max")
  if who then
    out[#out + 1] = ("Silence Is Golden: %s - %d successful interrupt%s!"):format(
      who, amount, amount == 1 and "" or "s")
  end

  local nonHealers = {}
  for _, p in ipairs(players) do
    if p.role == "TANK" or p.role == "DAMAGER" then
      nonHealers[#nonHealers + 1] = p
    end
  end
  who, amount = winners(nonHealers, data.dispels, "max")
  if who then
    out[#out + 1] = ("The Healer's Assistant: %s - %d successful dispel%s!"):format(
      who, amount, amount == 1 and "" or "s")
  end

  who = winners(players, data.deaths, "zero")
  if who then
    out[#out + 1] = ("Survivors Club: %s - Zero deaths!"):format(who)
  end

  if #out > 0 then table.insert(out, 1, "Healer Appreciation Awards") end
  out[#out + 1] = "Thank you! GGs!"
  return out
end

--- Split over-long lines on UTF-8 boundaries, preferring a space.
function Awards.SplitLines(lines)
  local result = {}
  for _, line in ipairs(lines) do
    line = line:gsub("[\r\n\t]", " "):gsub("|", "")
    while #line > MAX_LINE do
      local stop = MAX_LINE
      while stop > 0 do
        local nextByte = line:byte(stop + 1)
        if not nextByte or nextByte < 128 or nextByte >= 192 then break end
        stop = stop - 1
      end
      local space = line:sub(1, stop):match(".*() ")
      if space and space > 100 then stop = space end
      result[#result + 1] = line:sub(1, stop):gsub("%s+$", "")
      line = line:sub(stop + 1):gsub("^%s+", "")
    end
    if #line > 0 then result[#result + 1] = line end
  end
  return result
end

-- ------------------------------------------------------------------
-- State
-- ------------------------------------------------------------------
local run            -- the key being tracked, or nil
local last           -- the most recent completed key's results, or nil
local queue          -- the announcement in flight, or nil
local sending, blocked
local standalone = false
local status = "Waiting for a Mythic+ key."

local function say(msg) ns.Print("awards: " .. msg) end

local function sayLines(lines)
  for i = 1, #lines do DEFAULT_CHAT_FRAME:AddMessage("  " .. lines[i]) end
end

-- ------------------------------------------------------------------
-- Defensive reads. IsSecret comes before every comparison: type() reports
-- the underlying type of a secret, so a type check alone waves it through.
-- ------------------------------------------------------------------
local function readable(v, kind)
  return not ns.Util.IsSecret(v) and type(v) == kind
end

local function isNumber(v)
  return readable(v, "number") and v >= 0 and v < math.huge
end

local function isInteger(v)
  return isNumber(v) and v == math.floor(v)
end

--- First return value of fn(...), or nil if it is missing, throws, or hands
--- back a secret.
local function call(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, value = pcall(fn, ...)
  if ok and not ns.Util.IsSecret(value) then return value end
end

-- ------------------------------------------------------------------
-- Group
-- ------------------------------------------------------------------
local function groupChannel()
  if not IsInGroup() or IsInRaid() then return nil end
  if LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then
    return "INSTANCE_CHAT"
  end
  return "PARTY"
end

local function readRoster()
  local result = { all = {}, players = {}, count = 0 }
  local me = UnitGUID("player")
  if not readable(me, "string") then return nil end
  result.all[me] = true

  local byName = {}
  for i = 1, 4 do
    local unit = "party" .. i
    if UnitExists(unit) then
      local guid = UnitGUID(unit)
      local name, realm = UnitFullName(unit)
      if not readable(guid, "string") or not readable(name, "string") or result.all[guid] then
        return nil
      end
      local fullName = name
      if readable(realm, "string") and realm ~= "" then fullName = name .. "-" .. realm end

      result.all[guid] = true
      result.count = result.count + 1
      result.players[#result.players + 1] = {
        guid = guid, name = name, fullName = fullName,
        role = call(UnitGroupRolesAssigned, unit),
      }
      byName[name] = (byName[name] or 0) + 1
    end
  end

  -- Two teammates with one name: only the realm tells them apart.
  for _, p in ipairs(result.players) do
    if byName[p.name] > 1 then p.name = p.fullName end
  end
  return result
end

--- The current party, or nil when it cannot be read right now.
local function roster()
  local ok, result = pcall(readRoster)
  if ok then return result end
end

--- true / false when the party can be compared with `original`, nil when it
--- cannot be read at the moment. "Unreadable" is NOT "changed": a roster event
--- that lands while a name is secret or still loading must not throw the key
--- away, so callers test `== false` and retry on nil.
local function sameGroup(original, allowDepartures)
  if not groupChannel() then return false end
  local now = roster()
  if not now then return nil end
  if now.count == 0 then return false end
  if not allowDepartures and now.count ~= original.count then return false end
  for guid in pairs(now.all) do
    if not original.all[guid] then return false end
  end
  return true
end

--- The assigned role, falling back to the current spec's. A premade that never
--- had roles set reports NONE for everybody, and treating that as "healer"
--- would have every RoS-Tools user in the group announcing at once.
local function playerRole()
  local role = call(UnitGroupRolesAssigned, "player")
  if role and role ~= "NONE" then return role end
  local info = C_SpecializationInfo
  local spec = call(info and info.GetSpecialization or GetSpecialization)
  return spec and call(GetSpecializationRole, spec) or nil
end

-- ------------------------------------------------------------------
-- Damage meter
-- ------------------------------------------------------------------
--- { [guid] = amount } for one metric, or nil if any part of it is unusable.
local function readMetric(key, group)
  local ok, result = pcall(function()
    if InCombatLockdown() then return nil end
    if call(C_DamageMeter.IsDamageMeterAvailable) ~= true then return nil end
    local kind = Enum.DamageMeterType[METRICS[key]]
    if kind == nil then return nil end

    local session = C_DamageMeter.GetCombatSessionFromType(Enum.DamageMeterSessionType.Overall, kind)
    if not readable(session, "table") then return nil end
    local sources = session.combatSources
    if not readable(sources, "table") then return nil end

    local values, seen = {}, {}
    for guid in pairs(group.all) do values[guid] = 0 end

    for _, row in ipairs(sources) do
      if not readable(row, "table") then return nil end
      local guid = row.sourceGUID
      if ns.Util.IsSecret(guid) then return nil end
      if guid == nil then
        -- An explicitly identified creature is not a teammate.
        if not isNumber(row.sourceCreatureID) or row.sourceCreatureID == 0 then return nil end
      elseif not readable(guid, "string") then
        return nil
      elseif group.all[guid] then
        if key == "deaths" then
          -- One row per death. Count distinct recaps, not the fatal damage.
          local recap = row.deathRecapID
          if not isInteger(recap) or recap == 0 then return nil end
          if not seen[recap] then
            seen[recap] = guid
            values[guid] = values[guid] + 1
          elseif seen[recap] ~= guid then
            return nil
          end
        else
          local amount = row.totalAmount
          if not isNumber(amount) then return nil end
          if (key == "interrupts" or key == "dispels") and not isInteger(amount) then return nil end
          values[guid] = values[guid] + amount
        end
      end
    end
    return values
  end)
  if ok then return result end
end

local function takeSnapshot(group)
  local snapshot = {}
  for key in pairs(METRICS) do snapshot[key] = readMetric(key, group) end
  return snapshot
end

local function zeroSnapshot(group)
  local snapshot = {}
  for key in pairs(METRICS) do
    snapshot[key] = {}
    for guid in pairs(group.all) do snapshot[key][guid] = 0 end
  end
  return snapshot
end

local function difference(before, after, group)
  if not before or not after then return nil end
  local result = {}
  for guid in pairs(group.all) do
    if not isNumber(before[guid]) or not isNumber(after[guid]) or after[guid] < before[guid] then
      return nil
    end
    result[guid] = after[guid] - before[guid]
  end
  return result
end

local function deathCount()
  local total = call(C_ChallengeMode and C_ChallengeMode.GetDeathCount)
  if isInteger(total) then return total end
end

--- Turn a finished run into chat lines, plus the metrics that were unusable.
local function resolve(r, after)
  local data, delta = {}, {}
  for key in pairs(METRICS) do
    delta[key] = difference(r.before[key], after[key], r.group)
  end

  -- A missing row can mean zero, but only for someone who demonstrably took
  -- part, i.e. dealt or took damage during the run.
  local covered = not r.meterInvalid
  for _, p in ipairs(r.group.players) do
    if not ((delta.damage and delta.damage[p.guid] > 0)
        or (delta.taken and delta.taken[p.guid] > 0)) then
      covered = false
    end
  end
  if covered then
    data.avoidable, data.damage = delta.avoidable, delta.damage
    data.interrupts, data.dispels = delta.interrupts, delta.dispels
  end

  -- Deaths are cross-checked against the key's own death counter.
  if r.deaths == 0 then
    data.deaths = {}
    for guid in pairs(r.group.all) do data.deaths[guid] = 0 end
  elseif not r.meterInvalid and r.deaths and delta.deaths then
    local total = 0
    for guid in pairs(r.group.all) do total = total + delta.deaths[guid] end
    if total == r.deaths then data.deaths = delta.deaths end
  end

  local missing = {}
  for _, key in ipairs(AWARD_METRICS) do
    if not data[key] then missing[#missing + 1] = key end
  end
  return Awards.SplitLines(Awards.Build(r.group.players, data)), missing
end

-- ------------------------------------------------------------------
-- Announcing
-- ------------------------------------------------------------------
local function stopQueue(reason)
  queue = nil
  if reason then
    status = reason
    say(reason)
  end
end

--- Respect a chat or combat lockdown; never try to get around one.
local function locked()
  return InCombatLockdown() or call(C_ChatInfo and C_ChatInfo.InChatMessagingLockdown) == true
end

local function sendNext(q)
  if queue ~= q then return end

  -- Settings are re-read on every line, so `/ros set awardsAuto off` stops an
  -- announcement already in flight.
  if not ns.db.awardsEnabled or (q.auto and not ns.db.awardsAuto) then
    stopQueue("Announcement stopped.")
    return
  end

  local same = sameGroup(q.group, true)
  if same == false then
    stopQueue("Announcement stopped because the party changed.")
    return
  end

  if same == nil or locked() then
    if q.single then
      stopQueue("Chat is restricted. Try /ros awards next when it is available.")
    elseif GetTime() - q.started < LOCKDOWN_WAIT then
      C_Timer.After(1, function() sendNext(q) end)
    else
      stopQueue("Chat is restricted. Try /ros awards announce once it is available.")
    end
    return
  end

  local send = C_ChatInfo and C_ChatInfo.SendChatMessage or SendChatMessage
  sending, blocked = true, false
  local ok = pcall(send, q.lines[q.index], groupChannel())
  sending = false
  if not ok or blocked then
    stopQueue("Party chat rejected a message. /ros awards next sends one line at a time, "
      .. "/ros awards preview shows them only to you.")
    return
  end

  q.index = q.index + 1
  if q.owner then q.owner.nextIndex = q.index end

  if q.index > #q.lines then
    if q.owner then q.owner.sent = true end
    queue = nil
    status = "Announcement sent."
  elseif q.single then
    queue = nil
    status = "One line sent. /ros awards next for the next one."
  else
    C_Timer.After(SEND_SPACING, function() sendNext(q) end)
  end
end

local function announce(opts)
  opts = opts or {}
  if not ns.db.awardsEnabled then say("Awards are off. /ros awards on to enable."); return end
  if not last then say("No completed key results yet."); return end
  if last.sent then say("Those awards were already announced."); return end
  if queue then say("Already announcing."); return end
  if sameGroup(last.group, true) == false then
    say("The original party is no longer together.")
    return
  end
  queue = {
    lines = last.lines, group = last.group, index = last.nextIndex, owner = last,
    started = GetTime(), single = opts.single, auto = opts.auto,
  }
  sendNext(queue)
end

-- ------------------------------------------------------------------
-- Run lifecycle
-- ------------------------------------------------------------------
local function finish(r, attempt)
  if run ~= r then return end
  if not ns.db.awardsEnabled then run = nil; return end

  local same = sameGroup(r.group, true)
  if same == false then
    status = "Party changed before the awards could be calculated."
    run = nil
    return
  end

  local after = {}
  if not r.meterInvalid then after = takeSnapshot(r.group) end

  -- Give the final combat session time to settle. A metric that stays
  -- restricted is reported as unavailable, never read as zero.
  local ready = same and (r.meterInvalid or after.damage or after.taken)
  if not ready and attempt < SETTLE_ATTEMPTS then
    C_Timer.After(1, function() finish(r, attempt + 1) end)
    return
  end

  if r.deaths == nil then
    local total = deathCount()
    if total and (not r.observedDeaths or total >= r.observedDeaths) then r.deaths = total end
  end

  local lines, missing = resolve(r, after)
  last = { lines = lines, group = r.group, sent = false, nextIndex = 1 }
  run = nil

  status = "Key complete."
  if #missing > 0 then
    status = status .. " Skipped (no reliable data): " .. table.concat(missing, ", ") .. "."
  end

  if ns.db.awardsAuto then
    if #missing > 0 then say(status) end
    announce({ auto = true })
  else
    say(status .. " /ros awards preview to review, /ros awards announce to post to party.")
  end
end

local function start()
  -- A new key invalidates unsent results from the previous one.
  queue, last, run = nil, nil, nil
  if not ns.db.awardsEnabled then return end

  if playerRole() ~= "HEALER" then
    status = "Skipped key: you are not the healer."
    return
  end

  local group = groupChannel() and roster()
  if not group or group.count ~= 4 then
    status = "Skipped key: could not identify all four teammates."
    return
  end

  run = {
    group = group, start = GetTime(), before = takeSnapshot(group),
    meterInvalid = false, combatStarted = false, finished = false,
    observedDeaths = deathCount(),
  }
  status = "Tracking this key."
end

local handlers = {}

handlers.CHALLENGE_MODE_START = start

function handlers.CHALLENGE_MODE_RESET()
  if run and not run.finished then
    run = nil
    status = "Key reset. No awards."
  end
end

function handlers.CHALLENGE_MODE_COMPLETED()
  if not run or run.finished then return end
  run.finished, run.deaths = true, deathCount()
  -- A counter that went backwards is not to be trusted.
  if run.deaths and run.observedDeaths and run.deaths < run.observedDeaths then
    run.deaths = nil
  end
  local completed = run
  C_Timer.After(SETTLE_DELAY, function() finish(completed, 1) end)
end

function handlers.CHALLENGE_MODE_DEATH_COUNT_UPDATED()
  if not run or run.finished then return end
  local count = deathCount()
  if count and (not run.observedDeaths or count >= run.observedDeaths) then
    run.observedDeaths = count
  end
end

function handlers.PLAYER_REGEN_DISABLED()
  if not run then return end
  -- Combat after completion pollutes the closing snapshot.
  if run.finished then run.meterInvalid = true else run.combatStarted = true end
end

function handlers.DAMAGE_METER_RESET()
  if not run then return end
  if not run.finished and not run.combatStarted and GetTime() - run.start <= RESET_GRACE then
    -- Some meters reset Blizzard's data during the key countdown.
    run.before = zeroSnapshot(run.group)
  else
    run.meterInvalid = true
  end
end

function handlers.GROUP_ROSTER_UPDATE()
  if run and not run.finished and sameGroup(run.group, false) == false then
    run = nil
    status = "Party changed during the key. No awards."
  end
end

local function onActionBlocked(addon)
  if sending and addon == ns.ADDON_NAME then blocked = true end
end
handlers.ADDON_ACTION_BLOCKED   = onActionBlocked
handlers.ADDON_ACTION_FORBIDDEN = onActionBlocked

function Awards:OnEnable()
  -- Anyone still running the original would thank the party twice.
  if call(C_AddOns and C_AddOns.IsAddOnLoaded, STANDALONE) then
    standalone = true
    ns.Warn("Healer Appreciation Awards is now built into RoS-Tools. The standalone addon is still "
      .. "enabled, so the built-in one is standing down -- disable the standalone to switch over.")
    return
  end

  local frame = CreateFrame("Frame")
  for event in pairs(handlers) do
    -- RegisterEvent throws on an event the client does not know.
    if not pcall(frame.RegisterEvent, frame, event) then
      ns.Debug("awards: this client has no event " .. event)
    end
  end
  frame:SetScript("OnEvent", function(_, event, ...) handlers[event](...) end)
end

-- ------------------------------------------------------------------
-- /ros awards
-- ------------------------------------------------------------------
local function sampleLines()
  local players = {
    { guid = "1", name = "Demzy",  role = "DAMAGER" },
    { guid = "2", name = "Verd",   role = "TANK" },
    { guid = "3", name = "Daxx",   role = "DAMAGER" },
    { guid = "4", name = "Elrond", role = "DAMAGER" },
  }
  return Awards.Build(players, {
    avoidable  = { ["1"] = 120,    ["2"] = 300,   ["3"] = 410,   ["4"] = 200 },
    damage     = { ["1"] = 100000, ["2"] = 45000, ["3"] = 98000, ["4"] = 80000 },
    interrupts = { ["1"] = 12,     ["2"] = 19,    ["3"] = 28,    ["4"] = 11 },
    dispels    = { ["1"] = 0,      ["2"] = 0,     ["3"] = 12,    ["4"] = 3 },
    deaths     = { ["1"] = 0,      ["2"] = 0,     ["3"] = 1,     ["4"] = 2 },
  })
end

local USAGE = {
  { "preview",     "Show the last key's awards, only to you" },
  { "announce",    "Post them to party, or resume where it stopped" },
  { "next",        "Post just the next line" },
  { "cancel",      "Stop an announcement" },
  { "auto on|off", "Announce by itself after each key" },
  { "on|off",      "Turn awards on or off" },
  { "test",        "Show sample awards, only to you" },
  { "testparty",   "Post two labeled test lines to party" },
}

local commands = {}

function commands.test()
  say("sample only, not sent to party:")
  sayLines(sampleLines())
end

function commands.testparty()
  if queue or run then say("Cannot test during a key or an announcement."); return end
  if not ns.db.awardsEnabled then say("Awards are off. /ros awards on to enable."); return end
  local group = groupChannel() and roster()
  if not group or group.count == 0 then say("Join a party first."); return end
  queue = {
    group = group, index = 1, started = GetTime(),
    lines = { "Healer Appreciation Awards - test message only.", "Thank you! GGs!" },
  }
  sendNext(queue)
end

function commands.preview()
  if not last then say("No completed key results yet."); return end
  say("last completed key, shown only to you:")
  sayLines(last.lines)
end

function commands.announce() announce() end
commands.next = function() announce({ single = true }) end

function commands.cancel()
  if not queue then say("Nothing is being announced."); return end
  stopQueue("Announcement stopped. /ros awards announce resumes it.")
end

function commands.on()
  ns.SetOption("awardsEnabled", true)
  say("On, starting with your next key.")
end

function commands.off()
  ns.SetOption("awardsEnabled", false)
  run, last, queue = nil, nil, nil
  status = "Waiting for a Mythic+ key."
  say("Off.")
end

commands["auto on"] = function()
  ns.SetOption("awardsAuto", true)
  say("Will announce to party by itself after each key you heal.")
end

commands["auto off"] = function()
  ns.SetOption("awardsAuto", false)
  if queue and queue.auto then stopQueue() end
  say("Will wait for /ros awards announce.")
end

function Awards:Command(args)
  args = (args or ""):lower():gsub("%s+", " "):match("^ ?(.-) ?$")

  local fn = commands[args]
  if fn then fn(); return end

  if args ~= "" then ns.Warn(("unknown awards command '%s'"):format(args)) end
  if standalone then
    say("Standing down: the standalone Healer Appreciation Awards addon is enabled.")
  else
    say(("%s (awards %s, auto-announce %s)"):format(status,
      ns.db.awardsEnabled and "on" or "off", ns.db.awardsAuto and "on" or "off"))
  end
  for i = 1, #USAGE do
    DEFAULT_CHAT_FRAME:AddMessage(("  %s%-24s%s %s"):format(
      ns.COLOR.brand, "/ros awards " .. USAGE[i][1], ns.COLOR.reset, USAGE[i][2]))
  end
end
