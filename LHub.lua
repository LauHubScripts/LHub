--[[
    LHub · Raise a Catboy
    UI: Fluent (dawid-scripts)
    Places the best catboys from your inventory into your cafe.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LP = Players.LocalPlayer

-- Close a previous LHub instance if one exists
if getgenv then
    local old = getgenv().LHub
    if old and old.Destroy then
        pcall(old.Destroy)
    end
end

--// Constants ------------------------------------------------------------------
local FLUENT_URL = "https://github.com/dawid-scripts/Fluent/releases/latest/download/main.lua"
local SAVE_URL = "https://raw.githubusercontent.com/dawid-scripts/Fluent/master/Addons/SaveManager.lua"
local INTERFACE_URL = "https://raw.githubusercontent.com/dawid-scripts/Fluent/master/Addons/InterfaceManager.lua"

local ZONE_NEAR = "Near me"
local ZONE_CENTER = "Cafe center"

local PLACE_CONFIRM_TIMEOUT = 2.5 -- seconds to wait for the server to accept a placement
local PICKUP_CONFIRM_TIMEOUT = 4  -- seconds to wait for the server to accept a pick-up
local PLACE_COOLDOWN = 1.1        -- the game enforces 1s between placements
local MAX_SPOT_RETRIES = 6        -- different spots tried per catboy
local MAX_STEPS = 40              -- action cap per run
local AUTO_DELAY = 1.5            -- auto mode debounce
local AUTO_FAIL_COOLDOWN = 30     -- seconds before retrying a failed catboy (auto mode)
local SEARCH_RADIUS = 45          -- free-space search radius (studs)
local RANGE_MARGIN = 0.95         -- fraction of the click range used as the maximum

--// Game modules ---------------------------------------------------------------
local function waitPath(root, ...)
    local obj = root
    for _, name in ipairs({ ... }) do
        obj = obj and obj:WaitForChild(name, 15)
    end
    return obj
end

local Shared = ReplicatedStorage:WaitForChild("Shared", 15)
local Constants = require(waitPath(Shared, "Constants"))
local Net = require(waitPath(Shared, "Net"))
local PM = require(waitPath(Shared, "Util", "Placement"))
local PCfg = require(waitPath(Shared, "Config", "PlacementConfig"))
local PlotConfig = require(waitPath(Shared, "Config", "PlotConfig"))
local Snapshot = require(waitPath(LP, "PlayerScripts", "Client", "Controllers", "SnapshotController"))

local Attr = Constants.Attr
local ItemKind = Constants.ItemKind

local function getRemote(name)
    local ok, remote = pcall(function()
        return Net.Event(name)
    end)
    if ok and typeof(remote) == "Instance" then
        return remote
    end
    return ReplicatedStorage:WaitForChild("Remotes"):FindFirstChild(name, true)
end

local PlaceRemote = getRemote("RequestPlaceAt")
local PickUpRemote = getRemote("RequestPickUp")

--// State ----------------------------------------------------------------------
local State = {
    busy = false,
    destroyed = false,
    auto = false,
    replace = false,
    zone = ZONE_NEAR,
    gap = 0.5,
    failed = {}, -- [itemId] = os.clock() of the last failure
}

local connections = {}
local Fluent, Window, StatusParagraph, InventoryParagraph

local function track(connection)
    connections[#connections + 1] = connection
    return connection
end

--// Utilities ------------------------------------------------------------------
local function fmt(n)
    local units = { { 1e12, "T" }, { 1e9, "B" }, { 1e6, "M" }, { 1e3, "K" } }
    for _, u in ipairs(units) do
        if n >= u[1] then
            return string.format("%.3g%s", n / u[1], u[2])
        end
    end
    return tostring(math.floor(n))
end

local function notify(title, content, duration)
    if Fluent and not State.destroyed then
        Fluent:Notify({ Title = title, Content = content, Duration = duration or 5 })
    end
end

local function getHRP()
    local char = LP.Character
    return char and char:FindFirstChild("HumanoidRootPart")
end

local function findTool(itemId)
    for _, container in ipairs({ LP:FindFirstChild("Backpack"), LP.Character }) do
        if container then
            for _, tool in ipairs(container:GetChildren()) do
                if tool:IsA("Tool") and tool:GetAttribute(Attr.ItemId) == itemId then
                    return tool
                end
            end
        end
    end
    return nil
end

local function displayName(item)
    local tool = findTool(item.id)
    return tool and tool.Name or item.catboyId or item.id
end

local function itemRadius(itemId)
    local tool = findTool(itemId)
    local r = tool and tool:GetAttribute(Attr.Radius)
    if type(r) == "number" and r > 0 then
        return r
    end
    return PCfg.Spacing.CatboyMax
end

--// Inventory ------------------------------------------------------------------
local function readItems()
    local snap = Snapshot.Get()
    local list = {}
    if type(snap) == "table" and type(snap.items) == "table" then
        for _, it in pairs(snap.items) do
            if type(it) == "table" and it.kind == ItemKind.Catboy then
                list[#list + 1] = {
                    id = it.id,
                    catboyId = it.catboyId,
                    rarity = it.rarity,
                    mutation = it.mutation,
                    value = tonumber(it.sellValue) or 0,
                    placed = type(it.placed) == "string" and it.placed ~= "",
                }
            end
        end
    end
    return list
end

local function byValueDesc(a, b)
    if a.value ~= b.value then
        return a.value > b.value
    end
    return tostring(a.id) < tostring(b.id)
end

local function capacity()
    local level = LP:GetAttribute(Attr.PenLevel)
    level = type(level) == "number" and level or 0
    local best, pods = -math.huge, 0
    for _, entry in pairs(PlotConfig.Pen.Levels) do
        if entry.Level <= level and best < entry.Level then
            best = entry.Level
            pods = entry.Pods
        end
    end
    return pods
end

local function split(items)
    local placed, unplaced = {}, {}
    for _, it in ipairs(items) do
        if it.placed then
            placed[#placed + 1] = it
        else
            unplaced[#unplaced + 1] = it
        end
    end
    table.sort(placed, byValueDesc)
    table.sort(unplaced, byValueDesc)
    return placed, unplaced
end

--// Plot -----------------------------------------------------------------------
local function getContext()
    local slot = LP:GetAttribute(Attr.PlotSlot or "PlotSlot")
    if type(slot) ~= "number" then
        return nil, "You don't have a plot assigned yet."
    end

    local plot
    local lobby = workspace:FindFirstChild("Lobby")
    local bases = lobby and lobby:FindFirstChild("Bases")
    for _, model in ipairs(bases and bases:GetChildren() or {}) do
        if model:IsA("Model") and model:GetAttribute(Attr.BaseIndex) == slot then
            plot = model
            break
        end
    end
    if not plot then
        for _, model in ipairs(workspace:GetDescendants()) do
            if model:IsA("Model") and model:GetAttribute(Attr.BaseIndex) == slot then
                plot = model
                break
            end
        end
    end
    if not plot then
        return nil, "Your plot was not found."
    end

    local floor = plot:FindFirstChild(Constants.BasePart.Floor)
    local areaString = plot:GetAttribute(Attr.PlacementArea)
    if not (floor and floor:IsA("BasePart")) or type(areaString) ~= "string" then
        return nil, "Your plot is not ready yet."
    end

    local area = PM.Decode(areaString)
    if not area then
        return nil, "Could not read the placement area."
    end

    return { plot = plot, area = area, frame = PM.BaseFrame(floor) }
end

local function getAnchors(ctx)
    local list = {}
    local runtime = workspace:FindFirstChild("Runtime")
    local folder = runtime and runtime:FindFirstChild("Placed")
    for _, part in ipairs(folder and folder:GetChildren() or {}) do
        if part:IsA("BasePart") and part:GetAttribute("OwnerUserId") == LP.UserId then
            local x, z = PM.ToLocal(ctx.frame, part.Position)
            local r = part:GetAttribute(Attr.Radius)
            list[#list + 1] = {
                X = x,
                Z = z,
                R = type(r) == "number" and r or PCfg.Spacing.EggRadius,
                Id = part:GetAttribute(Attr.ItemId),
            }
        end
    end
    return list
end

local function isPlacedInWorld(itemId)
    local runtime = workspace:FindFirstChild("Runtime")
    local folder = runtime and runtime:FindFirstChild("Placed")
    return folder ~= nil and folder:FindFirstChild(LP.UserId .. "_" .. itemId) ~= nil
end

local function isPlacedInSnapshot(itemId)
    for _, it in ipairs(readItems()) do
        if it.id == itemId then
            return it.placed
        end
    end
    return false
end

local function waitUntil(predicate, timeout)
    local deadline = os.clock() + timeout
    while os.clock() < deadline do
        if State.destroyed then
            return false
        end
        if predicate() then
            return true
        end
        task.wait(0.1)
    end
    return predicate()
end

--// Placement ------------------------------------------------------------------
local function searchOrigin(ctx)
    local minX, maxX, minZ, maxZ = PM.Bounds(ctx.area)
    if State.zone == ZONE_NEAR then
        local hrp = getHRP()
        if hrp then
            local x, z = PM.ToLocal(ctx.frame, hrp.Position)
            return math.clamp(x, minX, maxX), math.clamp(z, minZ, maxZ)
        end
    end
    return (minX + maxX) / 2, (minZ + maxZ) / 2
end

local function placeOne(item, ctx, anchors, blocked)
    local radius = itemRadius(item.id)
    local originX, originZ = searchOrigin(ctx)
    local yaw = PM.SnapYaw(PCfg.DefaultYaw)
    local maxRange = PCfg.ClickRangeStuds * RANGE_MARGIN

    local function filter(x, z)
        local hrp = getHRP()
        if hrp then
            local world = PM.ToWorld(ctx.frame, x, z, 0).Position
            if (world - hrp.Position).Magnitude > maxRange then
                return false
            end
        end
        for _, b in ipairs(blocked) do
            local dx, dz = b[1] - x, b[2] - z
            if dx * dx + dz * dz < 2.25 then
                return false
            end
        end
        return true
    end

    for _ = 1, MAX_SPOT_RETRIES do
        local x, z = PM.FindFree(ctx.area, originX, originZ, radius + State.gap, anchors, item.id, SEARCH_RADIUS, nil, filter)
        if not x then
            return false, "no free space within reach"
        end

        PlaceRemote:FireServer({ itemId = item.id, x = x, z = z, yaw = yaw })

        local accepted = waitUntil(function()
            return isPlacedInWorld(item.id) or isPlacedInSnapshot(item.id)
        end, PLACE_CONFIRM_TIMEOUT)

        if accepted then
            anchors[#anchors + 1] = { X = x, Z = z, R = radius, Id = item.id }
            return true
        end
        blocked[#blocked + 1] = { x, z }
    end
    return false, "the server rejected every spot tried"
end

local function pickUp(item)
    PickUpRemote:FireServer({ itemId = item.id })
    return waitUntil(function()
        return not isPlacedInSnapshot(item.id) and not isPlacedInWorld(item.id)
    end, PICKUP_CONFIRM_TIMEOUT)
end

--// UI status ------------------------------------------------------------------
local function refreshStatus()
    if State.destroyed or not StatusParagraph then
        return
    end
    local items = readItems()
    local placed, unplaced = split(items)
    local lines = {
        string.format("Placed: %d / %d", #placed, capacity()),
        string.format("Unplaced in inventory: %d", #unplaced),
    }
    if unplaced[1] then
        lines[#lines + 1] = string.format("Best available: %s ($%s)", displayName(unplaced[1]), fmt(unplaced[1].value))
    end
    StatusParagraph:SetDesc(table.concat(lines, "\n"))

    if InventoryParagraph then
        local rows = {}
        for i = 1, math.min(#unplaced, 15) do
            local it = unplaced[i]
            local mutation = (type(it.mutation) == "string" and it.mutation ~= "") and (" · " .. it.mutation) or ""
            rows[#rows + 1] = string.format("%d. %s · %s%s · $%s", i, displayName(it), tostring(it.rarity), mutation, fmt(it.value))
        end
        InventoryParagraph:SetDesc(#rows > 0 and table.concat(rows, "\n") or "You have no unplaced catboys.")
    end
end

--// Main logic -----------------------------------------------------------------
local function runInner(auto)
    local items = readItems()
    local cap = capacity()
    local placed, unplaced = split(items)

    local function usable(list, failedThisRun)
        local out = {}
        for _, it in ipairs(list) do
            local failedAt = State.failed[it.id]
            local coolingDown = auto and failedAt and (os.clock() - failedAt) < AUTO_FAIL_COOLDOWN
            if not failedThisRun[it.id] and not coolingDown then
                out[#out + 1] = it
            end
        end
        return out
    end

    local failedThisRun = {}
    if not auto then
        State.failed = {}
    end

    local candidates = usable(unplaced, failedThisRun)
    local worst = placed[#placed]
    local canReplace = State.replace and worst and candidates[1] and candidates[1].value > worst.value
    if #candidates == 0 or (#placed >= cap and not canReplace) then
        if not auto then
            if #candidates == 0 then
                notify("LHub", "You have no unplaced catboys.")
            else
                notify("LHub", "Your cafe is full and there are no upgrades available.")
            end
        end
        return
    end

    local ctx, why = getContext()
    if not ctx then
        notify("LHub", why)
        return
    end

    local anchors = getAnchors(ctx)
    local blocked = {}
    local done, problems, swaps = {}, {}, 0

    for _ = 1, MAX_STEPS do
        if State.destroyed then
            return
        end

        items = readItems()
        placed, unplaced = split(items)
        candidates = usable(unplaced, failedThisRun)
        local best = candidates[1]
        if not best then
            break
        end

        if #placed >= cap then
            local weakest = placed[#placed]
            if not (State.replace and weakest and best.value > weakest.value) then
                break
            end
            if not pickUp(weakest) then
                problems[#problems + 1] = "could not pick up " .. displayName(weakest)
                break
            end
            swaps += 1
            anchors = getAnchors(ctx)
            task.wait(PLACE_COOLDOWN)
        else
            local ok, reason = placeOne(best, ctx, anchors, blocked)
            if ok then
                done[#done + 1] = string.format("%s ($%s)", displayName(best), fmt(best.value))
            else
                failedThisRun[best.id] = true
                State.failed[best.id] = os.clock()
                problems[#problems + 1] = string.format("%s: %s", displayName(best), reason)
            end
            task.wait(PLACE_COOLDOWN)
        end
    end

    local parts = {}
    if #done > 0 then
        parts[#parts + 1] = "Placed: " .. table.concat(done, ", ")
    end
    if swaps > 0 then
        parts[#parts + 1] = string.format("Swaps: %d", swaps)
    end
    if #problems > 0 then
        parts[#parts + 1] = "Issues: " .. table.concat(problems, "; ")
    end
    if #parts > 0 then
        notify("LHub", table.concat(parts, "\n"), 8)
    end
end

local function run(auto)
    if State.busy or State.destroyed then
        return
    end
    State.busy = true
    local ok, err = pcall(runInner, auto)
    State.busy = false
    if not ok then
        warn("[LHub] " .. tostring(err))
        notify("LHub · error", tostring(err), 8)
    end
    refreshStatus()
end

local autoPending = false
local function scheduleAuto()
    if autoPending or not State.auto or State.destroyed then
        return
    end
    autoPending = true
    task.delay(AUTO_DELAY, function()
        autoPending = false
        if State.auto and not State.destroyed then
            run(true)
        end
    end)
end

--// Interface ------------------------------------------------------------------
local function loadRemote(url)
    return loadstring(game:HttpGet(url))()
end

Fluent = loadRemote(FLUENT_URL)

local function createWindow(acrylic)
    return Fluent:CreateWindow({
        Title = "LHub",
        SubTitle = "Raise a Catboy",
        TabWidth = 160,
        Size = UDim2.fromOffset(580, 460),
        Acrylic = acrylic,
        Theme = "Dark",
        MinimizeKey = Enum.KeyCode.LeftControl,
    })
end

local okWindow, result = pcall(createWindow, true)
if not okWindow then
    warn("[LHub] Acrylic unavailable, using solid theme: " .. tostring(result))
    result = createWindow(false)
end
Window = result

local Tabs = {
    Home = Window:AddTab({ Title = "Cafe", Icon = "home" }),
    Inventory = Window:AddTab({ Title = "Inventory", Icon = "package" }),
    Settings = Window:AddTab({ Title = "Settings", Icon = "settings" }),
}
local Options = Fluent.Options

StatusParagraph = Tabs.Home:AddParagraph({ Title = "Status", Content = "Loading..." })

Tabs.Home:AddButton({
    Title = "Place best catboys now",
    Callback = function()
        task.spawn(run, false)
    end,
})

Tabs.Home:AddToggle("AutoPlace", {
    Title = "Auto place",
    Default = false,
}):OnChanged(function(value)
    State.auto = value
    if value then
        scheduleAuto()
    end
end)

Tabs.Home:AddToggle("ReplaceWorst", {
    Title = "Replace the weakest",
    Default = false,
}):OnChanged(function(value)
    State.replace = value
end)

Tabs.Home:AddDropdown("Zone", {
    Title = "Placement zone",
    Values = { ZONE_NEAR, ZONE_CENTER },
    Multi = false,
    Default = 1,
}):OnChanged(function(value)
    State.zone = value
end)

Tabs.Home:AddSlider("Gap", {
    Title = "Extra spacing",
    Default = 0.5,
    Min = 0,
    Max = 3,
    Rounding = 2,
    Callback = function(value)
        State.gap = value
    end,
})

InventoryParagraph = Tabs.Inventory:AddParagraph({ Title = "Best unplaced", Content = "Loading..." })
Tabs.Inventory:AddButton({
    Title = "Refresh",
    Callback = refreshStatus,
})

-- Settings: theme and saved config (optional, never blocks the hub if it fails)
pcall(function()
    local SaveManager = loadRemote(SAVE_URL)
    local InterfaceManager = loadRemote(INTERFACE_URL)
    SaveManager:SetLibrary(Fluent)
    InterfaceManager:SetLibrary(Fluent)
    SaveManager:IgnoreThemeSettings()
    SaveManager:SetIgnoreIndexes({})
    InterfaceManager:SetFolder("LHub")
    SaveManager:SetFolder("LHub/RaiseACatboy")
    InterfaceManager:BuildInterfaceSection(Tabs.Settings)
    SaveManager:BuildConfigSection(Tabs.Settings)
    SaveManager:LoadAutoloadConfig()
end)

Window:SelectTab(1)

track(Snapshot.Changed:Connect(function()
    refreshStatus()
    scheduleAuto()
end))
refreshStatus()

--// Clean shutdown -------------------------------------------------------------
local function destroy()
    State.destroyed = true
    State.auto = false
    for _, c in ipairs(connections) do
        pcall(function()
            c:Disconnect()
        end)
    end
    table.clear(connections)
    pcall(function()
        Fluent:Destroy()
    end)
    if getgenv then
        getgenv().LHub = nil
    end
end

if getgenv then
    getgenv().LHub = {
        Destroy = destroy,
        Run = function()
            task.spawn(run, false)
        end,
    }
end

notify("LHub", "Loaded. Press Left Ctrl to minimize.", 4)
