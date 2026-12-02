-- Debug only, not for release. /mappace times every frame while the world
-- map (with the quest log) opens and closes 3 times in 20 seconds, to find what
-- makes it hitch. For each frame: its length, the time all addons and each
-- loaded addon spent in it (C_AddOnProfiler) and memory made. Prints a summary
-- per open and close, and keeps
-- the last runs in DevMapPaceDB.mapPace, which the game saves on /reload.
--   /mappace          opens and closes the map itself (out of combat)
--   /mappace manual   you press M: open/close it 3 times in the 20 seconds
--   /mappace deep     automatic, and also times the game's own map steps
--                         (each map data provider, overlay and the game's quest
--                         list), to see where the game's part of the hitch goes.
--                         Runs twice in a row: with the game's quest pins on,
--                         then with them off (the questPOI setting, put back
--                         after, or at the next login if a reload cut the run
--                         short)
--   /mappace clear    empties the saved runs
-- The automatic run closes the map from addon code, and deep puts timers on the
-- game's map: every run ends asking for a /reload (see reloadSoon), which writes
-- the results and clears the taint.

-- A vanilla addon: it uses only the game, never another addon. Its own events,
-- slash command (/mappace) and saved variables (DevMapPaceDB).
local eventFrame, handlersByEvent = CreateFrame("Frame"), {}
eventFrame:SetScript("OnEvent", function(_, event, ...)
    for _, handler in ipairs(handlersByEvent[event]) do handler(event, ...) end
end)

local function onEvent(event, handler)
    if not handlersByEvent[event] then
        handlersByEvent[event] = {}
        eventFrame:RegisterEvent(event)
    end
    table.insert(handlersByEvent[event], handler)
end

-- Runs action now, or once the fight is over.
local function afterCombat(action)
    if not InCombatLockdown() then return action() end
    local done = false
    onEvent("PLAYER_REGEN_ENABLED", function()
        if not done then
            done = true
            action()
        end
    end)
end

local function savedVariables()
    _G.DevMapPaceDB = type(_G.DevMapPaceDB) == "table" and _G.DevMapPaceDB or {}
    return _G.DevMapPaceDB
end

local Pace = {
    LENGTH = 20,          -- seconds per run
    -- seconds into the run: open, close, open, close, open, close
    STEPS = { 1, 4, 7.5, 10.5, 14, 17 },
    AFTER = 1,            -- seconds after an open or close that count towards it
    HITCH = 25,           -- ms: frames longer than this are kept in full
    RUNS = 5,             -- runs kept in the saved variables
    MAX_HITCHES = 60,     -- frames kept in full per run
}

-- Its OnUpdate samples every frame while a run is on.
local sampler = CreateFrame("Frame")
sampler:Hide()
Pace.frame = sampler
local run              -- the run in progress
local spent = {}       -- "what" -> ms this frame, from the timed functions
local calls = {}       -- "what" -> times called this frame
local stacks = {}      -- "what" -> { [stack] = times }, for the functions asked to (deep)
local restoreActions = {}   -- functions to put back when the run ends

local function report(text) print("mappace: " .. text) end

-- The end of the runs: a reload writes the results to disk and clears the map's
-- taint. Addon code can't call ReloadUI on this client, so it asks for /reload.
local function reloadSoon()
    report("saved: /reload to write the results (and clear the map's taint)")
end

local function mapPaceData()
    local root = savedVariables()
    root.mapPace = root.mapPace or { runs = {} }
    root.mapPace.runs = root.mapPace.runs or {}
    return root.mapPace
end

local function now() return debugprofilestop() end

local function mapShown()
    local worldMap = _G.WorldMapFrame
    return type(worldMap) == "table" and worldMap:IsShown() == true
end

