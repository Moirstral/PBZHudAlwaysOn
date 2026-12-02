-- PBZHudAlwaysOn
-- 游戏原生 HUD 常显
-- 过场 / 对话 / 菜单输入态：撤销接管并把轨道还给游戏，由原生逻辑隐藏 HUD。

local MOD = 'PBZHudAlwaysOn'
local function log(message) print('[' .. MOD .. '] ' .. tostring(message)) end

---------------------------------------------------------------------------------------------------
-- 配置：与 main.lua 同目录的 Settings.ini，只有两项。
-- 读不到文件 / 读不懂某个值就用默认值，绝不因为配置问题让模组连日志都不打。

local CONFIG_FILE = 'Settings.ini'
local CONFIG = {
  enabled = true,       -- true = 接管常显；false = 完全交还游戏
  toggleKey = 'F1',     -- UE4SS 键名；none = 不绑定
  loaded = false,       -- 真的读到了文件（日志与测试用）
}

-- 脚本自身所在目录。io.open 的相对路径基准是游戏工作目录（Binaries/Win64），
-- 不能直接写文件名，否则读的是别处。
local function scriptDir()
  if type(debug) ~= 'table' or type(debug.getinfo) ~= 'function' then return '' end
  -- 用闭包包一层：直接 pcall(debug.getinfo, 1, 'S') 在部分 Lua 实现里
  -- level 1 会落到 pcall 这个 C 函数上，取到 '=[C]'。
  local ok, info = pcall(function() return debug.getinfo(1, 'S') end)
  if not ok or type(info) ~= 'table' then return '' end
  local source = tostring(info.source or ''):gsub('^@', '')
  return source:match('^(.*[\\/])') or ''
end

local function readConfig()
  local file = io.open(scriptDir() .. CONFIG_FILE, 'r')
  if not file then
    log('config: ' .. CONFIG_FILE .. ' not found next to main.lua, using defaults')
    return
  end
  CONFIG.loaded = true
  for line in file:lines() do
    line = line:gsub('[;#].*$', '')
    local key, value = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
    if key and value ~= '' then
      key = key:lower():gsub('_', '')
      if key == 'enabled' then
        local lowered = value:lower()
        CONFIG.enabled = not (lowered == 'false' or lowered == '0'
          or lowered == 'off' or lowered == 'no')
      elseif key == 'togglekey' then
        CONFIG.toggleKey = value
      end
    end
  end
  file:close()
end

readConfig()

local SECONDS_PRELOAD = 1.5   -- PreLoadMap 提前冻结
local SECONDS_SETTLE = 1.0    -- PostHook 后等新世界控件落定
local SECONDS_OBSERVE = 1.5   -- 再观察一段才重新读 UObject
local PROBE_INTERVAL = 0.10   -- 抑制状态探测间隔
local GUARD_INTERVAL = 0.25   -- 复查淡出轨道是否被引擎重新启用

---------------------------------------------------------------------------------------------------
-- UE4SS 基础封装：所有跨 native 的读写都包 pcall

local function valid(object)
  if object == nil then return false end
  local ok, result = pcall(function() return object:IsValid() end)
  return ok and result == true
end

local function unwrap(value)
  local ok, kind = pcall(function() return value:type() end)
  if ok and (kind == 'RemoteUnrealParam' or kind == 'LocalUnrealParam') then
    local got, inner = pcall(function() return value:get() end)
    if got then return inner end
  end
  return value
end

local function address(object)
  if not valid(object) then return nil end
  local ok, value = pcall(function() return object:GetAddress() end)
  if ok then return value end
  return nil
end

-- 属性宿主可能是 UObject，也可能是 FMovieSceneBinding 这类结构体包装；
-- 结构体没有 IsValid()，只能靠 pcall 兜底，不能在这里按 UObject 过滤。
local function prop(object, key)
  if object == nil then return nil end
  local ok, value = pcall(function() return object[key] end)
  if ok then return value end
  return nil
end

-- 反射出来的 UFunction 是带 __call 元方法的 userdata，不是 Lua function。
-- 早期版本在这里用 type(fn) == 'function' 过滤，导致 GetHUDLayout / 子系统查询
-- 全部静默返回 nil，Mod 看着加载成功却从未接管过 HUD。
local function invoke(object, name, ...)
  if not valid(object) then return nil end
  local fn = object[name]
  if fn == nil then return nil end
  local ok, result = pcall(fn, object, ...)
  if ok then return result end
  return nil
end

local function findClass(path)
  if type(StaticFindObject) ~= 'function' then return nil end
  local ok, object = pcall(function() return StaticFindObject(path) end)
  if ok and valid(object) then return object end
  return nil
end

local function localController()
  local engine = FindFirstOf('GameEngine') or FindFirstOf('Engine')
  if not valid(engine) then return nil end
  local gameInstance = prop(engine, 'GameInstance')
  if not valid(gameInstance) then return nil end
  local players = prop(gameInstance, 'LocalPlayers')
  if not players or #players < 1 then return nil end
  local player = unwrap(players[1])
  if not valid(player) then return nil end
  local controller = prop(player, 'PlayerController')
  if valid(controller) then return controller end
  return nil
