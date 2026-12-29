-- Offline harness for Modules/Awards.lua. Runs the REAL Core/Init, Core/Util,
-- Core/Config, Modules/Awards and Modules/Commands against a stubbed Mythic+
-- party, damage meter and chat API, on a fake clock, so whole keys play out
-- from CHALLENGE_MODE_START to the last line in party chat.
--
-- Run from the repo root:   lua5.1 Tools/awards-checks.lua
-- Exits non-zero on any failure.

local ROOT = os.getenv("ROSTOOLS_ROOT") or "./"

local pass, fail = 0, 0
local function check(label, cond, detail)
  if cond then pass = pass + 1; print("  PASS  " .. label)
  else fail = fail + 1; print("  FAIL  " .. label .. (detail and ("  -- " .. tostring(detail)) or "")) end
end
local function section(s) print("\n== " .. s .. " ==") end

-- A secret that is a REAL string or number (type() does not give a secret away
-- in game), registered for the stubbed issecretvalue. Use distinct sentinels.
local SECRETS = {}
local function markSecret(v) SECRETS[v] = true; return v end

local FILES = { "Core/Init.lua", "Core/Util.lua", "Core/Config.lua",
                "Modules/Awards.lua", "Modules/Commands.lua" }

local METER = { DamageDone = 0, Interrupts = 5, Dispels = 6, DamageTaken = 7,
                AvoidableDamageTaken = 8, Deaths = 9 }