-- Timing a function: owner[key] is replaced by a timed copy until the run ends,
-- then set back to what owner itself held (nil for a method it got from its mixin).
-- Errors pass through as they were; a nested call counts twice, fine here.
local function timeFunction(owner, key, label, keepStack)
    if type(owner) ~= "table" then return end
    local readable, original = pcall(function() return owner[key] end)
    if not readable or type(original) ~= "function" then return end
    local ownValue = rawget(owner, key)
    local function addTimeAndReturn(startedAt, succeeded, ...)
        spent[label] = (spent[label] or 0) + (now() - startedAt)
        if not succeeded then error((...), 0) end
        return ...
    end
    local function timed(...)
        calls[label] = (calls[label] or 0) + 1
        if keepStack and debugstack then
            local callerCounts = stacks[label] or {}
            stacks[label] = callerCounts
            local trace = debugstack(2, 14, 0) or "?"
            callerCounts[trace] = (callerCounts[trace] or 0) + 1
        end
        return addTimeAndReturn(now(), pcall(original, ...))
    end
    owner[key] = timed
    restoreActions[#restoreActions + 1] = function()
        if rawget(owner, key) == timed then owner[key] = ownValue end
    end
end

-- Every function of every game mixin, by field name: fieldName -> { [function] = mixin name }.
local mixinNamesByField

local function findMixinNames()
    mixinNamesByField = {}
    for globalName, globalValue in pairs(_G) do
        if type(globalName) == "string" and globalName:find("Mixin$") and type(globalValue) == "table" then
            pcall(function()
                for field, method in pairs(globalValue) do
                    if type(method) == "function" then
                        local namesForField = mixinNamesByField[field] or {}
                        mixinNamesByField[field] = namesForField
                        -- the most specific mixin wins over a base one sharing the function
                        local knownName = namesForField[method]
                        local moreSpecific = knownName and knownName:find("^MapCanvas") and not globalName:find("^MapCanvas")
                        if not knownName or moreSpecific then namesForField[method] = globalName end
                    end
                end
            end)
        end
    end
end

-- The game's mixin a map piece was made from, by its methods: "QuestDataProvider".
local function mixinName(piece, key)
    if not mixinNamesByField then findMixinNames() end
    local method = piece[key]
    local name = mixinNamesByField[key] and mixinNamesByField[key][method]
    if name then return (name:gsub("Mixin$", "")) end
    local hasName, frameName = pcall(function() return piece.GetName and piece:GetName() end)
    if hasName and type(frameName) == "string" then return frameName end
    return (tostring(piece):gsub("^table: ", ""))
end

-- The game's own map steps, for /mappace deep.
local function timeGameMapSteps()
    local worldMap = _G.WorldMapFrame
    if type(worldMap) ~= "table" then return end
    local mapMethods = { "OnShow", "OnHide", "OnMapChanged", "RefreshAll", "RefreshAllDataProviders", "RefreshOverlayFrames",
                         "RefreshDetailLayers", "SynchronizeDisplayState", "UpdateMaximizedSize", "UpdateSpacerFrameAnchoring" }
    for _, method in ipairs(mapMethods) do
        timeFunction(worldMap, method, "map." .. method)
    end

    local providers = {}
    if type(worldMap.dataProviders) == "table" then
        for provider in pairs(worldMap.dataProviders) do providers[#providers + 1] = provider end
    end
    for _, provider in ipairs(providers) do
        if type(provider) == "table" then
            local name = mixinName(provider, "RefreshAllData")   -- before its methods are timed
            for _, method in ipairs({ "RefreshAllData", "OnShow", "OnHide", "OnMapChanged", "RemoveAllData" }) do
                if type(provider[method]) == "function" then
                    timeFunction(provider, method, "provider." .. name .. "." .. method)
                end
            end
        end
    end

    -- who rebuilds the game's quest list, and how often
    timeFunction(worldMap, "RemoveAllPinsByTemplate", "map.RemoveAllPinsByTemplate")
    timeFunction(worldMap, "AcquirePin", "map.AcquirePin")
    local overlays = type(worldMap.overlayFrames) == "table" and worldMap.overlayFrames or {}
    for _, overlay in ipairs(overlays) do
        if type(overlay) == "table" and type(overlay.Refresh) == "function" then
            timeFunction(overlay, "Refresh", "overlay." .. mixinName(overlay, "Refresh") .. ".Refresh")
        end
    end

    local questLogFunctions = { "QuestLogQuests_Update", "QuestMapFrame_UpdateAll", "QuestMapFrame_ShowQuestDetails",
                                "QuestMapFrame_OnShow", "QuestMapFrame_OnHide", "QuestMapFrame_UpdateQuestSessionState" }
    for _, functionName in ipairs(questLogFunctions) do
        local keepStack = functionName == "QuestLogQuests_Update"
        timeFunction(_G, functionName, "questlog." .. functionName, keepStack)
    end
    local questMapFrame = _G.QuestMapFrame
    if type(questMapFrame) == "table" then
        for _, method in ipairs({ "OnShow", "OnHide", "SetDisplayMode", "ValidateTabs", "UpdateQuestSessionState", "RefreshTabs" }) do
            timeFunction(questMapFrame, method, "questlog.QuestMapFrame." .. method)
        end
    end
    report(string.format("timing %d map providers, %d overlays", #providers, #overlays))
end

local function restoreTimedFunctions()
    for i = #restoreActions, 1, -1 do restoreActions[i]() end
    restoreActions = {}
end

-- Every loaded addon, for the profiler.
local function loadedAddonNames()
    local names = {}
    local addonCount = C_AddOns and C_AddOns.GetNumAddOns and C_AddOns.GetNumAddOns() or 0
    for i = 1, addonCount do
        local name = C_AddOns.GetAddOnInfo(i)
        if type(name) == "string" and (not C_AddOns.IsAddOnLoaded or C_AddOns.IsAddOnLoaded(name)) then
            names[#names + 1] = name
        end
    end
    return names
end

-- The game's addon profiler and the metric read from it, or nil while it's off.
local function addonProfiler()
    local profilerApi, metricEnum = _G.C_AddOnProfiler, Enum and Enum.AddOnProfilerMetric
    if not (profilerApi and metricEnum and profilerApi.GetAddOnMetric and metricEnum.LastTime) then return nil end
    if profilerApi.IsEnabled and not profilerApi.IsEnabled() then return nil end
    return profilerApi, metricEnum.LastTime
end

-- Everything known about the frame that just ended.
local function sampleFrame(frameMs)
    local frameSample = { t = (now() - run.start) / 1000, dt = frameMs, map = mapShown() }
    local profilerApi, metric = addonProfiler()
    if profilerApi then
        local overallRead, overallMs = pcall(profilerApi.GetOverallMetric, metric)
        frameSample.addons = overallRead and type(overallMs) == "number" and overallMs or nil
        local listedMs, msByAddon = 0, {}
        for _, name in ipairs(run.addons) do
            local addonRead, addonMs = pcall(profilerApi.GetAddOnMetric, name, metric)
            if addonRead and type(addonMs) == "number" and addonMs > 0 then
                listedMs = listedMs + addonMs
                msByAddon[name] = addonMs
            end
        end
        frameSample.listed, frameSample.per = listedMs, msByAddon
    end
    local memoryKB = collectgarbage("count")
    frameSample.kb = memoryKB - run.kb
    run.kb = memoryKB
    if next(spent) then
        frameSample.spent = spent
        spent = {}
    end
    if next(calls) then
        frameSample.calls = calls
        calls = {}
    end
    return frameSample
end

-- The whole open or close call, the game's part included. Odd steps open the
-- map, even steps close it.
local function openOrCloseMap(stepIndex)
    if InCombatLockdown() then return end
    local startedAt = now()
    if stepIndex % 2 == 1 then
        if C_Map and C_Map.OpenWorldMap then pcall(C_Map.OpenWorldMap) end
        spent["call.open"] = (spent["call.open"] or 0) + (now() - startedAt)
    elseif mapShown() then
        if type(HideUIPanel) == "function" then
            pcall(HideUIPanel, _G.WorldMapFrame)
        else
            pcall(_G.WorldMapFrame.Hide, _G.WorldMapFrame)
        end
        spent["call.close"] = (spent["call.close"] or 0) + (now() - startedAt)
    end
end

local function formatMs(value) return value and string.format("%.1f", value) or "-" end

-- The timed functions that took the most, summed over the frames: "map.OnShow 12.3, ...".
local function topSpent(frameSamples, count)
    local msByWhat = {}
    for _, frameSample in ipairs(frameSamples) do
        for what, milliseconds in pairs(frameSample.spent or {}) do msByWhat[what] = (msByWhat[what] or 0) + milliseconds end
    end
    local names = {}
    for what in pairs(msByWhat) do names[#names + 1] = what end
    table.sort(names, function(first, second) return msByWhat[first] > msByWhat[second] end)
    local parts = {}
    for i = 1, math.min(count, #names) do parts[i] = string.format("%s %.1f", names[i], msByWhat[names[i]]) end
    return table.concat(parts, ", ")
end

-- Deep: how often the game's quest list and pins were rebuilt.
local function topCalls(frameSamples)
    local callsByWhat = {}
    for _, frameSample in ipairs(frameSamples) do
        for what, count in pairs(frameSample.calls or {}) do callsByWhat[what] = (callsByWhat[what] or 0) + count end
    end
    local parts = {}
    for _, what in ipairs({ "questlog.QuestLogQuests_Update", "map.RemoveAllPinsByTemplate", "map.AcquirePin",
                            "provider.QuestDataProvider.RefreshAllData", "map.RefreshAllDataProviders" }) do
        if callsByWhat[what] then
            local shortName = what:gsub("^%w+%.", "")
            parts[#parts + 1] = string.format("%s x%d", shortName, callsByWhat[what])
        end
    end
    return table.concat(parts, ", ")
end

-- A summary of the frames from an open or close up to Pace.AFTER seconds later.
local function summarizeAround(finishedRun, mark)
    local frameSamples = {}
    for _, frameSample in ipairs(finishedRun.frames) do
        if frameSample.t >= mark.t and frameSample.t < mark.t + Pace.AFTER then frameSamples[#frameSamples + 1] = frameSample end
    end
    local worst, totalMs, addonsMs, listedMs, memoryKB = nil, 0, 0, 0, 0
    for _, frameSample in ipairs(frameSamples) do
        if not worst or frameSample.dt > worst.dt then worst = frameSample end
        totalMs = totalMs + frameSample.dt
        addonsMs = addonsMs + (frameSample.addons or 0)
        listedMs = listedMs + (frameSample.listed or 0)
        memoryKB = memoryKB + math.max(0, frameSample.kb or 0)
    end
    local isDeep = finishedRun.mode == "deep"
    return {
        what = mark.what, t = mark.t, frames = #frameSamples,
        worst = worst and worst.dt, worstAddons = worst and worst.addons, worstListed = worst and worst.listed,
        addons = addonsMs, listed = listedMs, kb = memoryKB, top = topSpent(frameSamples, isDeep and 10 or 5),
        calls = isDeep and topCalls(frameSamples) or nil,
    }
end

local function percentile(sorted, share)
    if #sorted == 0 then return nil end
    return sorted[math.max(1, math.ceil(#sorted * share))]
end

local function reportStep(summary)
    if summary.calls and summary.calls ~= "" then report(summary.what .. " calls: " .. summary.calls) end
    report(string.format("%s at %.1fs: worst frame %sms (all addons %s, each summed %s), "
            .. "next %ds: all addons %sms, each summed %sms, %d KB made%s",
        summary.what, summary.t, formatMs(summary.worst), formatMs(summary.worstAddons), formatMs(summary.worstListed),
        Pace.AFTER, formatMs(summary.addons), formatMs(summary.listed),
        math.floor(summary.kb), summary.top ~= "" and (" | " .. summary.top) or ""))
end

local function finish()
    local finishedRun = run
    run = nil
    sampler:Hide()
    restoreTimedFunctions()
    local frameTimes = {}
    for i, frameSample in ipairs(finishedRun.frames) do frameTimes[i] = frameSample.dt end
    table.sort(frameTimes)
    local result = {
        when = date("%Y-%m-%d %H:%M:%S"), mode = finishedRun.mode, label = finishedRun.label, frames = #finishedRun.frames,
        median = percentile(frameTimes, 0.5), p95 = percentile(frameTimes, 0.95), p99 = percentile(frameTimes, 0.99),
        max = frameTimes[#frameTimes], over33 = 0, over50 = 0, profiler = addonProfiler() ~= nil,
        steps = {}, hitches = {}, dt = {}, stacks = {},
    }
    for _, frameTime in ipairs(frameTimes) do
        if frameTime > 33.4 then result.over33 = result.over33 + 1 end
        if frameTime > 50 then result.over50 = result.over50 + 1 end
    end
    report(string.format("%d frames, median %sms, p95 %sms, p99 %sms, worst %sms, >33ms %d, >50ms %d%s",
        result.frames, formatMs(result.median), formatMs(result.p95), formatMs(result.p99), formatMs(result.max),
        result.over33, result.over50, result.profiler and "" or " (addon profiler off: no addon times)"))
    for _, mark in ipairs(finishedRun.marks) do
        local summary = summarizeAround(finishedRun, mark)
        result.steps[#result.steps + 1] = summary
        reportStep(summary)
    end

    -- the worst frames in full, and every frame's length in short
    local longFrames = {}
    for _, frameSample in ipairs(finishedRun.frames) do
        if frameSample.dt > Pace.HITCH then longFrames[#longFrames + 1] = frameSample end
    end
    table.sort(longFrames, function(first, second) return first.dt > second.dt end)
    for i = 1, math.min(Pace.MAX_HITCHES, #longFrames) do result.hitches[i] = longFrames[i] end
    table.sort(result.hitches, function(first, second) return first.t < second.t end)
    local frameLengths = {}
    for i, frameSample in ipairs(finishedRun.frames) do frameLengths[i] = string.format("%.1f", frameSample.dt) end
    result.dt = table.concat(frameLengths, ",")

    -- the callers, most frequent first
    for label, callerCounts in pairs(stacks) do
        local callers = {}
        for trace, count in pairs(callerCounts) do callers[#callers + 1] = { n = count, trace = trace } end
        table.sort(callers, function(first, second) return first.n > second.n end)
        local kept = {}
        for i = 1, math.min(6, #callers) do kept[i] = callers[i] end
        result.stacks[label] = kept
    end
    stacks = {}

    local data = mapPaceData()
    table.insert(data.runs, 1, result)
    while #data.runs > Pace.RUNS do table.remove(data.runs) end
    if finishedRun.after then
        finishedRun.after()
    else
        reloadSoon()
    end
end

sampler:SetScript("OnUpdate", function()
    if not run then
        sampler:Hide()
        return
    end
    local nowMs = now()
    local frameMs = nowMs - run.last
    run.last = nowMs
    run.frames[#run.frames + 1] = sampleFrame(frameMs)
    local elapsed = (nowMs - run.start) / 1000
    if run.auto then
        local nextStep = Pace.STEPS[run.step + 1]
        if nextStep and elapsed >= nextStep then
            run.step = run.step + 1
            openOrCloseMap(run.step)
        end
    end
    local shown = mapShown()
    if shown ~= run.shown then
        run.shown = shown
        run.marks[#run.marks + 1] = { what = shown and "open" or "close", t = elapsed }
    end
    if elapsed >= Pace.LENGTH then finish() end
end)

-- mode: "auto", "manual" or "deep"; label: a name for the run; after: called
-- once the run ends, instead of asking for the /reload. Returns true once started.
function Pace.Start(mode, label, after)
    if run then report("already running"); return end
    local auto = mode ~= "manual"
    if auto and InCombatLockdown() then report("not in combat"); return end
    if auto and mapShown() then
        report("close the map first")
        return
    end
    -- Nothing of another addon is timed: deep times the game's own map steps (timeGameMapSteps).
    if mode == "deep" then timeGameMapSteps() end
    local nowMs = now()
    run = {
        mode = mode, auto = auto, label = label, after = after, start = nowMs, last = nowMs, step = 0,
        frames = {}, marks = {}, shown = mapShown(), kb = collectgarbage("count"), addons = loadedAddonNames(),
    }
    spent, calls, stacks = {}, {}, {}
    sampler:Show()
    if not addonProfiler() then report("the game's addon profiler is off: frame times only") end
    if auto then
        report(string.format("running %ds%s, the map opens and closes 3 times", Pace.LENGTH, label and (" (" .. label .. ")") or ""))
    else
        report(string.format("running %ds: open and close the map (M) 3 times", Pace.LENGTH))
    end
    return true
end

-- Deep's second run: the game's quest pins off, put back afterwards.
local function restoreQuestPins()
    local data = mapPaceData()
    if data.poiWas == nil then return end
    if InCombatLockdown() then
        afterCombat(restoreQuestPins)
        return
    end
    if type(SetCVar) == "function" then pcall(SetCVar, "questPOI", data.poiWas) end
    report("the game's quest pins are back (questPOI " .. tostring(data.poiWas) .. ")")
    data.poiWas = nil
end

local function startSecondDeepRun()
    if InCombatLockdown() then report("combat: second run skipped"); return end
    local data = mapPaceData()
    local questPinsSetting = type(GetCVar) == "function" and GetCVar("questPOI") or nil
    if questPinsSetting ~= nil then data.poiWas = questPinsSetting end
    if type(SetCVar) == "function" then pcall(SetCVar, "questPOI", "0") end
    local started = Pace.Start("deep", "quest pins off", function()
        restoreQuestPins()
        reloadSoon()
    end)
    if not started then restoreQuestPins() end
end

-- The second run starts as soon as the first ends: its first open is a second in.
function Pace.Deep()
    if run then report("already running"); return end
    Pace.Start("deep", "quest pins on", function()
        report("first run done, the second turns the game's quest pins off")
        startSecondDeepRun()
    end)
end

onEvent("PLAYER_REGEN_DISABLED", function()
    if run and run.auto then
        run.after = function()
            restoreQuestPins()
            reloadSoon()
        end
        report("combat: stopped")
        finish()
    end
end)

-- A reload during the second run left the pins off.
onEvent("PLAYER_LOGIN", function() C_Timer.After(1, restoreQuestPins) end)

function Pace.Run(command)
    command = command or ""
    if command == "clear" then
        mapPaceData().runs = {}
        report("saved runs cleared")
    elseif command == "manual" then
        Pace.Start("manual")
    elseif command == "deep" then
        Pace.Deep()
    else
        Pace.Start("auto")
    end
end

SLASH_DEVMAPPACE1 = "/mappace"
SlashCmdList.DEVMAPPACE = function(message) Pace.Run(message or "") end