end

---------------------------------------------------------------------------------------------------
-- 会话状态。冻结期间只碰这张纯 Lua 表，绝不触碰 UObject。

local state = {
  alive = true,
  enabled = CONFIG.enabled, -- 总开关；按键运行时切换，不写盘
  armed = false,
  frozen = false,
  hardFreeze = false,
  preUntil = 0,
  guardUntil = 0,
  nextProbeAt = 0,
  nextGuardAt = 0,
  clearVotes = 0,
  lastErrorAt = 0,
  lastBindLogAt = -100,
  lastTick = 0,
  generation = 0,
  pc = nil,
  pcAddress = nil,
  layout = nil,
  layoutAddress = nil,
  hideAnimation = nil,
  showAnimation = nil,
  hideAddress = nil,
  showAddress = nil,
  tracks = {},          -- hide / show 两条动画的轨道及原值
  trackOriginals = {},  -- 原值跨换图保留，交还时才能还回去
  parts = {},           -- 只收 playerhud 及其父链：死亡隐藏的是整层容器
  originals = nil,      -- 接管前的蓝图字段原值，交还时必须还回去
  originalMode = nil,   -- 游戏 HUD 状态模式原值：交还时还原
  pawn = nil,
  pawnAddress = nil,
  asc = nil,
  deadTag = nil,
  nextLayoutAt = 0,     -- 定期核对游戏当前 HUD 布局，死亡/复活换实例时重绑
  rebinds = 0,
  showReverse = false,  -- 淡入动画最近一次是否倒放
  suppressedBy = nil,
  dialogueUntil = 0,
  hookIds = {},
}

local function forgetWorldRefs()
  -- 只丢世界引用。换图时旧 UObject 正在销毁，这里不能读 IsValid / 属性。
  -- 动画轨道属于动画资产，跨图保留，卸载时还要靠它还原。
  state.armed = false
  state.pc = nil
  state.pcAddress = nil
  state.layout = nil
  state.layoutAddress = nil
  state.hideAnimation = nil
  state.showAnimation = nil
  state.hideAddress = nil
  state.showAddress = nil
  state.parts = {}
  state.nextLayoutAt = 0
  state.originals = nil
  state.originalMode = nil
  state.pawn = nil
  state.pawnAddress = nil
  state.asc = nil
  state.deadTag = nil
  state.showReverse = false
  state.suppressedBy = nil
  state.clearVotes = 0
end

local function forgetAll()
  forgetWorldRefs()
  state.tracks = {}
  state.trackOriginals = {}
end

---------------------------------------------------------------------------------------------------
-- 轨道管理

-- TArray 在实机是 userdata，不能用 type() == 'table' 过滤；
-- 全部读写都放在 pcall 里，取不到就当没有轨道。
local function readTracks(animation, which)
  local list = {}
  if not valid(animation) then return list end
  local scene = unwrap(prop(animation, 'MovieScene'))
  if not valid(scene) then return list end
  local bindings = unwrap(prop(scene, 'ObjectBindings'))
  if not bindings then return list end
  pcall(function()
    for i = 1, #bindings do
      local binding = unwrap(bindings[i])
      if binding ~= nil then
        local tracks = unwrap(prop(binding, 'Tracks'))
        if tracks then
          for j = 1, #tracks do
            local track = unwrap(tracks[j])
            if valid(track) then
              local ok, current = pcall(function() return track.bIsEvalDisabled end)
              if ok then
                local index = #list + 1
                local saved = state.trackOriginals[which]
                if not saved then
                  saved = {}
                  state.trackOriginals[which] = saved
                end
                if saved[index] == nil then saved[index] = current == true end
                list[index] = { track = track, original = saved[index] }
              end
            end
          end
        end
      end
    end
  end)
  return list
end