local function newGame(opts)
  opts = opts or {}
  local g = {
    now = 1000, timers = {}, chat = {}, said = {}, combat = false, lockdown = false,
    raid = false, instance = false, deaths = 0, meter = {}, spec = "HEALER",
    me = { guid = "Player-0", name = "Julia", role = "HEALER" },
    party = {
      { guid = "Player-1", name = "Demzy",  role = "DAMAGER" },
      { guid = "Player-2", name = "Verd",   role = "TANK" },
      { guid = "Player-3", name = "Daxx",   role = "DAMAGER", realm = "Stormrage" },
      { guid = "Player-4", name = "Elrond", role = "DAMAGER" },
    },
  }
  for _, kind in pairs(METER) do g.meter[kind] = {} end

  local env = setmetatable({}, { __index = _G })
  env._G = env
  env.RoSToolsDB = opts.db or {}
  env.SlashCmdList = {}
  env.issecretvalue = function(v) return v ~= nil and SECRETS[v] == true end
  env.C_AddOns = {
    GetAddOnMetadata = function() return "test" end,
    IsAddOnLoaded = function(n) return opts.standalone and n == "HealerAppreciationAwards" or false end,
  }
  env.DEFAULT_CHAT_FRAME = { AddMessage = function(_, m) g.said[#g.said + 1] = m end }
  env.GetTime = function() return g.now end
  env.C_Timer = { After = function(d, fn) g.timers[#g.timers + 1] = { at = g.now + d, fn = fn } end }
  env.InCombatLockdown = function() return g.combat end
  env.IsInRaid = function() return g.raid end
  env.LE_PARTY_CATEGORY_INSTANCE = 2
  env.IsInGroup = function(cat)
    if cat == 2 then return g.instance end
    return #g.party > 0
  end
  local function unit(u)
    if u == "player" then return g.me end
    return g.party[tonumber(u:match("^party(%d)$"))]
  end
  env.UnitExists = function(u) return unit(u) ~= nil end
  env.UnitGUID = function(u) return unit(u) and unit(u).guid end
  env.UnitFullName = function(u) return unit(u).name, unit(u).realm end
  env.UnitGroupRolesAssigned = function(u) return unit(u).role end
  env.C_SpecializationInfo = { GetSpecialization = function() return 1 end }
  env.GetSpecializationRole = function() return g.spec end
  env.Enum = { DamageMeterType = METER, DamageMeterSessionType = { Overall = 0 } }
  env.C_DamageMeter = {
    IsDamageMeterAvailable = function() return true end,
    GetCombatSessionFromType = function(_, kind) return { combatSources = g.meter[kind] } end,
  }
  env.C_ChallengeMode = { GetDeathCount = function() return g.deaths end }
  env.C_ChatInfo = {
    InChatMessagingLockdown = function() return g.lockdown end,
    SendChatMessage = function(msg, channel)
      if g.rejectChat then g.fire("ADDON_ACTION_BLOCKED", "RoS-Tools", "SendChatMessage"); return end
      g.chat[#g.chat + 1] = { msg = msg, channel = channel, at = g.now }
    end,
  }
  local frames = {}
  g.frames = frames
  env.CreateFrame = function()
    local f = { events = {} }
    function f:RegisterEvent(e)
      if e == opts.unknownEvent then error("unknown event " .. e) end
      self.events[e] = true
    end
    function f:SetScript(_, fn) self.fn = fn end
    frames[#frames + 1] = f
    return f
  end

  function g.fire(event, ...)
    for _, f in ipairs(frames) do if f.events[event] then f.fn(f, event, ...) end end
  end
  --- Run the clock forward, firing timers in due order.
  function g.advance(seconds)
    local target = g.now + seconds
    while true do
      local best
      for i, t in ipairs(g.timers) do
        if t.at <= target and (not best or t.at < g.timers[best].at) then best = i end
      end
      if not best then break end
      local t = table.remove(g.timers, best)
      g.now = math.max(g.now, t.at)
      t.fn()
    end
    g.now = target
  end
  --- Add to a player's running Overall total.
  function g.add(metric, who, amount)
    if who ~= 0 and not g.party[who] then return end
    local rows = g.meter[METER[metric]]
    local guid = who == 0 and g.me.guid or g.party[who].guid
    if metric == "Deaths" then
      g.recap = (g.recap or 0) + 1
      rows[#rows + 1] = { sourceGUID = guid, deathRecapID = g.recap, totalAmount = 999 }
      g.deaths = g.deaths + 1
      return
    end
    for _, r in ipairs(rows) do
      if r.sourceGUID == guid then r.totalAmount = r.totalAmount + amount; return end
    end
    rows[#rows + 1] = { sourceGUID = guid, totalAmount = amount }
  end
  function g.slash(s) env.SlashCmdList.ROSTOOLS(s) end
  function g.text()
    local t = {}
    for i, c in ipairs(g.chat) do t[i] = c.msg end
    return table.concat(t, "\n")
  end
  function g.heard() return table.concat(g.said, "\n") end

  local ns = {}
  for _, path in ipairs(FILES) do
    local chunk = assert(loadfile(ROOT .. path))
    setfenv(chunk, env)
    chunk("RoS-Tools", ns)
  end
  ns.LoadConfig()
  ns:InitializeModules()
  ns:EnableModules()
  g.ns, g.env = ns, env
  return g
end

local AUTO = function() return { db = { awardsAuto = true } } end

--- A normal key's worth of numbers.
local function play(g)
  for i, v in ipairs({ 100000, 45000, 98000, 80000 }) do g.add("DamageDone", i, v) end
  for i, v in ipairs({ 5000, 90000, 7000, 6000 }) do g.add("DamageTaken", i, v) end
  for i, v in ipairs({ 120, 300, 410, 200 }) do g.add("AvoidableDamageTaken", i, v) end
  for i, v in ipairs({ 12, 19, 28, 11 }) do g.add("Interrupts", i, v) end
  g.add("Dispels", 0, 50)
  g.add("Dispels", 3, 1)
  g.add("Deaths", 3)
end
local function runKey(g, during)
  g.fire("CHALLENGE_MODE_START")
  g.advance(15)
  g.fire("PLAYER_REGEN_DISABLED")
  play(g)
  if during then during(g) end
  g.fire("CHALLENGE_MODE_COMPLETED")
  g.advance(60)
end

local FULL = table.concat({
  "Healer Appreciation Awards",
  "Healer's Favorite: Demzy - Least avoidable damage taken!",
  "Heavy Hitter: Demzy - Most damage dealt!",
  "Silence Is Golden: Daxx - 28 successful interrupts!",
  "The Healer's Assistant: Daxx - 1 successful dispel!",
  "Survivors Club: Demzy, Elrond and Verd - Zero deaths!",
  "Thank you! GGs!",
}, "\n")

section("1. rules")
do
  local A = newGame().ns:GetModule("Awards")
  local two = { { guid = "a", name = "Ann", role = "TANK" }, { guid = "b", name = "Bob", role = "HEALER" } }
  local out = table.concat(A.Build(two, { damage = { a = 5, b = 5 }, interrupts = { a = 0, b = 0 },
                                          dispels = { a = 0, b = 9 } }), "\n")
  check("ties share", out:find("Heavy Hitter: Ann and Bob", 1, true), out)
  check("a total of zero wins nothing", not out:find("Silence", 1, true), out)
  check("a healer cannot take the dispel award", not out:find("Assistant", 1, true), out)
  check("no data at all leaves only the thank-you", table.concat(A.Build(two, {}), "|") == "Thank you! GGs!")
  -- The leading "x" is what puts byte 240 in the middle of a character.
  local wide = "x" .. ("\195\169"):rep(200)
  local long = A.SplitLines({ wide, "a|cffb" })
  check("long lines split under the limit", #long == 3 and #long[1] <= 240 and #long[2] <= 240, #long)
  check("and never inside a UTF-8 character", long[2]:byte(1) == 195 and long[1] .. long[2] == wide)
  check("pipes cannot smuggle an escape into chat", long[3] == "acffb", long[3])
end

section("2. a whole key, auto-announce on")
do
  local g = newGame(AUTO())
  for i = 1, 4 do g.add("DamageDone", i, i == 4 and 9000000 or 1) end -- pre-key totals
  runKey(g)
  check("every award is right and pre-key damage is subtracted", g.text() == FULL, "\n" .. g.text())
  check("posted to PARTY", g.chat[1] and g.chat[1].channel == "PARTY")
  check("lines are spaced out", g.chat[2] and g.chat[2].at - g.chat[1].at >= 1.1)
  g.slash("awards announce")
  check("a second announce does not post again", #g.chat == 7, #g.chat)

  local lfg = newGame(AUTO()); lfg.instance = true; runKey(lfg)
  check("an instance group gets INSTANCE_CHAT", lfg.chat[1] and lfg.chat[1].channel == "INSTANCE_CHAT")
end

section("3. defaults never speak in party")
do
  local g = newGame()
  runKey(g)
  check("out of the box a finished key posts NOTHING", #g.chat == 0, g.text())
  check("but says how to post it", g.heard():find("/ros awards announce", 1, true))
  g.slash("awards preview")
  check("preview is local", #g.chat == 0 and g.heard():find("Heavy Hitter: Demzy", 1, true))
  g.slash("awards next")
  check("next posts exactly one line", #g.chat == 1, #g.chat)
  g.slash("awards announce"); g.advance(30)
  check("announce resumes rather than repeats", g.text() == FULL, g.text())
end

section("4. who gets tracked")
do
  local g = newGame(AUTO()); g.me.role = "DAMAGER"; runKey(g)
  check("a damage dealer announces nothing", #g.chat == 0, g.text())
  g = newGame(AUTO()); g.me.role = "NONE"; g.spec = "DAMAGER"; runKey(g)
  check("role NONE in a damage spec announces nothing", #g.chat == 0, g.text())
  g = newGame(AUTO()); g.me.role = "NONE"; runKey(g)
  check("role NONE in a healing spec is the healer", g.text() == FULL, g.text())
  g = newGame({ db = { awardsAuto = true, awardsEnabled = false } }); runKey(g)
  check("awardsEnabled off tracks nothing", #g.chat == 0 and #g.said == 0, g.heard())
  g = newGame(AUTO()); g.party[4] = nil; runKey(g)
  check("a short group is skipped", #g.chat == 0)
end

section("5. secrets and roster churn")
do
  local g = newGame(AUTO())
  runKey(g, function()
    local real = g.party[2].name
    g.party[2].name = markSecret("Verd-secret-sentinel")
    g.fire("GROUP_ROSTER_UPDATE")
    g.party[2].name = real
  end)
  check("a roster event with a secret name does not lose the key", g.text() == FULL, g.text())

  g = newGame(AUTO())
  runKey(g, function()
    g.party[4] = { guid = "Player-9", name = "Sub", role = "DAMAGER" }
    g.fire("GROUP_ROSTER_UPDATE")
  end)
  check("a real substitution does", #g.chat == 0, g.text())

  g = newGame(AUTO())
  runKey(g, function() g.meter[METER.Interrupts][1].totalAmount = markSecret(424242) end)
  check("a secret amount drops that award only",
    not g.text():find("Silence", 1, true) and g.text():find("Heavy Hitter", 1, true), g.text())
  check("and the skip is reported", g.heard():find("Skipped (no reliable data): interrupts.", 1, true), g.heard())

  g = newGame(AUTO())
  runKey(g, function() g.deaths = g.deaths + 1 end)
  check("deaths that disagree with the key's counter void Survivors Club",
    not g.text():find("Survivors", 1, true) and g.text():find("Heavy Hitter", 1, true), g.text())
end

section("6. meter resets")
do
  local g = newGame(AUTO())
  g.add("DamageDone", 4, 9000000)
  g.fire("CHALLENGE_MODE_START"); g.advance(3)
  for _, k in pairs(METER) do g.meter[k] = {} end
  g.fire("DAMAGE_METER_RESET"); g.advance(10)
  g.fire("PLAYER_REGEN_DISABLED"); play(g)
  g.fire("CHALLENGE_MODE_COMPLETED"); g.advance(60)
  check("a reset during the countdown is absorbed", g.text() == FULL, g.text())

  g = newGame(AUTO())
  runKey(g, function() g.fire("DAMAGE_METER_RESET") end)
  check("a reset mid-key voids the meter awards", g.text() == "Thank you! GGs!", g.text())
end

section("7. chat restrictions")
do
  local g = newGame(AUTO()); g.lockdown = true
  g.fire("CHALLENGE_MODE_START"); g.advance(15); play(g)
  g.fire("CHALLENGE_MODE_COMPLETED"); g.advance(8)
  check("nothing is sent into a lockdown", #g.chat == 0)
  g.lockdown = false; g.advance(30)
  check("and it goes out once that lifts", g.text() == FULL, g.text())

  g = newGame(AUTO()); g.lockdown = true; runKey(g)
  check("a lockdown that never lifts gives up", #g.chat == 0 and g.heard():find("Chat is restricted", 1, true))

  g = newGame(AUTO()); g.rejectChat = true; runKey(g)
  check("a blocked send stops the queue", g.heard():find("rejected a message", 1, true), g.heard())
  g.rejectChat = false; g.slash("awards announce"); g.advance(30)
  check("without losing the rejected line", g.text() == FULL, g.text())

  g = newGame(AUTO())
  g.fire("CHALLENGE_MODE_START"); g.advance(15); play(g)
  g.fire("CHALLENGE_MODE_COMPLETED"); g.advance(2)
  local sent = #g.chat
  g.slash("set awardsAuto off"); g.advance(30)
  check("/ros set awardsAuto off stops one in flight", sent > 0 and #g.chat == sent, sent .. " then " .. #g.chat)
end

section("8. commands and coexistence")
do
  local g = newGame()
  g.slash("awards")
  check("bare /ros awards shows usage", g.heard():find("/ros awards preview", 1, true))
  g.slash("awards AUTO  On ")
  check("auto on writes the setting", g.env.RoSToolsDB.awardsAuto == true)
  g.slash("awards auto off"); g.slash("awards off")
  check("auto off and off do too", g.env.RoSToolsDB.awardsAuto == false and g.env.RoSToolsDB.awardsEnabled == false)
  g.slash("awards test")
  check("test never reaches party", #g.chat == 0 and g.heard():find("Survivors Club", 1, true))
  g.slash("awards on"); g.slash("awards testparty"); g.advance(5)
  check("testparty posts two labeled lines", #g.chat == 2 and g.chat[1].msg:find("test message only", 1, true), #g.chat)
  g.slash("awards bogus")
  check("an unknown subcommand says so", g.heard():find("unknown awards command 'bogus'", 1, true))

  g = newGame({ db = { awardsAuto = true }, standalone = true }); runKey(g)
  check("with the standalone addon loaded, this one stands down", #g.chat == 0 and #g.frames == 0, g.text())
  check("and says why", g.heard():find("standing down", 1, true))

  g = newGame({ db = { awardsAuto = true }, unknownEvent = "DAMAGE_METER_RESET" }); runKey(g)
  check("an event the client lacks does not take the module down", g.text() == FULL, g.text())
end

print(("\n== %d passed, %d failed =="):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
