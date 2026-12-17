--[[
    Chat Tracker v2.1 by .void__

    A searchable, draggable, resizable log of in-game chat.
    Shift+B shows/hides the window. Click "?" for the search syntax.
    Click a message to show only that sender; click again to clear.
    Scroll to the top of the log to load older messages.

    Optional config, set before running:
        getgenv().ChatTrackerConfig = {
            maxHistory = 50000,        -- messages kept in memory (all searchable)
            maxDisplay = 350,          -- rows rendered at once (the scroll window)
            implicitOperator = "OR",   -- what "a b" means: "OR" or "AND"
        }
    getgenv().MAX_MESSAGES still works as an alias for maxDisplay.

    Memory: a stored message costs very roughly 1 KB in a 20-player server,
    mostly the position snapshot behind ~distance searches. The default
    50,000-message history therefore tops out somewhere around 50 MB.

    Running the script again replaces the previous window instead of stacking.
]]

if not game:IsLoaded() then
    game.Loaded:Wait()
end

local Players = game:GetService("Players")
local TextChatService = game:GetService("TextChatService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local CoreGui = game:GetService("CoreGui")
local LocalPlayer = Players.LocalPlayer

local env = if getgenv then getgenv() else _G

if type(env.ChatTracker) == "table" and type(env.ChatTracker.destroy) == "function" then
    pcall(env.ChatTracker.destroy)
end

--------------------------------------------------------------------------------
-- Config and theme
--------------------------------------------------------------------------------

local CONFIG = {
    maxHistory = 50000,
    maxDisplay = 350,
    pageSize = 150, -- rows added per "load older/newer" step
    scanChunk = 2000, -- messages examined per frame by background scans
    loadThreshold = 80, -- px from the top/bottom edge that triggers loading
    implicitOperator = "OR",
    toggleKey = Enum.KeyCode.B,
    searchDebounce = 0.12,
    stickThreshold = 24, -- px from the bottom that still counts as "at the bottom"
    size = Vector2.new(400, 380),
    minSize = Vector2.new(340, 220),
}
if type(env.MAX_MESSAGES) == "number" then
    CONFIG.maxDisplay = env.MAX_MESSAGES
end
if type(env.ChatTrackerConfig) == "table" then
    for key, value in pairs(env.ChatTrackerConfig) do
        CONFIG[key] = value
    end
end
CONFIG.maxHistory = math.max(CONFIG.maxHistory, CONFIG.maxDisplay)
CONFIG.pageSize = math.clamp(CONFIG.pageSize, 1, CONFIG.maxDisplay)

local THEME = {
    bg = Color3.fromRGB(22, 22, 26),
    surface = Color3.fromRGB(34, 34, 40),
    surfaceHover = Color3.fromRGB(46, 46, 54),
    line = Color3.fromRGB(255, 255, 255), -- used at high transparency for hairlines
    text = Color3.fromRGB(236, 236, 241),
    muted = Color3.fromRGB(150, 150, 162),
    faint = Color3.fromRGB(100, 100, 112),
    accent = Color3.fromRGB(108, 140, 255),
    onAccent = Color3.fromRGB(255, 255, 255),
    error = Color3.fromRGB(240, 96, 96),
}

local FAMILY = "rbxasset://fonts/families/GothamSSm.json"
local FONT = {
    regular = Font.new(FAMILY, Enum.FontWeight.Regular),
    medium = Font.new(FAMILY, Enum.FontWeight.Medium),
    bold = Font.new(FAMILY, Enum.FontWeight.Bold),
    mono = Font.new("rbxasset://fonts/families/RobotoMono.json", Enum.FontWeight.Regular),
}

local HEADER_H, SEARCH_H, FOOTER_H = 36, 30, 40
local SCROLLBAR_W = 4
local LOG_TOP = SEARCH_H + 8 -- relative to Body, which starts under the header

--------------------------------------------------------------------------------
-- String helpers
--------------------------------------------------------------------------------

local function startsWith(s, prefix)
    return s:sub(1, #prefix) == prefix
end

-- User text must never be used as a Lua pattern unescaped: "?(" or "[" would
-- throw inside the filter.
local function escapePattern(s)
    return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local RICH_ESCAPES = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }

local function escapeRichText(s)
    return (s:gsub("[&<>\"']", RICH_ESCAPES))
end

-- TextChatService hands us message text with rich-text characters escaped
-- ("<3" arrives as "&lt;3"). Undo that so search and copy see what was typed.
local function unescapeRichText(s)
    return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

-- 50000 -> "50,000"
local function commas(n)
    return (tostring(n):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

local function plural(n, word)
    return ("%s %s%s"):format(commas(n), word, if n == 1 then "" else "s")
end

-- Dark team colours ("Really black", navy) vanish on a dark background, so
-- lift them toward white until they are readable.
local WHITE = Color3.new(1, 1, 1)
local function readable(color)
    local luminance = 0.2126 * color.R + 0.7152 * color.G + 0.0722 * color.B
    if luminance < 0.45 then
        return color:Lerp(WHITE, 0.25 + (0.45 - luminance))
    end
    return color
end

--------------------------------------------------------------------------------
-- Query language
--
-- A search string is compiled once into a predicate, function(entry) -> boolean,
-- which is then run against each message:
--
--     text --tokenize--> tokens --parse--> tree of closures
--
-- Grammar, loosest binding first:
--     expr  := and   { "OR"  and }
--     and   := unary { "AND" unary }
--     unary := "NOT" unary | atom
--     atom  := TERM | "(" expr ")"
--
-- Two operands with no operator between them get `implicitOperator` inserted
-- by the tokenizer, so "a b" parses as "a OR b" (or "a AND b").
--------------------------------------------------------------------------------

local Query = {}

local KEYWORDS = { AND = true, OR = true, NOT = true }
local PREFIXES = { ["%"] = true, ["?"] = true, ["*"] = true, ["~"] = true, ["#"] = true, ["\\"] = true }

local function isDelimiter(ch)
    return ch == "" or ch:find("^[%s()]") ~= nil
end

function Query.tokenize(str, implicitOperator)
    local tokens = {}
    local i, n = 1, #str

    while i <= n do
        local c = str:sub(i, i)

        if c:find("^%s") then
            i += 1
        elseif c == "(" or c == ")" then
            table.insert(tokens, { type = c })
            i += 1
        else
            -- Operators count only as whole words, so "ORANGE" and "NOTE" are terms
            -- and "NOT(a)" works.
            local word = str:match("^%u+", i)
            if word and KEYWORDS[word] and isDelimiter(str:sub(i + #word, i + #word)) then
                table.insert(tokens, { type = "op", value = word })
                i += #word
            else
                local prefix, j = "", i
                if PREFIXES[c] then
                    prefix, j = c, i + 1
                end

                local body
                local quote = str:sub(j, j)
                if quote == '"' or quote == "'" then
                    local close = str:find(quote, j + 1, true) or (n + 1)
                    body = str:sub(j + 1, close - 1)
                    i = close + 1
                    if prefix == "" then
                        prefix = "\\" -- a bare quoted phrase is plain text, never a filter
                    end
                else
                    local stop = str:find("[%s()]", j) or (n + 1)
                    body = str:sub(j, stop - 1)
                    i = stop
                end

                table.insert(tokens, { type = "term", value = prefix .. body })
            end
        end
    end

    local out = {}
    for _, tok in ipairs(tokens) do
        local prev = out[#out]
        local prevEndsOperand = prev ~= nil and (prev.type == "term" or prev.type == ")")
        local startsOperand = tok.type == "term" or tok.type == "(" or (tok.type == "op" and tok.value == "NOT")
        if prevEndsOperand and startsOperand then
            table.insert(out, { type = "op", value = implicitOperator or "OR" })
        end
        table.insert(out, tok)
    end
    return out
end

local function describeToken(tok)
    if not tok then
        return "end of query"
    elseif tok.type == "op" then
        return tok.value
    elseif tok.type == "term" then
        return '"' .. tok.value .. '"'
    end
    return tok.type
end

function Query.parse(tokens, compileTerm)
    local pos = 1

    local function isOp(value)
        local tok = tokens[pos]
        return tok ~= nil and tok.type == "op" and tok.value == value
    end

    local parseOr -- forward declaration: atoms recurse back into it

    local function parseAtom()
        local tok = tokens[pos]
        if not tok then
            error("incomplete", 0)
        elseif tok.type == "term" then
            pos += 1
            return compileTerm(tok.value)
        elseif tok.type == "(" then
            pos += 1
            local inner = parseOr()
            if not (tokens[pos] and tokens[pos].type == ")") then
                error("missing )", 0)
            end
            pos += 1
            return inner
        end
        error("unexpected " .. describeToken(tok), 0)
    end

    local function parseUnary()
        if isOp("NOT") then
            pos += 1
            local inner = parseUnary()
            return function(e)
                return not inner(e)
            end
        end
        return parseAtom()
    end

    -- Each loop iteration captures its own `l`/`r` locals. Closing over `left`
    -- directly would make the new closure call itself forever.
    local function parseAnd()
        local left = parseUnary()
        while isOp("AND") do
            pos += 1
            local l, r = left, parseUnary()
            left = function(e)
                return l(e) and r(e)
            end
        end
        return left
    end

    function parseOr()
        local left = parseAnd()
        while isOp("OR") do
            pos += 1
            local l, r = left, parseAnd()
            left = function(e)
                return l(e) or r(e)
            end
        end
        return left
    end

    local predicate = parseOr()
    if tokens[pos] then
        error("unexpected " .. describeToken(tokens[pos]), 0)
    end
    return predicate
end

local function within(a, b, limit)
    return a ~= nil and b ~= nil and (a - b).Magnitude <= limit
end

-- ctx = {
--     implicitOperator = "OR" | "AND",
--     localSlot        = roster slot of the local player,
--     info             = function(slot) -> { nameLower, displayLower, ... },
--     positionOf       = function(positions, slot) -> Vector3?,
--     resolvePlayer    = function(prefix, positions) -> slot?,
-- }
function Query.compileTerm(raw, ctx)
    local first, rest = raw:sub(1, 1), raw:sub(2):lower()

    if first == "\\" then
        return function(e)
            return e.textLower:find(rest, 1, true) ~= nil
        end
    end

    -- Proximity only for an exact "~N" / "name~N" shape, so "hi~there" is plain text.
    local who, limit = raw:match("^([^~]*)~(%d+%.?%d*)$")
    limit = tonumber(limit)
    if limit then
        who = who:gsub("^%?", ""):lower()
        if who == "" then
            return function(e)
                local sender = ctx.positionOf(e.positions, e.sender)
                return within(sender, ctx.positionOf(e.positions, ctx.localSlot), limit)
            end
        end
        return function(e)
            local target = ctx.resolvePlayer(who, e.positions)
            if not target then
                return false
            end
            return within(ctx.positionOf(e.positions, e.sender), ctx.positionOf(e.positions, target), limit)
        end
    end

    if first == "%" then
        return function(e)
            return e.teamLower:find(rest, 1, true) ~= nil
        end
    elseif first == "#" then
        return function(e)
            return e.channelLower:find(rest, 1, true) ~= nil
        end
    elseif first == "?" then
        return function(e)
            local info = ctx.info(e.sender)
            return startsWith(info.nameLower, rest) or startsWith(info.displayLower, rest)
        end
    elseif first == "*" then
        local pattern = "%f[%w]" .. escapePattern(rest) .. "%f[%W]"
        return function(e)
            return e.textLower:find(pattern) ~= nil
        end
    end

    local needle = raw:lower()
    return function(e)
        return e.textLower:find(needle, 1, true) ~= nil
    end
end

function Query.compile(text, ctx)
    local tokens = Query.tokenize(text, ctx.implicitOperator)
    return Query.parse(tokens, function(raw)
        return Query.compileTerm(raw, ctx)
    end)
end

--------------------------------------------------------------------------------
-- Roster and position snapshots
--
-- Every player seen this session gets a small integer "slot". Messages store
-- the sender's slot instead of copies of their names, and the roster keeps
-- the names even after the player leaves.
--------------------------------------------------------------------------------

local roster = {} -- slot -> { userId, name, displayName, nameLower, displayLower }
local slotOf = {} -- userId -> slot

local function register(player)
    local slot = slotOf[player.UserId]
    local info = slot and roster[slot]
    if info and info.name == player.Name and info.displayName == player.DisplayName then
        return slot
    end
    if not slot then
        slot = #roster + 1
        slotOf[player.UserId] = slot
    end
    roster[slot] = {
        userId = player.UserId,
        name = player.Name,
        displayName = player.DisplayName,
        nameLower = player.Name:lower(),
        displayLower = player.DisplayName:lower(),
    }
    return slot
end

local function rootPosition(player)
    local character = player.Character
    if not character then
        return nil
    end
    local root = character:FindFirstChild("HumanoidRootPart") or character.PrimaryPart
    return root and root.Position
end

-- Each message stores where every player stood when it was sent, so "~50"
-- can be answered later. That snapshot is the bulk of a message's memory, so
-- it is packed into a Luau `buffer`: one flat block of raw bytes, 14 per
-- player (a u16 slot, then X, Y, Z as f32). A table of Vector3s would cost a
-- ~32-byte hash node per player plus a table header and a separate allocation.
local POS_STRIDE = 14
local MAX_SLOT = 65535 -- largest value a u16 can hold

local function snapshotPositions()
    local players = Players:GetPlayers()
    local packed = buffer.create(#players * POS_STRIDE)
    local count = 0
    for _, player in ipairs(players) do
        local position = rootPosition(player)
        local slot = slotOf[player.UserId] or register(player)
        if position and slot <= MAX_SLOT then
            local offset = count * POS_STRIDE
            buffer.writeu16(packed, offset, slot)
            buffer.writef32(packed, offset + 2, position.X)
            buffer.writef32(packed, offset + 6, position.Y)
            buffer.writef32(packed, offset + 10, position.Z)
            count += 1
        end
    end
    if count < #players then -- some players had no character; shrink to fit
        local trimmed = buffer.create(count * POS_STRIDE)
        buffer.copy(trimmed, 0, packed, 0, count * POS_STRIDE)
        packed = trimmed
    end
    return packed
end

local function positionOf(packed, slot)
    for offset = 0, buffer.len(packed) - POS_STRIDE, POS_STRIDE do
        if buffer.readu16(packed, offset) == slot then
            return Vector3.new(
                buffer.readf32(packed, offset + 2),
                buffer.readf32(packed, offset + 6),
                buffer.readf32(packed, offset + 10)
            )
        end
    end
    return nil
end

local function nameScore(name, prefix)
    if name == prefix then
        return 0
    elseif startsWith(name, prefix) then
        return #name
    end
    return math.huge
end

-- For "john~50": among players present when the message was sent, an exact
-- username/display-name match wins; otherwise the shortest name with that prefix.
local function resolvePlayer(prefix, packed)
    local best, bestScore = nil, math.huge
    for offset = 0, buffer.len(packed) - POS_STRIDE, POS_STRIDE do
        local slot = buffer.readu16(packed, offset)
        local info = roster[slot]
        if info then
            local score = math.min(nameScore(info.nameLower, prefix), nameScore(info.displayLower, prefix))
            if score < bestScore then
                best, bestScore = slot, score
            end
        end
    end
    return best
end

-- TeamColor.Color makes a new Color3 on every read; share one per colour.
local teamColors = {}
local function teamColorOf(team)
    local key = team.TeamColor.Number
    local color = teamColors[key]
    if not color then
        color = team.TeamColor.Color
        teamColors[key] = color
    end
    return color
end

local queryContext = {
    implicitOperator = CONFIG.implicitOperator,
    localSlot = register(LocalPlayer),
    info = function(slot)
        return roster[slot]
    end,
    positionOf = positionOf,
    resolvePlayer = resolvePlayer,
}

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

local alive = true
local connections = {}

-- For connections that outlive any one row. Row connections use plain :Connect
-- and die with their row's instance.
local function bind(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(connections, connection)
    return connection
end

--------------------------------------------------------------------------------
-- UI primitives
--------------------------------------------------------------------------------

local function create(className, props, children)
    local instance = Instance.new(className)
    local parent = props.Parent
    props.Parent = nil
    for key, value in pairs(props) do
        instance[key] = value
    end
    for _, child in ipairs(children or {}) do
        child.Parent = instance
    end
    instance.Parent = parent -- parent last, after all properties are set
    return instance
end

local function corner(radius)
    return create("UICorner", { CornerRadius = UDim.new(0, radius) })
end

local function padding(x, y)
    return create("UIPadding", {
        PaddingLeft = UDim.new(0, x),
        PaddingRight = UDim.new(0, x),
        PaddingTop = UDim.new(0, y or 0),
        PaddingBottom = UDim.new(0, y or 0),
    })
end

local function textLabel(props)
    props.BackgroundTransparency = 1
    props.FontFace = props.FontFace or FONT.regular
    props.TextColor3 = props.TextColor3 or THEME.text
    props.TextSize = props.TextSize or 13
    props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Left
    return create("TextLabel", props)
end

local function hairline(props)
    props.BackgroundColor3 = THEME.line
    props.BackgroundTransparency = 0.93
    props.BorderSizePixel = 0
    return create("Frame", props)
end

local mouse = LocalPlayer:GetMouse()
local HAND_CURSOR = "rbxasset://SystemCursors/PointingHand"

local function setHandCursor(on)
    if on then
        mouse.Icon = HAND_CURSOR
    elseif mouse.Icon == HAND_CURSOR then
        mouse.Icon = ""
    end
end

local FAST = TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

-- One button component with two looks:
--   "ghost"  transparent until hovered (title-bar icons, Copy, Clear)
--   "toggle" grey when off, accent-filled when on (Highlight, Colors)
-- Returns the button and a setter for its on/off state.
local function button(props, kind)
    local state = { hovered = false, on = false }
    props.AutoButtonColor = false
    props.BorderSizePixel = 0
    props.FontFace = props.FontFace or FONT.medium
    props.TextSize = props.TextSize or 12
    local instance = create("TextButton", props, { corner(6) })

    local function refresh()
        local bg, bgTransparency, fg
        if state.on then
            bg, bgTransparency, fg = THEME.accent, 0, THEME.onAccent
        elseif state.hovered then
            bg, bgTransparency, fg = THEME.surfaceHover, 0, THEME.text
        elseif kind == "toggle" then
            bg, bgTransparency, fg = THEME.surface, 0, THEME.muted
        else
            bg, bgTransparency, fg = THEME.surface, 1, THEME.muted
        end
        TweenService:Create(instance, FAST, {
            BackgroundColor3 = bg,
            BackgroundTransparency = bgTransparency,
            TextColor3 = fg,
        }):Play()
    end

    bind(instance.MouseEnter, function()
        state.hovered = true
        setHandCursor(true)
        refresh()
    end)
    bind(instance.MouseLeave, function()
        state.hovered = false
        setHandCursor(false)
        refresh()
    end)
    refresh()

    return instance, function(on)
        state.on = on
        refresh()
    end
end

-- Pass a width for buttons whose label changes, so they can't grow into
-- their neighbours; omit it to size the pill to its text.
local function pillButton(text, order, parent, kind, width)
    return button({
        Name = text,
        Text = text,
        LayoutOrder = order,
        AutomaticSize = if width then Enum.AutomaticSize.None else Enum.AutomaticSize.X,
        Size = UDim2.fromOffset(width or 0, 24),
        Parent = parent,
    }, kind)
end

--------------------------------------------------------------------------------
-- Window
--------------------------------------------------------------------------------

local Gui = create("ScreenGui", {
    Name = "ChatTracker",
    ResetOnSpawn = false,
    IgnoreGuiInset = true, -- offsets equal screen pixels, which keeps drag/clamp maths simple
    ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
    DisplayOrder = 100,
})

-- Main has rounded corners, so no child paints a background at its edges
-- (ClipsDescendants clips to the rectangle, not the rounded shape).
local Main = create("Frame", {
    Name = "Main",
    Size = UDim2.fromOffset(CONFIG.size.X, CONFIG.size.Y),
    BackgroundColor3 = THEME.bg,
    BorderSizePixel = 0,
    ClipsDescendants = true,
    Parent = Gui,
}, {
    corner(10),
    create("UIStroke", { Color = THEME.line, Transparency = 0.9, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }),
})

-- Header -----------------------------------------------------------------------

local Header = create("Frame", {
    Name = "Header",
    BackgroundTransparency = 1,
    Size = UDim2.new(1, 0, 0, HEADER_H),
    Parent = Main,
})

textLabel({
    Name = "Title",
    Position = UDim2.fromOffset(14, 0),
    Size = UDim2.new(1, -110, 1, 0),
    Text = "Chat Tracker",
    FontFace = FONT.bold,
    TextSize = 14,
    Parent = Header,
})

local function headerButton(text, slot)
    return button({
        Name = text,
        Text = text,
        TextSize = 15,
        AnchorPoint = Vector2.new(1, 0.5),
        Position = UDim2.new(1, -6 - (slot - 1) * 28, 0.5, 0),
        Size = UDim2.fromOffset(26, 26),
        Parent = Header,
    }, "ghost")
end

local CloseButton = headerButton("×", 1)
local CollapseButton = headerButton("–", 2)
local HelpButton, setHelpButtonOn = headerButton("?", 3)

-- Body -------------------------------------------------------------------------

local Body = create("Frame", {
    Name = "Body",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, HEADER_H),
    Size = UDim2.new(1, 0, 1, -HEADER_H),
    Parent = Main,
})

local SearchStroke = create("UIStroke", {
    Color = THEME.error,
    Thickness = 1,
    Enabled = false,
    ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
})

local SearchRow = create("Frame", {
    Name = "Search",
    BackgroundColor3 = THEME.surface,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(10, 0),
    Size = UDim2.new(1, -20, 0, SEARCH_H),
    Parent = Body,
}, { corner(8), SearchStroke })

local STATUS_W = 124

local SearchBox = create("TextBox", {
    Name = "Query",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(10, 0),
    Size = UDim2.new(1, -(STATUS_W + 26), 1, 0),
    ClipsDescendants = true,
    ClearTextOnFocus = false,
    Text = "",
    PlaceholderText = "Search messages…",
    PlaceholderColor3 = THEME.faint,
    TextColor3 = THEME.text,
    FontFace = FONT.regular,
    TextSize = 13,
    TextXAlignment = Enum.TextXAlignment.Left,
    Parent = SearchRow,
})

local StatusLabel = textLabel({
    Name = "Status",
    AnchorPoint = Vector2.new(1, 0),
    Position = UDim2.new(1, -10, 0, 0),
    Size = UDim2.new(0, STATUS_W, 1, 0),
    TextColor3 = THEME.faint,
    TextSize = 12,
    TextXAlignment = Enum.TextXAlignment.Right,
    TextTruncate = Enum.TextTruncate.AtEnd,
    Parent = SearchRow,
})

local CONTENT_SIZE = UDim2.new(1, -8, 1, -(LOG_TOP + FOOTER_H + 4))
local CONTENT_POS = UDim2.fromOffset(4, LOG_TOP)

local LogLayout = create("UIListLayout", {
    SortOrder = Enum.SortOrder.LayoutOrder,
    Padding = UDim.new(0, 1),
})

local Log = create("ScrollingFrame", {
    Name = "Log",
    BackgroundTransparency = 1,
    BorderSizePixel = 0,
    Position = CONTENT_POS,
    Size = CONTENT_SIZE,
    CanvasSize = UDim2.new(),
    ScrollBarThickness = SCROLLBAR_W,
    ScrollBarImageColor3 = THEME.faint,
    ScrollingDirection = Enum.ScrollingDirection.Y,
    Parent = Body,
}, { LogLayout })

local EmptyLabel = textLabel({
    Name = "Empty",
    Position = CONTENT_POS,
    Size = CONTENT_SIZE,
    TextColor3 = THEME.faint,
    TextXAlignment = Enum.TextXAlignment.Center,
    Text = "No messages yet",
    Parent = Body,
})

-- Feedback ("Copied 42 messages") floats over the log instead of replacing
-- button labels, so a long message can't push into the other buttons.
local Toast = create("TextLabel", {
    Name = "Toast",
    Visible = false,
    AnchorPoint = Vector2.new(0.5, 0),
    Position = UDim2.new(0.5, 0, 0, LOG_TOP + 6),
    AutomaticSize = Enum.AutomaticSize.X,
    Size = UDim2.fromOffset(0, 24),
    BackgroundColor3 = THEME.surfaceHover,
    TextColor3 = THEME.text,
    FontFace = FONT.medium,
    TextSize = 12,
    BorderSizePixel = 0,
    ZIndex = 7,
    Parent = Body,
}, { corner(12), padding(12) })

local toastToken = 0
local toastFade = nil
local function toast(text, color)
    toastToken += 1
    local token = toastToken
    if toastFade then
        toastFade:Cancel() -- otherwise an old fade-out keeps running over the new message
        toastFade = nil
    end
    Toast.Text = text
    Toast.TextColor3 = color or THEME.text
    Toast.BackgroundTransparency, Toast.TextTransparency = 0, 0
    Toast.Visible = true
    task.delay(1.8, function()
        if not alive or token ~= toastToken then
            return
        end
        local fade = TweenService:Create(Toast, TweenInfo.new(0.25), { BackgroundTransparency = 1, TextTransparency = 1 })
        toastFade = fade
        fade:Play()
        fade.Completed:Wait()
        if alive and token == toastToken then
            Toast.Visible = false
        end
    end)
end

local JumpButton = create("TextButton", {
    Name = "Jump",
    Visible = false,
    AnchorPoint = Vector2.new(0.5, 1),
    Position = UDim2.new(0.5, 0, 1, -(FOOTER_H + 8)),
    AutomaticSize = Enum.AutomaticSize.X,
    Size = UDim2.fromOffset(0, 24),
    BackgroundColor3 = THEME.accent,
    TextColor3 = THEME.onAccent,
    FontFace = FONT.medium,
    TextSize = 12,
    AutoButtonColor = true,
    BorderSizePixel = 0,
    ZIndex = 5,
    Parent = Body,
}, { corner(12), padding(12) })

-- Help -------------------------------------------------------------------------

local Help = create("ScrollingFrame", {
    Name = "Help",
    Visible = false,
    BackgroundTransparency = 1,
    BorderSizePixel = 0,
    Position = CONTENT_POS,
    Size = CONTENT_SIZE,
    CanvasSize = UDim2.new(),
    AutomaticCanvasSize = Enum.AutomaticSize.Y,
    ScrollBarThickness = SCROLLBAR_W,
    ScrollBarImageColor3 = THEME.faint,
    ScrollingDirection = Enum.ScrollingDirection.Y,
    Parent = Body,
})

-- Explicit width that stays clear of the scrollbar (relying on
-- VerticalScrollBarInset let text run underneath it).
local HelpContent = create("Frame", {
    Name = "Content",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(8, 0),
    Size = UDim2.new(1, -(16 + SCROLLBAR_W), 0, 0),
    AutomaticSize = Enum.AutomaticSize.Y,
    Parent = Help,
}, {
    create("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, 4) }),
    create("UIPadding", { PaddingBottom = UDim.new(0, 10) }),
})

local HELP = {
    { heading = "Find" },
    { "hello", "Message contains hello" },
    { '"hi there"', "Exact phrase" },
    { "*word", "Whole word only" },
    { "?name", "Sender's username or display name starts with name" },
    { "%team", "Sender's team name contains team" },
    { "#whisper", "Sent in that channel: #general, #team or #whisper" },
    { "~50", "Sender was within 50 studs of you" },
    { "john~50", "Sender was within 50 studs of john" },
    { "\\?text", "A backslash makes the rest plain text" },
    { heading = "Combine" },
    { "a AND b", "Both" },
    { "a OR b", "Either" },
    { "NOT a", "Exclude" },
    { "(a OR b) AND c", "Group with brackets" },
    { "a b", "Same as a " .. CONFIG.implicitOperator .. " b" },
    { heading = "Tips" },
    {
        text = "Click an example to try it. Click a message to show only that sender. "
            .. "Scroll to the top of the log to load older messages. "
            .. "Operators must be UPPERCASE; everything else ignores case. "
            .. "Distances use where players stood when the message was sent. "
            .. "Shift+B hides the window.",
    },
}

local HELP_CODE_W = 124

local setHelpVisible -- defined below; example chips call it

for order, item in ipairs(HELP) do
    if item.heading then
        textLabel({
            Text = item.heading:upper(),
            FontFace = FONT.bold,
            TextSize = 11,
            TextColor3 = THEME.faint,
            TextYAlignment = Enum.TextYAlignment.Bottom,
            Size = UDim2.new(1, 0, 0, 26),
            LayoutOrder = order,
            Parent = HelpContent,
        })
    elseif item.text then
        textLabel({
            Text = item.text,
            TextColor3 = THEME.muted,
            TextSize = 12,
            TextWrapped = true,
            TextYAlignment = Enum.TextYAlignment.Top,
            Size = UDim2.new(1, 0, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            LayoutOrder = order,
            Parent = HelpContent,
        })
    else
        local code, description = item[1], item[2]
        local row = create("Frame", {
            BackgroundTransparency = 1,
            Size = UDim2.new(1, 0, 0, 22),
            AutomaticSize = Enum.AutomaticSize.Y,
            LayoutOrder = order,
            Parent = HelpContent,
        })
        local chip = button({
            Text = code,
            FontFace = FONT.mono,
            TextSize = 12,
            AutomaticSize = Enum.AutomaticSize.X,
            Size = UDim2.fromOffset(0, 22),
            Parent = row,
        }, "toggle")
        create("UIPadding", { PaddingLeft = UDim.new(0, 7), PaddingRight = UDim.new(0, 7), Parent = chip })
        textLabel({
            Text = description,
            TextColor3 = THEME.muted,
            TextSize = 12,
            TextWrapped = true,
            TextYAlignment = Enum.TextYAlignment.Top,
            Position = UDim2.fromOffset(HELP_CODE_W, 4),
            Size = UDim2.new(1, -HELP_CODE_W, 0, 0),
            AutomaticSize = Enum.AutomaticSize.Y,
            Parent = row,
        })
        bind(chip.MouseButton1Click, function()
            setHelpVisible(false)
            SearchBox.Text = code
        end)
    end
end

-- Footer -----------------------------------------------------------------------

local Footer = create("Frame", {
    Name = "Footer",
    BackgroundTransparency = 1,
    Position = UDim2.new(0, 0, 1, -FOOTER_H),
    Size = UDim2.new(1, 0, 0, FOOTER_H),
    Parent = Body,
})

hairline({ Size = UDim2.new(1, 0, 0, 1), Parent = Footer })

local function footerGroup(alignment)
    return create("Frame", {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(10, 0),
        Size = UDim2.new(1, -34, 1, 0), -- leaves room for the resize grip
        Parent = Footer,
    }, {
        create("UIListLayout", {
            FillDirection = Enum.FillDirection.Horizontal,
            HorizontalAlignment = alignment,
            VerticalAlignment = Enum.VerticalAlignment.Center,
            SortOrder = Enum.SortOrder.LayoutOrder,
            Padding = UDim.new(0, 6),
        }),
    })
end

local LeftGroup = footerGroup(Enum.HorizontalAlignment.Left)
local RightGroup = footerGroup(Enum.HorizontalAlignment.Right)

local HighlightButton, setHighlightButtonOn = pillButton("Highlight", 1, LeftGroup, "toggle")
local ColorsButton, setColorsButtonOn = pillButton("Colors", 2, LeftGroup, "toggle")
local CopyButton = pillButton("Copy", 1, RightGroup, "ghost", 56)
local ClearButton = pillButton("Clear", 2, RightGroup, "ghost", 56)

for _, pill in ipairs({ HighlightButton, ColorsButton, CopyButton, ClearButton }) do
    padding(10).Parent = pill
end

-- Three dots in the corner, the usual "drag to resize" affordance.
local ResizeGrip = create("TextButton", {
    Name = "ResizeGrip",
    Text = "",
    AutoButtonColor = false,
    BackgroundTransparency = 1,
    AnchorPoint = Vector2.new(1, 1),
    Position = UDim2.fromScale(1, 1),
    Size = UDim2.fromOffset(16, 16),
    ZIndex = 6,
    Parent = Body,
})
for _, offset in ipairs({ Vector2.new(9, 9), Vector2.new(5, 9), Vector2.new(9, 5) }) do
    create("Frame", {
        BackgroundColor3 = THEME.faint,
        BorderSizePixel = 0,
        Position = UDim2.fromOffset(offset.X, offset.Y),
        Size = UDim2.fromOffset(2, 2),
        ZIndex = 6,
        Parent = ResizeGrip,
    })
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

-- History is a sliding window keyed by increasing ids: history[firstId .. nextId-1].
-- Evicting the oldest is O(1), and the id doubles as a stable LayoutOrder, so
-- rows can be created in any order and the list layout still sorts them.
local history = {}
local firstId, nextId = 1, 1
local seenMessageIds = {}

local activeQuery = nil -- compiled predicate, or nil for "no filter"
local queryError = nil
local queryVersion = 0 -- bumped on every new query; cancels a running count

-- The match count is built by a background scan from newest to oldest.
-- countCursor is the oldest id it has reached: entries at or above it have
-- been counted, which tells eviction whether to subtract.
local matchCount = 0
local counting = false
local countCursor = 1

local highlightMode = false
local colorsEnabled = true

-- The render window: `shown` is a contiguous run of the messages eligible for
-- display (matches, or everything in highlight mode), oldest first, at most
-- maxDisplay long. Scrolling to either edge slides it through the history.
local rows = {} -- entry -> { frame, inner, time, label }
local shown = {}
local windowVersion = 0 -- bumped to cancel any fill or page load in progress
local filling = false -- first fill after a query/highlight change is running
local loading = false -- a page of older/newer rows is loading
local detached = false -- the window doesn't reach the newest message
local atOldest = true -- nothing eligible exists before shown[1]

local stickToBottom = true
local unread = 0

-- Each entry caches its match result for the current query version, so a
-- message is tested at most once per query, however many scans look at it.
local function matches(entry)
    if not activeQuery then
        return true
    end
    if entry.matchVersion ~= queryVersion then
        entry.matchVersion = queryVersion
        local ok, result = pcall(activeQuery, entry)
        entry.matched = ok and result == true
    end
    return entry.matched
end

local function isShown(entry)
    return highlightMode or matches(entry)
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

local function richLine(entry)
    local sender = roster[entry.sender]
    local nameColor = if colorsEnabled and entry.teamColor then readable(entry.teamColor) else THEME.text
    local handle = ""
    if sender.displayName ~= sender.name then
        handle = (' <font color="#%s">@%s</font>'):format(THEME.faint:ToHex(), escapeRichText(sender.name))
    end
    local tag = ""
    if entry.channel then
        local tagColor = if entry.channel == "Whisper" then THEME.accent else THEME.muted
        tag = ('<font size="11" color="#%s">%s</font>  '):format(tagColor:ToHex(), escapeRichText(entry.channel:upper()))
    end
    return ('%s<font color="#%s"><b>%s</b></font>%s  %s'):format(
        tag,
        nameColor:ToHex(),
        escapeRichText(sender.displayName),
        handle,
        escapeRichText(entry.text)
    )
end

-- In highlight mode, matches get a tinted background and everything else is
-- dimmed, so the eye goes straight to the matches.
local function rowLook(entry)
    local filtering = highlightMode and activeQuery ~= nil
    local isMatch = matches(entry)
    local textTransparency = if filtering and not isMatch then 0.6 else 0
    local backgroundTransparency = if filtering and isMatch then 0.85 else 1
    return textTransparency, backgroundTransparency
end

local function styleRow(entry, fadeIn)
    local row = rows[entry]
    if not row then
        return
    end
    row.label.Text = richLine(entry)
    local textTransparency, backgroundTransparency = rowLook(entry)
    row.inner.BackgroundTransparency = backgroundTransparency
    if fadeIn then
        row.label.TextTransparency, row.time.TextTransparency = 1, 1
        local info = TweenInfo.new(0.25, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
        TweenService:Create(row.label, info, { TextTransparency = textTransparency }):Play()
        TweenService:Create(row.time, info, { TextTransparency = textTransparency }):Play()
    else
        row.label.TextTransparency, row.time.TextTransparency = textTransparency, textTransparency
    end
end

local TIME_W = 58

local function createRow(entry, fadeIn)
    local frame = create("Frame", {
        Name = "Row",
        BackgroundTransparency = 1,
        Size = UDim2.new(1, -(SCROLLBAR_W + 4), 0, 0), -- keep text out from under the scrollbar
        AutomaticSize = Enum.AutomaticSize.Y,
        LayoutOrder = entry.id,
    })

    -- A button, so clicking a message can filter by its sender.
    local inner = create("TextButton", {
        Name = "Inner",
        Text = "",
        AutoButtonColor = false,
        BackgroundColor3 = THEME.accent,
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        Size = UDim2.new(1, 0, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        Parent = frame,
    }, { corner(6), padding(6, 3) })

    local time = textLabel({
        Name = "Time",
        Position = UDim2.fromOffset(0, 1),
        Size = UDim2.fromOffset(TIME_W, 16),
        Text = os.date("%H:%M:%S", entry.timestamp),
        FontFace = FONT.mono,
        TextSize = 11,
        TextColor3 = THEME.faint,
        TextYAlignment = Enum.TextYAlignment.Top,
        Parent = inner,
    })

    local label = textLabel({
        Name = "Message",
        Position = UDim2.fromOffset(TIME_W, 0),
        Size = UDim2.new(1, -TIME_W, 0, 0),
        AutomaticSize = Enum.AutomaticSize.Y,
        RichText = true, -- safe: every piece of user text goes through escapeRichText
        TextWrapped = true,
        TextYAlignment = Enum.TextYAlignment.Top,
        LineHeight = 1.1,
        Parent = inner,
    })

    -- Plain :Connect: the connection is cleaned up when the row is destroyed.
    inner.MouseButton1Click:Connect(function()
        local senderQuery = "?" .. roster[entry.sender].name
        SearchBox.Text = if SearchBox.Text == senderQuery then "" else senderQuery
    end)

    rows[entry] = { frame = frame, inner = inner, time = time, label = label }
    styleRow(entry, fadeIn)
    frame.Parent = Log
end

local function destroyRow(entry)
    local row = rows[entry]
    if row then
        row.frame:Destroy()
        rows[entry] = nil
    end
end

local function updateStatus()
    if queryError then
        SearchStroke.Enabled = true
        StatusLabel.TextColor3 = THEME.error
        StatusLabel.Text = queryError
        return
    end
    SearchStroke.Enabled = false
    StatusLabel.TextColor3 = THEME.faint
    local total = nextId - firstId
    if activeQuery then
        StatusLabel.Text = ("%s of %s%s"):format(commas(matchCount), commas(total), if counting then "…" else "")
    else
        StatusLabel.Text = plural(total, "message")
    end
end

local function updateOverlays()
    JumpButton.Visible = (unread > 0 or detached) and Log.Visible
    JumpButton.Text = if unread > 0 then plural(unread, "new message") else "Back to latest"

    EmptyLabel.Visible = #shown == 0 and Log.Visible
    if filling then
        EmptyLabel.Text = "Searching…"
    elseif nextId - firstId == 0 then
        EmptyLabel.Text = "No messages yet"
    else
        EmptyLabel.Text = "No matching messages"
    end
end

local function scrollToBottom()
    Log.CanvasPosition = Vector2.new(0, math.max(0, Log.CanvasSize.Y.Offset - Log.AbsoluteWindowSize.Y))
end

--------------------------------------------------------------------------------
-- Keeping the view still
--
-- Adding rows above what you're reading, or removing rows above it, would
-- make the content jump. Before such a change we remember the first visible
-- row and where it sits; after the layout updates we nudge CanvasPosition so
-- that row is back in the same place.
--------------------------------------------------------------------------------

local anchorFrame, anchorOffset, anchorUntil = nil, 0, 0

local function pinView(seconds)
    anchorFrame = nil
    local top = Log.AbsolutePosition.Y
    for _, entry in ipairs(shown) do
        local row = rows[entry]
        if row and row.frame.AbsolutePosition.Y + row.frame.AbsoluteSize.Y > top then
            anchorFrame = row.frame
            anchorOffset = row.frame.AbsolutePosition.Y - top
            break
        end
    end
    anchorUntil = os.clock() + (seconds or math.huge)
end

local function releaseView(afterSeconds)
    anchorUntil = os.clock() + afterSeconds
end

-- Returns true while an anchor is in force, so the caller skips auto-scroll.
local function restoreView()
    if not anchorFrame then
        return false
    end
    if os.clock() > anchorUntil or not anchorFrame.Parent then
        anchorFrame = nil
        return false
    end
    local drift = (anchorFrame.AbsolutePosition.Y - Log.AbsolutePosition.Y) - anchorOffset
    if math.abs(drift) > 0.5 then
        Log.CanvasPosition += Vector2.new(0, drift)
    end
    return true
end

--------------------------------------------------------------------------------
-- The render window
--------------------------------------------------------------------------------

local function resetWindow()
    windowVersion += 1
    for entry in pairs(rows) do
        destroyRow(entry)
    end
    shown = {}
    filling, loading, detached, atOldest = false, false, false, true
    stickToBottom, unread = true, 0
    anchorFrame = nil
end

-- Fill the window with the newest eligible messages, walking backwards in
-- chunks so a rare search over 50k messages never freezes a frame. Rows can be
-- created newest-first because LayoutOrder (the id) decides where they sit.
local function fillWindow()
    resetWindow()
    local version = windowVersion
    filling = true
    updateOverlays()

    task.spawn(function()
        local id, checked = nextId - 1, 0
        while id >= firstId do
            if version ~= windowVersion or not alive then
                return
            end
            local entry = history[id]
            if entry and isShown(entry) then
                if #shown >= CONFIG.maxDisplay then
                    atOldest = false
                    break
                end
                table.insert(shown, 1, entry)
                createRow(entry, false)
            end
            id -= 1
            checked += 1
            if checked % CONFIG.scanChunk == 0 then
                updateOverlays()
                task.wait()
            end
        end
        if version ~= windowVersion then
            return
        end
        filling = false
        updateOverlays()
        scrollToBottom()
    end)
end

-- Add a page of older rows above; drop rows from the bottom past maxDisplay,
-- which detaches the window from the live end.
local function loadOlder()
    if filling or loading or atOldest or #shown == 0 then
        return
    end
    loading = true
    local version = windowVersion
    pinView()

    task.spawn(function()
        local id, added, checked = shown[1].id - 1, 0, 0
        while id >= firstId and added < CONFIG.pageSize do
            if version ~= windowVersion or not alive then
                return
            end
            local entry = history[id]
            if entry and isShown(entry) then
                table.insert(shown, 1, entry)
                createRow(entry, false)
                added += 1
            end
            id -= 1
            checked += 1
            if checked % CONFIG.scanChunk == 0 then
                task.wait()
            end
        end
        if version ~= windowVersion then
            return
        end
        if id < firstId then
            atOldest = true
        end
        while #shown > CONFIG.maxDisplay do
            destroyRow(table.remove(shown))
            detached = true
        end
        loading = false
        releaseView(0.3)
        task.defer(restoreView)
        updateOverlays()
    end)
end

-- Add a page of newer rows below; drop rows from the top past maxDisplay.
-- Reaching the newest message re-attaches the window to live chat.
local function loadNewer()
    if filling or loading or not detached or #shown == 0 then
        return
    end
    loading = true
    local version = windowVersion
    pinView()

    task.spawn(function()
        local id, added, checked = shown[#shown].id + 1, 0, 0
        while id < nextId and added < CONFIG.pageSize do
            if version ~= windowVersion or not alive then
                return
            end
            local entry = history[id]
            if entry and isShown(entry) then
                table.insert(shown, entry)
                createRow(entry, false)
                added += 1
            end
            id += 1
            checked += 1
            if checked % CONFIG.scanChunk == 0 then
                task.wait()
            end
        end
        if version ~= windowVersion then
            return
        end
        if id >= nextId then
            detached = false
        end
        while #shown > CONFIG.maxDisplay do
            destroyRow(table.remove(shown, 1))
            atOldest = false
        end
        loading = false
        releaseView(0.3)
        task.defer(restoreView)
        updateOverlays()
    end)
end

--------------------------------------------------------------------------------
-- Match counting
--------------------------------------------------------------------------------

local function startCount()
    matchCount = 0
    countCursor = nextId
    counting = activeQuery ~= nil
    if not counting then
        return
    end
    local version = queryVersion

    task.spawn(function()
        local id, checked = nextId - 1, 0
        while id >= firstId do
            if version ~= queryVersion or not alive then
                return
            end
            local entry = history[id]
            if entry and matches(entry) then
                matchCount += 1
            end
            countCursor = id
            id -= 1
            checked += 1
            if checked % CONFIG.scanChunk == 0 then
                updateStatus()
                task.wait()
            end
        end
        if version ~= queryVersion then
            return
        end
        counting = false
        updateStatus()
    end)
end

--------------------------------------------------------------------------------
-- Messages
--------------------------------------------------------------------------------

local function evictOldest()
    local entry = history[firstId]
    history[firstId] = nil
    firstId += 1

    if entry.messageId then
        seenMessageIds[entry.messageId] = nil
    end
    if activeQuery and entry.id >= countCursor and matches(entry) then
        matchCount -= 1
    end
    if shown[1] == entry then -- shown is ordered, so the oldest entry can only be at the front
        table.remove(shown, 1)
    end
    destroyRow(entry)
end

local function addMessage(player, text, messageId, channel)
    local team = player.Team
    local entry = {
        id = nextId,
        messageId = messageId,
        sender = register(player),
        text = text,
        textLower = text:lower(),
        team = team and team.Name,
        teamLower = if team then team.Name:lower() else "no team",
        teamColor = team and teamColorOf(team),
        channel = channel,
        channelLower = (channel or "General"):lower(),
        timestamp = os.time(),
        positions = snapshotPositions(),
    }

    history[nextId] = entry
    nextId += 1
    if messageId then
        seenMessageIds[messageId] = true
    end
    if activeQuery and matches(entry) then
        matchCount += 1
    end

    while nextId - firstId > CONFIG.maxHistory do
        evictOldest()
    end

    if isShown(entry) then
        if detached then
            -- You're reading older messages; don't render this until you come back.
            unread += 1
        else
            table.insert(shown, entry)
            createRow(entry, true)
            -- While a page is loading, that load does the trimming when it
            -- finishes; trimming the top here could remove rows it just added.
            if #shown > CONFIG.maxDisplay and not loading then
                if not stickToBottom then
                    pinView(0.3) -- the top row is about to go; keep what you're reading still
                end
                destroyRow(table.remove(shown, 1))
                atOldest = false
            end
            if not stickToBottom then
                unread += 1
            end
        end
    end

    updateOverlays()
    updateStatus()
end

local function clearHistory()
    resetWindow()
    table.clear(history)
    table.clear(seenMessageIds)
    firstId = nextId
    queryVersion += 1 -- stops a running count
    matchCount, counting, countCursor = 0, false, nextId
    updateOverlays()
    updateStatus()
end

local function applyQuery(text)
    if text:find("^%s*$") then
        activeQuery, queryError = nil, nil
    else
        local ok, result = pcall(Query.compile, text, queryContext)
        if not ok then
            -- Keep showing the last valid results; just flag the error.
            queryError = tostring(result)
            updateStatus()
            return
        end
        activeQuery, queryError = result, nil
    end

    queryVersion += 1
    startCount()
    fillWindow()
    updateStatus()
end

--------------------------------------------------------------------------------
-- Actions
--------------------------------------------------------------------------------

local setClipboard = setclipboard or toclipboard or set_clipboard or (Clipboard and Clipboard.set)

-- Temporarily relabel a button; a newer call on the same button wins.
local labelTokens = {}
local function relabel(target, text, seconds, onRevert)
    local token = (labelTokens[target] or 0) + 1
    labelTokens[target] = token
    target.Text = text
    task.delay(seconds, function()
        if alive and labelTokens[target] == token then
            target.Text = target.Name
            if onRevert then
                onRevert()
            end
        end
    end)
end

local function copyMatches()
    if not setClipboard then
        toast("Clipboard isn't supported here", THEME.error)
        return
    end

    local lines = {}
    for id = firstId, nextId - 1 do
        local entry = history[id]
        if matches(entry) then
            local sender = roster[entry.sender]
            local who = if sender.displayName == sender.name
                then sender.name
                else ("%s (@%s)"):format(sender.displayName, sender.name)
            local channel = if entry.channel then "[" .. entry.channel .. "] " else ""
            local team = if entry.team then "[" .. entry.team .. "] " else ""
            table.insert(lines, ("[%s] %s%s%s: %s"):format(os.date("%H:%M:%S", entry.timestamp), channel, team, who, entry.text))
        end
    end

    if #lines == 0 then
        toast("Nothing to copy")
        return
    end
    local ok = pcall(setClipboard, table.concat(lines, "\n"))
    if ok then
        toast("Copied " .. plural(#lines, "message"))
    else
        toast("Copy failed", THEME.error)
    end
end

-- Clear asks for a second click, since it can't be undone.
local clearArmed = false
local function onClear()
    if clearArmed then
        clearArmed = false
        labelTokens[ClearButton] = (labelTokens[ClearButton] or 0) + 1
        ClearButton.Text = ClearButton.Name
        local count = nextId - firstId
        clearHistory()
        toast("Cleared " .. plural(count, "message"))
    elseif nextId - firstId == 0 then
        toast("Nothing to clear")
    else
        clearArmed = true
        relabel(ClearButton, "Sure?", 2.5, function()
            clearArmed = false
        end)
        toast("Click Clear again to delete the log")
    end
end

function setHelpVisible(visible)
    Help.Visible = visible
    Log.Visible = not visible
    setHelpButtonOn(visible)
    updateOverlays()
end

local function screenSize()
    local size = Gui.AbsoluteSize
    if size.X > 0 and size.Y > 0 then
        return size
    end
    return workspace.CurrentCamera.ViewportSize
end

local function framePosition()
    return Vector2.new(Main.Position.X.Offset, Main.Position.Y.Offset)
end

local function clampToScreen(position)
    position = position or framePosition()
    local screen = screenSize()
    local size = Vector2.new(Main.Size.X.Offset, Main.Size.Y.Offset)
    Main.Position = UDim2.fromOffset(
        math.clamp(position.X, 0, math.max(0, screen.X - size.X)),
        math.clamp(position.Y, 0, math.max(0, screen.Y - size.Y))
    )
end

local collapsed = false
local expandedHeight = CONFIG.size.Y

local function setCollapsed(value)
    collapsed = value
    if value then
        expandedHeight = Main.Size.Y.Offset
    end
    Body.Visible = not value
    Main.Size = UDim2.fromOffset(Main.Size.X.Offset, if value then HEADER_H else expandedHeight)
    CollapseButton.Text = if value then "+" else "–"
    clampToScreen()
end

-- Shared drag helper for moving and resizing; works with mouse and touch.
local function trackDrag(handle, onBegin, onMove)
    local activeInput, startPoint

    bind(handle.InputBegan, function(input)
        local kind = input.UserInputType
        if kind == Enum.UserInputType.MouseButton1 or kind == Enum.UserInputType.Touch then
            activeInput, startPoint = input, input.Position
            onBegin()
        end
    end)

    bind(UserInputService.InputChanged, function(input)
        if not activeInput then
            return
        end
        local kind = input.UserInputType
        if kind == Enum.UserInputType.MouseMovement or (kind == Enum.UserInputType.Touch and input == activeInput) then
            local delta = input.Position - startPoint
            onMove(Vector2.new(delta.X, delta.Y))
        end
    end)

    bind(UserInputService.InputEnded, function(input)
        if not activeInput then
            return
        end
        local mouseUp = input.UserInputType == Enum.UserInputType.MouseButton1
            and activeInput.UserInputType == Enum.UserInputType.MouseButton1
        if input == activeInput or mouseUp then
            activeInput = nil
        end
    end)
end

local api = {}

local function destroy()
    if not alive then
        return
    end
    alive = false
    for _, connection in ipairs(connections) do
        connection:Disconnect()
    end
    table.clear(connections)
    setHandCursor(false)
    Gui:Destroy()
    if env.ChatTracker == api then
        env.ChatTracker = nil
    end
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

-- Search, debounced so typing a long query doesn't re-filter on every keystroke.
local searchToken = 0
bind(SearchBox:GetPropertyChangedSignal("Text"), function()
    searchToken += 1
    local token = searchToken
    task.delay(CONFIG.searchDebounce, function()
        if alive and token == searchToken then
            applyQuery(SearchBox.Text)
        end
    end)
end)

-- Scrolling. The canvas is sized from the layout by hand: with AutomaticCanvasSize
-- the canvas can grow a frame late, so "scroll to bottom" would land one message short.
bind(LogLayout:GetPropertyChangedSignal("AbsoluteContentSize"), function()
    Log.CanvasSize = UDim2.fromOffset(0, LogLayout.AbsoluteContentSize.Y)
    if restoreView() then
        return
    end
    if stickToBottom then
        scrollToBottom()
    end
end)

bind(Log:GetPropertyChangedSignal("AbsoluteWindowSize"), function()
    if stickToBottom then
        scrollToBottom()
    end
end)

bind(Log:GetPropertyChangedSignal("CanvasPosition"), function()
    local position = Log.CanvasPosition.Y
    local gap = Log.CanvasSize.Y.Offset - (position + Log.AbsoluteWindowSize.Y)

    -- The bottom of a detached window isn't the live end, so it doesn't count.
    stickToBottom = not detached and gap <= CONFIG.stickThreshold
    if stickToBottom and unread > 0 then
        unread = 0
        updateOverlays()
    end

    if filling or loading then
        return
    end
    local overflowing = Log.CanvasSize.Y.Offset > Log.AbsoluteWindowSize.Y
    if overflowing and position <= CONFIG.loadThreshold and not atOldest then
        loadOlder()
    elseif detached and gap <= CONFIG.loadThreshold then
        loadNewer()
    end
end)

bind(JumpButton.MouseButton1Click, function()
    if detached then
        fillWindow() -- rebuild the window at the newest messages
    else
        stickToBottom, unread = true, 0
        updateOverlays()
        scrollToBottom()
    end
end)

-- Buttons
bind(CloseButton.MouseButton1Click, destroy)

bind(CollapseButton.MouseButton1Click, function()
    setCollapsed(not collapsed)
end)

bind(HelpButton.MouseButton1Click, function()
    setHelpVisible(not Help.Visible)
end)

bind(HighlightButton.MouseButton1Click, function()
    highlightMode = not highlightMode
    setHighlightButtonOn(highlightMode)
    fillWindow()
end)

bind(ColorsButton.MouseButton1Click, function()
    colorsEnabled = not colorsEnabled
    setColorsButtonOn(colorsEnabled)
    for _, entry in ipairs(shown) do
        styleRow(entry, false)
    end
end)

bind(CopyButton.MouseButton1Click, copyMatches)
bind(ClearButton.MouseButton1Click, onClear)

-- Move and resize
local dragOrigin
trackDrag(Header, function()
    dragOrigin = framePosition()
end, function(delta)
    clampToScreen(dragOrigin + delta)
end)

local sizeOrigin
trackDrag(ResizeGrip, function()
    sizeOrigin = Vector2.new(Main.Size.X.Offset, Main.Size.Y.Offset)
end, function(delta)
    local screen, position = screenSize(), framePosition()
    local width = math.clamp(sizeOrigin.X + delta.X, CONFIG.minSize.X, math.max(CONFIG.minSize.X, screen.X - position.X))
    local height = math.clamp(sizeOrigin.Y + delta.Y, CONFIG.minSize.Y, math.max(CONFIG.minSize.Y, screen.Y - position.Y))
    Main.Size = UDim2.fromOffset(width, height)
end)

bind(Gui:GetPropertyChangedSignal("AbsoluteSize"), function()
    clampToScreen()
end)

-- Shift+B (either Shift key)
bind(UserInputService.InputBegan, function(input, gameProcessed)
    if gameProcessed or input.KeyCode ~= CONFIG.toggleKey then
        return
    end
    if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) or UserInputService:IsKeyDown(Enum.KeyCode.RightShift) then
        Gui.Enabled = not Gui.Enabled
    end
end)

-- Roster (lets "john~50" still resolve names after someone leaves)
for _, player in ipairs(Players:GetPlayers()) do
    register(player)
end
bind(Players.PlayerAdded, register)

-- Chat

-- Roblox's built-in channels are RBXGeneral, RBXTeam<BrickColor> and
-- RBXWhisper:<id>_<id>. General gets no tag; game-made channels keep their name.
local function channelLabel(channel)
    if not channel then
        return nil
    end
    local name = channel.Name
    if name == "RBXGeneral" or name == "RBXSystem" then
        return nil
    elseif startsWith(name, "RBXTeam") then
        return "Team"
    elseif startsWith(name, "RBXWhisper") then
        return "Whisper"
    end
    return (name:gsub("^RBX", ""))
end

bind(TextChatService.MessageReceived, function(message)
    local source = message.TextSource
    if not source then
        return -- system messages have no sender
    end
    local messageId = message.MessageId
    if messageId == "" then
        messageId = nil
    end
    if messageId and seenMessageIds[messageId] then
        return
    end
    local player = Players:GetPlayerByUserId(source.UserId)
    if player then
        addMessage(player, unescapeRichText(message.Text), messageId, channelLabel(message.TextChannel))
    end
end)

--------------------------------------------------------------------------------
-- Mount
--------------------------------------------------------------------------------

local function mount()
    if gethui then
        local ok, container = pcall(gethui)
        if ok and container then
            Gui.Parent = container
            return
        end
    end
    if not pcall(function()
        Gui.Parent = CoreGui
    end) then
        Gui.Parent = LocalPlayer:WaitForChild("PlayerGui")
    end
end

mount()
setColorsButtonOn(colorsEnabled)
setHighlightButtonOn(highlightMode)
Main.Position = UDim2.fromOffset(10, math.max(0, screenSize().Y - CONFIG.size.Y - 10))
updateOverlays()
updateStatus()

-- Startup credit, as a standard Roblox notification. SetCore errors if the
-- core scripts haven't registered it yet, so retry for a few seconds and fall
-- back to the in-window toast.
task.spawn(function()
    local StarterGui = game:GetService("StarterGui")
    for _ = 1, 10 do
        local ok = pcall(StarterGui.SetCore, StarterGui, "SendNotification", {
            Title = "Chat Tracker",
            Text = "Made by .void__\nShift+B to show/hide",
            Duration = 5,
        })
        if ok then
            return
        end
        task.wait(0.5)
    end
    if alive then
        toast("Chat Tracker by .void__")
    end
end)

api.destroy = destroy
api.search = function(text)
    SearchBox.Text = text
end
env.ChatTracker = api