-- off=true 关评估（淡出无效）；off=false 还原游戏原值（允许淡入）。
local function applyTracks(which, off)
  local bucket = state.tracks[which]
  if not bucket then return 0 end
  local changed = 0
  local keep = {}
  for _, entry in ipairs(bucket) do
    if valid(entry.track) then
      keep[#keep + 1] = entry
      local ok, current = pcall(function() return entry.track.bIsEvalDisabled end)
      if ok then
        local target = off and true or entry.original
        if current ~= target then
          if pcall(function() entry.track.bIsEvalDisabled = target end) then
            changed = changed + 1
          end
        end
      end
    end
  end
  state.tracks[which] = keep
  return changed
end

---------------------------------------------------------------------------------------------------
-- 绑定原生 HUD

-- 绑定失败原因低频打印，避免每帧刷日志；正常接管后不再出现。
local function bindFail(reason)
  local now = os.clock()
  if now - state.lastBindLogAt < 5 then return end
  state.lastBindLogAt = now
  log('bind pending: ' .. reason)
end

-- 只恢复「整层容器」：死亡菜单 ResetLayerByTag 收走的是 playerhud 所在的层。
-- 血条 / 武器 / 药瓶这些具体功能控件不在恢复范围内 —— 别的模组（例如
-- PBZMoHUD 的「隐藏原生 HUD」）会主动把它们设成 Hidden，本模组去写回
-- 就变成了抢显示，药瓶和武器因此藏不掉。
local HUD_ANCHOR_KEYS = { 'playerhud' }

local function rebuildParts()
  state.parts = {}
  local seen = {}
  local count = 0
  local function add(widget)
    if not valid(widget) then return end
    local widgetAddress = address(widget)
    if not widgetAddress or seen[widgetAddress] then return end
    seen[widgetAddress] = true
    state.parts[#state.parts + 1] = widget
    count = count + 1
  end
  for _, key in ipairs(HUD_ANCHOR_KEYS) do
    local widget = unwrap(prop(state.layout, key))
    add(widget)
    local parent = widget
    for _ = 1, 8 do
      if not valid(parent) then break end
      parent = unwrap(invoke(parent, 'GetParent'))
      if not valid(parent) then break end
      add(parent)
    end
  end
  return count
end

local function bindLayout(pc, layout)
  local hideAnimation = unwrap(prop(layout, 'hudhide'))
  local showAnimation = unwrap(prop(layout, 'hudshowencounter'))
  if not valid(hideAnimation) or not valid(showAnimation) then
    bindFail('no hudhide / hudshowencounter on HUD layout')
    return false
  end

  state.pc, state.pcAddress = pc, address(pc)
  state.layout, state.layoutAddress = layout, address(layout)
  state.hideAnimation, state.showAnimation = hideAnimation, showAnimation
  state.hideAddress, state.showAddress = address(hideAnimation), address(showAnimation)
  -- 必须在第一次 holdNativeHud 之前记录，交还时才能把隐藏链条还给游戏。
  state.originals = {
    want = unwrap(prop(layout, 'WantToShowHPHUD')),
    isShow = unwrap(prop(layout, 'Is Show')),
    delay = unwrap(prop(layout, 'HUDDisappearTime')),
  }
  state.tracks.hide = readTracks(hideAnimation, 'hide')
  state.tracks.show = readTracks(showAnimation, 'show')
  local partsCount = rebuildParts()
  state.originalMode = nil
  local owner = unwrap(invoke(layout, 'GetOwningLocalPlayer'))
  local settings = unwrap(invoke(owner, 'GetSharedSettings'))
  local mode = unwrap(invoke(settings, 'GetHUDCharacterStateMode'))
  if type(mode) == 'number' then state.originalMode = mode end
  log('bound HUD layout; fade-out tracks=' .. #state.tracks.hide
    .. ' fade-in tracks=' .. #state.tracks.show .. ' parts=' .. partsCount
    .. ' hud-mode=' .. tostring(state.originalMode))
  return true
end

-- force=true 时主动问游戏当前 HUD 布局。死亡 / 复活会换掉 HUD 实例，
-- 只缓存第一次拿到的对象会让常显挂到已经下线的旧布局上。
-- 返回 'rebound' 表示本帧换了实例，调用方要立刻重新接管。
local function refreshLayout(force)
  if state.frozen or os.clock() < state.guardUntil then return false end
  local pc = localController()
  if not valid(pc) then bindFail('no player controller'); return false end
  local pcAddress = address(pc)
  if not force and state.pcAddress == pcAddress and valid(state.layout)
      and address(state.layout) == state.layoutAddress then
    return true
  end

  local layoutClass = findClass('/Script/ProjectPBZ.Default__PBZHUDLayout')
  if not layoutClass then bindFail('no PBZHUDLayout class'); return false end
  local layout = invoke(layoutClass, 'GetHUDLayout', pc)
  if not valid(layout) then bindFail('GetHUDLayout returned nothing'); return false end

  if state.pcAddress == pcAddress and valid(state.layout)
      and address(state.layout) == address(layout) then
    return true
  end
  local rebound = state.layout ~= nil
  if not bindLayout(pc, layout) then return false end
  if rebound then state.rebinds = state.rebinds + 1 end
  return rebound and 'rebound' or true
end

local function visibilityHidden(value)
  local text = unwrap(value)
  if type(text) == 'number' then return text == 1 or text == 2 end
  local ok, name = pcall(tostring, text)
  if not ok or type(name) ~= 'string' then return false end
  return name:find('Hidden', 1, true) ~= nil or name:find('Collapsed', 1, true) ~= nil
end

-- 死亡菜单会绕过淡出动画，把整层容器直接收走，复活后游戏不一定再写回来。
-- 只在接管 / 重绑的那一下恢复一次，且只碰容器层；不周期性扫描，
-- 否则会把别的模组主动隐藏的功能控件（武器、药瓶）抢回可见。
local function restoreHudParts()
  local restored = 0
  for _, widget in ipairs(state.parts) do
    if valid(widget) and visibilityHidden(prop(widget, 'Visibility')) then
      local result = unwrap(invoke(widget, 'SetVisibility', 0))
      if result == nil or result == true or result == 0 then restored = restored + 1 end
    end
  end
  return restored
end

-- 让游戏进入 AlwaysShow：死亡 / 设置界面切换 HUD 模式后，复活时它不会再主动
-- 收起子控件。交还时还原原值，不影响玩家的 HUD 设置。
local function applyHudMode(mode)
  if not valid(state.layout) or mode == nil then return false end
  local result = invoke(state.layout, 'ApplyCharacterStateVisibility', mode)
  return result ~= nil
end

-- 接管前的隐藏状态不会自己恢复。只在确实隐藏且没有淡入在播时，
-- 借游戏自己的 hudshowencounter 平滑显示，不逐帧写控件透明度。
local function revealIfHidden()
  if not valid(state.layout) or not valid(state.showAnimation) then return false end
  local restored = restoreHudParts()
  local anyHidden = restored > 0
  for _, widget in ipairs(state.parts) do
    if valid(widget) then
      local opacity = prop(widget, 'RenderOpacity')
      if type(opacity) == 'number' and opacity < 0.01 then anyHidden = true end
    end
  end
  if not anyHidden then return false end
  local playing = unwrap(invoke(state.layout, 'IsAnimationPlaying', state.showAnimation))
  if playing == true then return false end
  applyTracks('show', false)
  invoke(state.layout, 'PlayAnimation', state.showAnimation, 0, 1, 0, 1, false)
  log('replayed hudshowencounter to reveal hidden HUD (' .. restored .. ' widgets restored)')
  return true
end

local function arm()
  if state.armed then return true end
  if not state.enabled then return false end
  if not refreshLayout(true) then return false end
  local changed = applyTracks('hide', true)
  applyHudMode(1) -- EPBZHUDVisibility.AlwaysShow
  state.armed = true
  state.suppressedBy = nil
  revealIfHidden()
  log('always-visible armed; disabled ' .. changed .. ' fade-out tracks')
  return true
end

local function disarm(reason)
  if not state.armed then return end
  applyTracks('hide', false)
  applyTracks('show', false)
  state.armed = false
  state.suppressedBy = reason

  -- 只还原轨道不够：常显期间每帧按住的三个字段会把游戏自己的隐藏链条
  -- 一起压住，交还后地图 / 铃铛交互仍然不会隐藏 HUD。
  if valid(state.layout) and state.originals then
    local originals = state.originals
    pcall(function() state.layout.WantToShowHPHUD = originals.want end)
    pcall(function() state.layout['Is Show'] = originals.isShow end)
    pcall(function() state.layout.HUDDisappearTime = originals.delay end)
    applyHudMode(state.originalMode or 0)
    if reason ~= 'shutdown' then
      -- 计时器已经被清掉，主动走一次原生隐藏，交还当帧就开始淡出。
      invoke(state.layout, 'HidePlayerHUD')
    end
  end
  log('handed HUD back to the game (' .. tostring(reason) .. ')')
end

---------------------------------------------------------------------------------------------------
-- 抑制状态：过场动画 / 对话 / 菜单输入态

local function worldSubsystem(pc, classPath)
  local library = findClass('/Script/Engine.Default__SubsystemBlueprintLibrary')
  local class = findClass(classPath)
  if not library or not class then return nil end
  local subsystem = invoke(library, 'GetWorldSubsystem', pc, class)
  if valid(subsystem) then return subsystem end
  return nil
end

local function playerSubsystem(pc, classPath)
  local library = findClass('/Script/Engine.Default__SubsystemBlueprintLibrary')
  local class = findClass(classPath)
  if not library or not class then return nil end
  local subsystem = invoke(library, 'GetLocalPlayerSubSystemFromPlayerController', pc, class)
  if valid(subsystem) then return subsystem end
  return nil
end

local function isVisible(widget)
  if not valid(widget) then return false end
  local ok, visible = pcall(function() return widget:IsVisible() end)
  return ok and visible == true
end

-- 死亡菜单动态推到 UI.Layer.Menu，类固定，显示期间必须把 HUD 交还游戏。
-- ASC 标签作为第二条证据，任一命中即交还。
local function deathWidgetVisible()
  if type(FindFirstOf) ~= 'function' then return false end
  local ok, widget = pcall(function() return FindFirstOf('W_PlayerDead_C') end)
  if not ok or not valid(widget) then return false end
  return isVisible(widget)
end

-- 死亡菜单不一定进 UI 输入态，但角色身上一定有 CharacterState.Dead。
-- 用 ASC 标签直接判定，死亡期间交还游戏；复活标签消失后自动重新接管。
local function isDead(pc)
  if type(FName) ~= 'function' then return false end
  local pawn = unwrap(invoke(pc, 'GetPawn')) or unwrap(invoke(pc, 'K2_GetPawn'))
  if not valid(pawn) then return false end
  if address(pawn) ~= state.pawnAddress then
    state.pawn, state.pawnAddress = pawn, address(pawn)
    state.asc, state.deadTag = nil, nil
  end
  if not valid(state.asc) then
    local asc = unwrap(prop(pawn, 'AbilitySystemComponent'))
    if not valid(asc) then
      local class = findClass('/Script/GameplayAbilities.AbilitySystemComponent')
      if class then asc = unwrap(invoke(pawn, 'GetComponentByClass', class)) end
    end
    if valid(asc) then state.asc = asc end
  end
  if not state.deadTag then
    local ok, name = pcall(function() return FName('CharacterState.Dead') end)
    if ok and name then state.deadTag = { TagName = name } end
  end
  if not valid(state.asc) or not state.deadTag then return false end
  return invoke(state.asc, 'HasMatchingGameplayTag', state.deadTag) == true
end

local function suppressionReason()
  local pc = state.pc
  if not valid(pc) then return nil end
  if deathWidgetVisible() then return 'dead' end
  if isDead(pc) then return 'dead' end

  local sequenceManager = worldSubsystem(pc, '/Script/ProjectPBZ.PBZLevelSequenceManager')
  if sequenceManager then
    local ok, inside = pcall(function() return sequenceManager:IsInSequence() end)
    if ok and inside == true then return 'cutscene' end
  end

  if os.clock() < state.dialogueUntil then return 'dialogue' end

  local pipeline = worldSubsystem(pc, '/Script/ProjectPBZ.EventPipelineManager')
  if pipeline then
    if valid(prop(pipeline, 'CurrentDialogueActor')) then return 'dialogue' end
    if isVisible(unwrap(prop(pipeline, 'SequenceBlackScreenWidget'))) then
      return 'sequence-screen'
    end
  end

  local router = playerSubsystem(pc, '/Script/ProjectPBZ.PBZUIActionRouterBase')
  if router then
    local ok, menu = pcall(function() return router:IsMenuInputModeUI() end)
    if ok and menu == true then return 'menu' end
  end

  local okCursor, cursor = pcall(function() return pc.bShowMouseCursor end)
  if okCursor and cursor == true then return 'ui-cursor' end
  return nil
end

---------------------------------------------------------------------------------------------------
-- 动画播放钩子：按播放方向决定是否掐掉淡出轨道

-- PlayAnimation / PlayAnimationTimeRange / Queue* 的第 4 个参数是 PlayMode。
-- UE4SS 给出的枚举可能是数字，也可能是带 Reverse 字样的 userdata。
local function playingReverse(mode)
  local value = unwrap(mode)
  if type(value) == 'number' then return value == 1 end
  local ok, text = pcall(tostring, value)
  if ok and type(text) == 'string' then
    return text:lower():find('reverse', 1, true) ~= nil
  end
  return false
end

local ANIMATION_HOOKS = {
  '/Script/UMG.UserWidget:PlayAnimation',
  '/Script/UMG.UserWidget:PlayAnimationForward',
  '/Script/UMG.UserWidget:PlayAnimationReverse',
  '/Script/UMG.UserWidget:PlayAnimationTimeRange',
  '/Script/UMG.UserWidget:QueuePlayAnimation',
  '/Script/UMG.UserWidget:QueuePlayAnimationForward',
  '/Script/UMG.UserWidget:QueuePlayAnimationReverse',
  '/Script/UMG.UserWidget:QueuePlayAnimationTimeRange',
  '/Script/UMG.UserWidget:ReverseAnimation',
  '/Script/UMG.UserWidget:SetPlaybackSpeed',
}

local function onAnimationPlay(path, selfParam, animationParam, ...)
  if state.frozen or not state.armed then return end
  local owner = unwrap(selfParam)
  if not valid(owner) or address(owner) ~= state.layoutAddress then return end
  local animation = unwrap(animationParam)
  if not valid(animation) then return end
  local animationAddress = address(animation)
  local extra = { ... }

  if animationAddress == state.hideAddress then
    -- hudhide 只做淡出：无论正放倒放都不让它写值。
    applyTracks('hide', true)
    return
  end
  if animationAddress ~= state.showAddress then return end

  local reverse = false
  if path:find('Reverse', 1, true) then
    reverse = true
  elseif path:find('SetPlaybackSpeed', 1, true) then
    local speed = unwrap(extra[1])
    reverse = type(speed) == 'number' and speed < 0
  else
    -- PlayAnimation: 动画 / 起始时间 / 循环次数 / PlayMode；
    -- PlayAnimationTimeRange 多一个结束时间，PlayMode 后移一位。
    local modeIndex = path:find('TimeRange', 1, true) and 4 or 3
    reverse = playingReverse(extra[modeIndex])
  end

  state.showReverse = reverse
  if reverse then
    -- 蓝图把淡入动画倒着播做淡出，这是唯一需要掐的「淡入动画」方向。
    applyTracks('show', true)
  else
    -- 淡入原样放行；此前因倒放关掉的轨道在这里还给游戏。
    applyTracks('show', false)
  end
end

-- 动画刚创建播放器就停掉淡出方向。UMG 是在下一次 tick 才把轨道写进控件，
-- 所以 post 钩子里 StopAnimation 来得及，画面上不会出现透明度被写到 0 的那一帧。
-- 带返回值的 PlayAnimation / QueuePlayAnimation 会把返回值放在第一个参数，
-- 这里不依赖位置，直接在前三个参数里找布局和动画。
local function onAnimationPost(path, a, b, c)
  if state.frozen or not state.armed then return end
  local owner, animation
  for _, candidate in ipairs({ a, b, c }) do
    local object = unwrap(candidate)
    if valid(object) then
      local objectAddress = address(object)
      if objectAddress == state.layoutAddress then owner = object end
      if objectAddress == state.hideAddress or objectAddress == state.showAddress then
        animation = object
      end
    end
  end
  if not owner or not animation then return end
  if address(animation) == state.hideAddress or state.showReverse then
    invoke(owner, 'StopAnimation', animation)
  end
end

local function installAnimationHooks()
  if type(RegisterHook) ~= 'function' then return end
  local installed = 0
  for _, path in ipairs(ANIMATION_HOOKS) do
    local ok, preId, postId = pcall(function()
      return RegisterHook(path,
        function(selfParam, animationParam, ...)
          return onAnimationPlay(path, selfParam, animationParam, ...)
        end,
        function(a, b, c)
          return onAnimationPost(path, a, b, c)
        end)
    end)
    if ok then
      state.hookIds[#state.hookIds + 1] = { path, preId, postId }
      installed = installed + 1
    end
  end
  log('animation hooks installed: ' .. installed .. '/' .. #ANIMATION_HOOKS)
end

---------------------------------------------------------------------------------------------------
-- 只保留一个极窄的兜底：RenderOpacity 写入。
-- 淡出动画走轨道、不经过这里；但蓝图若直接用 SetRenderOpacity 把 HUD 容器写透，
-- 会绕开动画层防护。只在 armed 且目标是 playerhud 容器层时把值拉回 1。
-- 刻意不钩 SetVisibility：那是外部模组（PBZMoHUD「隐藏原生 HUD」）隐藏
-- 武器 / 药瓶的入口，钩了就会把它们一直拉回可见。

local function isHudContainer(value)
  local object = unwrap(value)
  if not valid(object) then return false end
  for _, widget in ipairs(state.parts) do
    if widget == object then return true end
  end
  return false
end

local function onSetRenderOpacity(selfParam, valueParam)
  if state.frozen or not state.armed or not isHudContainer(selfParam) then return end
  local value = unwrap(valueParam)
  if type(value) == 'number' and value < 1 then
    pcall(function() valueParam:set(1) end)
  end
end

local function installPropertyHooks()
  if type(RegisterHook) ~= 'function' then return end
  local path = '/Script/UMG.Widget:SetRenderOpacity'
  local ok, preId, postId = pcall(function() return RegisterHook(path, onSetRenderOpacity) end)
  if ok then state.hookIds[#state.hookIds + 1] = { path, preId, postId } end
  log('opacity guard hook installed: ' .. tostring(ok))
end

---------------------------------------------------------------------------------------------------
-- 每帧按住原生自动隐藏链条。轨道禁用在实机上会被引擎重写，不能作为唯一手段。
-- 这四步必须每帧跑：接管前挂好的 HideTimer 到点仍会跑 HidePlayerHUD。

local function holdNativeHud()
  if not state.armed or not valid(state.layout) then return end
  pcall(function() state.layout.WantToShowHPHUD = true end)
  pcall(function() state.layout['Is Show'] = true end)
  pcall(function() state.layout.HUDDisappearTime = 1e9 end)

  local library = findClass('/Script/Engine.Default__KismetSystemLibrary')
  local handle = unwrap(prop(state.layout, 'HideTimer'))
  if handle ~= nil then
    invoke(library, 'K2_ClearTimerHandle', state.layout, handle)
  end

  -- IsAnimationPlaying 在实机上不可靠，淡出动画无条件停；停一个没在播的是空操作。
  if valid(state.hideAnimation) then
    invoke(state.layout, 'StopAnimation', state.hideAnimation)
  end
  if state.showReverse and valid(state.showAnimation) then
    invoke(state.layout, 'StopAnimation', state.showAnimation)
    state.showReverse = false
  end
end

---------------------------------------------------------------------------------------------------
-- 换图保护

local function enterFreeze(source, hard)
  local now = os.clock()
  if hard then
    state.hardFreeze = true
    if not state.frozen then state.guardUntil = now + SECONDS_PRELOAD + SECONDS_SETTLE + SECONDS_OBSERVE end
  elseif not state.frozen then
    state.preUntil = now + SECONDS_PRELOAD
  end
  if not state.frozen then
    state.frozen = true
    forgetWorldRefs()
    log('map freeze: ' .. source)
  end
end

local function releaseFreeze()
  if not state.hardFreeze then return end
  state.guardUntil = os.clock() + SECONDS_SETTLE + SECONDS_OBSERVE
end

local function installDialogueHooks()
  if type(RegisterHook) ~= 'function' then return end
  -- 对话状态机是 native UFUNCTION；Begin/End 之间交还 HUD。
  -- End 丢失时 30 秒兜底过期，不会永久停在交还态。
  local begin = '/Script/ProjectPBZ.PBZSMStateMachineComponent:BeginDialogue'
  local finish = '/Script/ProjectPBZ.PBZSMStateMachineComponent:EndDialogue'
  local okBegin, preBegin, postBegin = pcall(function()
    return RegisterHook(begin, function() state.dialogueUntil = os.clock() + 30 end)
  end)
  if okBegin then
    state.hookIds[#state.hookIds + 1] = { begin, preBegin, postBegin }
  end
  local okEnd, preEnd, postEnd = pcall(function()
    return RegisterHook(finish, function() state.dialogueUntil = 0 end)
  end)
  if okEnd then
    state.hookIds[#state.hookIds + 1] = { finish, preEnd, postEnd }
  end
  log('dialogue hooks installed: ' .. tostring(okBegin) .. '/' .. tostring(okEnd))
end

local function installMapHooks()
  local early = '/Script/ProjectPBZ.PBZGameInstance:PreLoadMap'
  if type(RegisterHook) == 'function' and type(UnregisterHook) == 'function' then
    local ok, preId, postId = pcall(function()
      return RegisterHook(early, function() enterFreeze('PreLoadMap', false) end)
    end)
    if ok then
      state.hookIds[#state.hookIds + 1] = { early, preId, postId }
    else
      log('early map hook unavailable')
    end
  end
  if type(RegisterLoadMapPreHook) == 'function' then
    local ok, err = pcall(function()
      RegisterLoadMapPreHook(function() enterFreeze('LoadMap', true) end)
    end)
    if not ok then log('LoadMap pre hook failed: ' .. tostring(err)) end
  end
  if type(RegisterLoadMapPostHook) == 'function' then
    local ok, err = pcall(function() RegisterLoadMapPostHook(releaseFreeze) end)
    if not ok then log('LoadMap post hook failed: ' .. tostring(err)) end
  end
end

---------------------------------------------------------------------------------------------------
-- 方向兜底：播放钩子是主路径；万一某条播放路径绕过了 UFUNCTION，
-- 用淡入动画的播放位置判断方向（倒着走 = 淡出），仍然只动轨道不写透明度。

local function guardFadeDirection()
  if not valid(state.layout) or not valid(state.showAnimation) then return end
  -- GetAnimationCurrentTime / IsAnimationPlaying 都是 UUserWidget 的 UFUNCTION；
  -- 之前的采样兜底误把 ActiveSequencePlayers 里的 SequencePlayer 当宿主，读不到。
  -- IsAnimationPlayingForward 直接给出方向，不必再比较播放位置。
  local playing = unwrap(invoke(state.layout, 'IsAnimationPlaying', state.showAnimation))
  if playing ~= true then
    applyTracks('show', false)
    return
  end
  local forward = unwrap(invoke(state.layout, 'IsAnimationPlayingForward', state.showAnimation))
  applyTracks('show', forward == false)
end

---------------------------------------------------------------------------------------------------
-- 总开关与热键：ini 里的 enabled 决定启动状态，toggle_key 每次按下切换，
-- 只改运行状态不写盘，重启后回到 ini 的值。

-- 写回只改 enabled 那一行的值：注释、toggle_key、空行与行尾注释原样保留。
-- 文件被删掉时按当前内存状态补一份最小配置。
local function saveEnabled()
  local path = scriptDir() .. CONFIG_FILE
  local value = state.enabled and 'true' or 'false'
  local out = {}
  local replaced = false
  local file = io.open(path, 'r')
  if file then
    for line in file:lines() do
      local prefix, key, assign, raw, rest = line:match('^(%s*)([%w_]+)(%s*=%s*)([^;#]*)(.*)$')
      if key and not replaced and key:lower():gsub('_', '') == 'enabled' then
        local spaces = raw:match('([ \t]*)$') or ''
        out[#out + 1] = prefix .. key .. assign .. value .. spaces .. rest
        replaced = true
      else
        out[#out + 1] = line
      end
    end
    file:close()
  end
  if not replaced then
    out[#out + 1] = 'enabled    = ' .. value
  end
  local write = io.open(path, 'w')
  if not write then
    log('config: cannot write ' .. CONFIG_FILE)
    return false
  end
  write:write(table.concat(out, '\n') .. '\n')
  write:close()
  CONFIG.loaded = true
  return true
end

local function toggleEnabled()
  state.enabled = not state.enabled
  CONFIG.enabled = state.enabled
  state.clearVotes = 0
  local where = saveEnabled() and ('saved to ' .. CONFIG_FILE)
    or ('not saved to ' .. CONFIG_FILE)
  if state.enabled then
    log('enabled by key (' .. where .. '): taking over the HUD again')
  else
    log('disabled by key (' .. where .. '): handing the HUD back to the game')
    disarm('disabled')
  end
end

local function bindToggleKey()
  local name = tostring(CONFIG.toggleKey or ''):upper():match('^%s*(.-)%s*$') or ''
  if name == '' or name == 'NONE' then
    log('config: toggle key unbound')
    return
  end
  if type(RegisterKeyBind) ~= 'function' or type(Key) ~= 'table' or Key[name] == nil then
    log('config: toggle key ' .. name .. ' not bound (unknown key name or no key API)')
    return
  end
  local ok = pcall(function()
    RegisterKeyBind(Key[name], function()
      if type(ExecuteInGameThread) == 'function' then
        ExecuteInGameThread(function() pcall(toggleEnabled) end)
      else
        pcall(toggleEnabled)
      end
    end)
  end)
  if ok then
    log('config: ' .. name .. ' toggles always-on')
  else
    log('config: could not bind toggle key ' .. name)
  end
end

---------------------------------------------------------------------------------------------------
-- 帧循环：只做状态记账与低频复查，不写透明度

local function frame(now)
  if state.frozen then
    local done
    if state.hardFreeze then
      done = now >= state.guardUntil
    else
      done = now >= state.preUntil
    end
    if done then
      state.frozen = false
      state.hardFreeze = false
      log('map guard released')
    end
    return
  end
  if now < state.guardUntil then return end

  -- 关闭态只负责把 HUD 交还一次，之后不再读任何 UObject；按键打开后从这里恢复。
  if not state.enabled then
    disarm('disabled')
    return
  end

  if now >= state.nextProbeAt then
    state.nextProbeAt = now + PROBE_INTERVAL
    local ok, reason = pcall(suppressionReason)
    if ok and reason then
      -- 进入抑制要快；离开要多看一拍，避免光标状态抖动来回切。
      state.clearVotes = state.clearVotes + 1
      if state.clearVotes >= 2 or reason == 'cutscene' or reason == 'sequence-screen' then
        disarm(reason)
      end
    else
      state.clearVotes = 0
      arm()
    end
  end

  if state.armed then
    holdNativeHud()
    if now >= state.nextLayoutAt then
      state.nextLayoutAt = now + 0.5
      local result = refreshLayout(true)
      if result == 'rebound' then
        local changed = applyTracks('hide', true)
        applyHudMode(1)
        if restoreHudParts() > 0 then revealIfHidden() end
        log('rebound active HUD layout; disabled ' .. changed .. ' fade-out tracks')
      end
    end
  end

  if state.armed and now >= state.nextGuardAt then
    state.nextGuardAt = now + GUARD_INTERVAL
    -- 引擎重播动画时可能把 bIsEvalDisabled 复位，低频补齐。
    applyTracks('hide', true)
    guardFadeDirection()
  end
end

local function tick()
  if not state.alive then return true end
  state.lastTick = os.time()
  local now = os.clock()
  local ok, err = pcall(function() frame(now) end)
  if not ok and now - state.lastErrorAt > 5 then
    state.lastErrorAt = now
    log('frame error: ' .. tostring(err))
  end
  return false
end

local function startLoop(recover)
  if not state.alive or (recover == nil and state.generation > 0) then return end
  state.generation = state.generation + 1
  local generation = state.generation
  local function wrapped()
    if generation ~= state.generation then return true end
    return tick()
  end
  if LoopInGameThreadAfterFrames then
    LoopInGameThreadAfterFrames(1, wrapped)
  elseif LoopInGameThreadWithDelay then
    LoopInGameThreadWithDelay(16, wrapped)
  else
    log('game-thread frame loop unavailable')
    return
  end
end

local function shutdown()
  if not state.alive then return end
  disarm('shutdown')
  state.alive = false
  state.generation = state.generation + 1
  if type(UnregisterHook) == 'function' then
    for _, entry in ipairs(state.hookIds) do
      pcall(function() UnregisterHook(entry[1], entry[2], entry[3]) end)
    end
  end
  state.hookIds = {}
  forgetAll()
end

if ExecuteInGameThread then ExecuteInGameThread(startLoop) else startLoop() end
if LoopAsync and ExecuteInGameThread then
  LoopAsync(900, function()
    if not state.alive then return true end
    -- 帧循环若停摆只补一次，避免每 0.9 秒堆一条循环。
    if not state.recovered and os.time() - state.lastTick > 3 then
      state.recovered = true
      ExecuteInGameThread(function()
        if state.alive then log('frame loop recovered'); startLoop(true) end
      end)
    end
    return false
  end)
end

installAnimationHooks()
installPropertyHooks()
installDialogueHooks()
installMapHooks()
bindToggleKey()
PBZHudAlwaysOn = {
  shutdown = shutdown,
  state = state,
  config = CONFIG,
  toggle = toggleEnabled,
}
log('loaded; enabled=' .. tostring(state.enabled)
  .. ', toggle key ' .. tostring(CONFIG.toggleKey)
  .. (CONFIG.loaded and '' or ' (defaults)'))
