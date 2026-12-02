-- 离线回归：用假 UE4SS 环境驱动 Scripts/main.lua。
-- 不验证游戏内渲染，只验证接管、放行、交还、换图与静态约束。

local checks = 0
local function eq(actual, expected, message)
  checks = checks + 1
  assert(actual == expected, string.format('%s: expected %s, got %s',
    tostring(message), tostring(expected), tostring(actual)))
end

local CLOCK = 0
local READS = 0
local HOOKS = {}
local UNREGISTERED = 0
local FRAME
local LOAD_PRE, LOAD_POST
local nextAddress = 0x1000

os.clock = function() return CLOCK end
function FName(name) return { Name = name } end

local function stub(fields)
  local object = fields or {}
  object.__address = nextAddress
  nextAddress = nextAddress + 8
  function object:IsValid()
    READS = READS + 1
    return self.__alive ~= false
  end
  function object:GetAddress() return self.__address end
  function object:GetFullName() return self.__path or 'Stub' end
  function object:IsVisible() return self.__visible ~= false end
  function object:GetParent() return self.parent end
  function object:SetVisibility(value)
    self.Visibility = value
    self.visibilityCalls = (self.visibilityCalls or 0) + 1
  end
  return object
end

local function param(value)
  return {
    value = value,
    type = function() return 'RemoteUnrealParam' end,
    get = function(self) return self.value end,
    set = function(self, next) self.value = next; return next end,
  }
end

-- UE4SS 反射出来的 UFunction 是带 __call 的 userdata，type() 不是 'function'。
-- 用它模拟，防止 invoke() 再次按 Lua function 过滤而静默失联。
local function callable(fn)
  return setmetatable({}, { __call = function(_, self, ...) return fn(self, ...) end })
end

-- 假世界
local deadTagSeen = 0
local pawn = stub({ dead = false })
local asc = stub({
  HasMatchingGameplayTag = callable(function(_, tag)
    deadTagSeen = deadTagSeen + 1
    return pawn.dead == true and tag ~= nil and tag.TagName ~= nil
      and tag.TagName.Name == 'CharacterState.Dead'
  end),
})
pawn.AbilitySystemComponent = asc
local pc = stub({
  bShowMouseCursor = false,
  GetPawn = callable(function() return pawn end),
})
local hudSettings = stub({
  GetHUDCharacterStateMode = callable(function() return 0 end),
})
local player = stub({
  PlayerController = pc,
  GetSharedSettings = callable(function() return hudSettings end),
})
local gameInstance = stub({ LocalPlayers = { player } })
local engine = stub({ GameInstance = gameInstance })
local deathWidget = stub({ __path = 'W_PlayerDead_C', __visible = false })

local function track(initial) return stub({ bIsEvalDisabled = initial == true }) end
local hideTracks = { track(false), track(false) }
local showTracks = { track(false) }
local function animation(tracks, path)
  -- FMovieSceneBinding 是结构体包装，没有 IsValid/GetAddress。
  local binding = { Tracks = tracks }
  return stub({
    __path = path,
    MovieScene = stub({
      ObjectBindings = { binding },
    }),
  })
end
local hideAnimation = animation(hideTracks, 'hudhide')
local showAnimation = animation(showTracks, 'hudshowencounter')

local playerhud = stub({ RenderOpacity = 0, Visibility = 2 })
local hpBar = stub({ RenderOpacity = 1, Visibility = 0 })
local weapon = stub({ RenderOpacity = 1, Visibility = 0 })
local quickslot = stub({ RenderOpacity = 1, Visibility = 0 })
local hudLayer = stub({ RenderOpacity = 1, Visibility = 0 })
hpBar.parent, weapon.parent, quickslot.parent = playerhud, playerhud, playerhud
playerhud.parent = hudLayer
local layout = stub({
  __path = 'W_FrontEndHUDLayout_C_0',
  hudhide = hideAnimation,
  hudshowencounter = showAnimation,
  playerhud = playerhud,
  WB_PlayerHPBar_82 = hpBar,
  W_WeaponUI = weapon,
  WB_quickslot = quickslot,
  hudMode = -1,
  ApplyCharacterStateVisibility = callable(function(self, mode)
    self.hudMode = mode
    return true
  end),
  GetOwningLocalPlayer = callable(function() return player end),
  showPlaying = false,
  showForward = true,
  revealCalls = 0,
  hideCalls = 0,
  stopCalls = 0,
  WantToShowHPHUD = false,
  ['Is Show'] = false,
  HUDDisappearTime = 3.0,
  HideTimer = { Handle = 42 },
  StopAnimation = callable(function(self)
    self.stopCalls = self.stopCalls + 1
    return true
  end),
  HidePlayerHUD = callable(function(self)
    self.hideCalls = self.hideCalls + 1
    return true
  end),
  IsAnimationPlaying = callable(function(self) return self.showPlaying end),
  IsAnimationPlayingForward = callable(function(self) return self.showForward end),
  PlayAnimation = callable(function(self)
    self.revealCalls = self.revealCalls + 1
    self.playerhud.RenderOpacity = 1
    self.playerhud.Visibility = 0
    return true
  end),
})
local playerhud2 = stub({ RenderOpacity = 1, Visibility = 0 })
local hpBar2 = stub({ RenderOpacity = 1, Visibility = 2 })
local weapon2 = stub({ RenderOpacity = 1, Visibility = 0 })
local quickslot2 = stub({ RenderOpacity = 1, Visibility = 2 })
hpBar2.parent, weapon2.parent, quickslot2.parent = playerhud2, playerhud2, playerhud2
playerhud2.parent = hudLayer
local layout2 = stub({
  __path = 'W_FrontEndHUDLayout_C_1',
  hudhide = hideAnimation,
  hudshowencounter = showAnimation,
  playerhud = playerhud2,
  WB_PlayerHPBar_82 = hpBar2,
  W_WeaponUI = weapon2,
  WB_quickslot = quickslot2,
  hudMode = -1,
  ApplyCharacterStateVisibility = callable(function(self, mode) self.hudMode = mode; return true end),
  GetOwningLocalPlayer = callable(function() return player end),
  showPlaying = false,
  showForward = true,
  revealCalls = 0,
  hideCalls = 0,
  stopCalls = 0,
  WantToShowHPHUD = false,
  ['Is Show'] = false,
  HUDDisappearTime = 3.0,
  HideTimer = { Handle = 43 },
  StopAnimation = callable(function(self) self.stopCalls = self.stopCalls + 1; return true end),
  HidePlayerHUD = callable(function(self) self.hideCalls = self.hideCalls + 1; return true end),
  IsAnimationPlaying = callable(function(self) return self.showPlaying end),
  IsAnimationPlayingForward = callable(function(self) return self.showForward end),
  PlayAnimation = callable(function(self)
    self.revealCalls = self.revealCalls + 1
    self.playerhud.RenderOpacity = 1
    self.playerhud.Visibility = 0
    return true
  end),
})
local activeLayout = layout
local layoutClass = stub({
  __path = 'Default__PBZHUDLayout',
  GetHUDLayout = callable(function(_, _) return activeLayout end),
})

local sequenceManager = stub({
  __path = 'PBZLevelSequenceManager',
  inSequence = false,
  IsInSequence = callable(function(self) return self.inSequence end),
})
local pipeline = stub({
  __path = 'EventPipelineManager',
  CurrentDialogueActor = nil,
  SequenceBlackScreenWidget = nil,
})
local router = stub({
  __path = 'PBZUIActionRouterBase',
  menu = false,
  IsMenuInputModeUI = callable(function(self) return self.menu end),
})
local subsystemLibrary = stub({
  __path = 'SubsystemBlueprintLibrary',
  GetWorldSubsystem = callable(function(_, _, class)
    if class == sequenceManager then return sequenceManager end
    if class == pipeline then return pipeline end
    return nil
  end),
  GetLocalPlayerSubSystemFromPlayerController = callable(function(_, _, class)
    if class == router then return router end
    return nil
  end),
})

local kismet = stub({
  __path = 'KismetSystemLibrary',
  clearCalls = 0,
  K2_ClearTimerHandle = callable(function(self)
    self.clearCalls = self.clearCalls + 1
    return true
  end),
})

local REGISTRY = {
  ['/Script/Engine.Default__KismetSystemLibrary'] = kismet,
  ['/Script/ProjectPBZ.Default__PBZHUDLayout'] = layoutClass,
  ['/Script/Engine.Default__SubsystemBlueprintLibrary'] = subsystemLibrary,
  ['/Script/ProjectPBZ.PBZLevelSequenceManager'] = sequenceManager,
  ['/Script/ProjectPBZ.EventPipelineManager'] = pipeline,
  ['/Script/ProjectPBZ.PBZUIActionRouterBase'] = router,
}

function StaticFindObject(path) return REGISTRY[path] end
function FindFirstOf(name)
  if name == 'GameEngine' or name == 'Engine' then return engine end
  if name == 'W_PlayerDead_C' then return deathWidget end
  return nil
end
function RegisterHook(path, pre, post)
  HOOKS[path] = { pre = pre, post = post }
  return #HOOKS, #HOOKS + 1000
end
local KEY_BINDS = {}
Key = { F1 = 'F1', F12 = 'F12', END = 'END' }
function RegisterKeyBind(key, fn) KEY_BINDS[#KEY_BINDS + 1] = { key = key, fn = fn } end
function UnregisterHook(_, _, _) UNREGISTERED = UNREGISTERED + 1 end
function RegisterLoadMapPreHook(fn) LOAD_PRE = fn end
function RegisterLoadMapPostHook(fn) LOAD_POST = fn end
function LoopInGameThreadAfterFrames(_, fn) FRAME = fn end
function ExecuteInGameThread(fn) fn() end
function LoopAsync(_, _) end

local PLAY = '/Script/UMG.UserWidget:PlayAnimation'
local REVERSE = '/Script/UMG.UserWidget:PlayAnimationReverse'
local OPACITY = '/Script/UMG.Widget:SetRenderOpacity'
local VISIBILITY = '/Script/UMG.Widget:SetVisibility'
local EARLY = '/Script/ProjectPBZ.PBZGameInstance:PreLoadMap'
local DIALOGUE_BEGIN = '/Script/ProjectPBZ.PBZSMStateMachineComponent:BeginDialogue'
local DIALOGUE_END = '/Script/ProjectPBZ.PBZSMStateMachineComponent:EndDialogue'

dofile('PBZHudAlwaysOn/Scripts/main.lua')

local function step(delta)
  CLOCK = CLOCK + (delta or 0.02)
  FRAME()
end

-- 启动时：动画播放钩子 + 早期换图钩子都在。
eq(HOOKS[PLAY] ~= nil, true, 'PlayAnimation hook registered')
eq(HOOKS[REVERSE] ~= nil, true, 'PlayAnimationReverse hook registered')
eq(HOOKS[EARLY] ~= nil, true, 'PreLoadMap hook registered')
local hookCount = 0
for _ in pairs(HOOKS) do hookCount = hookCount + 1 end
eq(HOOKS[DIALOGUE_BEGIN] ~= nil, true, 'dialogue begin hook registered')
eq(HOOKS['/Script/UMG.Widget:SetRenderOpacity'] ~= nil, true, 'narrow opacity guard hook registered')
eq(HOOKS['/Script/UMG.Widget:SetVisibility'], nil, 'no visibility write hook: never fights other HUD mods')
eq(hookCount, 14, 'animation, opacity guard, dialogue and map hooks registered')

-- 接管：淡出轨道关评估，淡入轨道不动。
step()
eq(PBZHudAlwaysOn.state.armed, true, 'armed on first frame')
eq(hideTracks[1].bIsEvalDisabled, true, 'fade-out track disabled')
eq(hideTracks[2].bIsEvalDisabled, true, 'all fade-out tracks disabled')
eq(showTracks[1].bIsEvalDisabled, false, 'fade-in track untouched')
eq(layout.revealCalls, 1, 'hidden HUD revealed with native fade-in on arm')
eq(layout.hudMode, 1, 'armed switches game HUD to AlwaysShow')
eq(playerhud.Visibility, 0, 'hidden playerhud group restored')
eq(layout.WantToShowHPHUD, true, 'native hide request held off')
eq(layout['Is Show'], true, 'native show flag held on')
eq(layout.HUDDisappearTime, 1e9, 'native hide delay pushed away')
eq(kismet.clearCalls >= 1, true, 'pre-existing hide timer cleared')
eq(layout.stopCalls >= 1, true, 'fade-out animation stopped every frame')

-- 透明度兜底只作用于 playerhud 容器层；功能控件即使被写透明也不抢。
local containerValue = param(0)
HOOKS[OPACITY].pre(param(playerhud), containerValue)
eq(containerValue.value, 1, 'container opacity write pulled back to opaque')
local widgetValue = param(0)
HOOKS[OPACITY].pre(param(quickslot), widgetValue)
eq(widgetValue.value, 0, 'functional widget opacity left alone')

-- 其他模组隐藏原生 HUD（PBZMoHUD 的「隐藏原生 HUD」）走 SetVisibility：
-- 本模组既不钩写入入口，也不周期性恢复子控件，隐藏必须留得住。
quickslot.Visibility = 2
weapon.Visibility = 2
step(0.45)
step(0.45)
eq(quickslot.Visibility, 2, 'external hide of potion quickslot survives')
eq(weapon.Visibility, 2, 'external hide of weapon widget survives')
eq(playerhud.Visibility, 0, 'container stays visible so always-on keeps working')
quickslot.Visibility = 0
weapon.Visibility = 0

-- 播放后立刻停掉淡出动画，动画还没有在 tick 里写过控件。
local stopsBefore = layout.stopCalls
HOOKS[PLAY].post(param(layout), param(hideAnimation))
eq(layout.stopCalls, stopsBefore + 1, 'post hook stops hudhide right after play')

-- 正向播放淡入动画：放行并把倒放关掉的轨道还回去。
showTracks[1].bIsEvalDisabled = true
HOOKS[PLAY].pre(param(layout), param(showAnimation), param(0), param(1), param(0), param(1), param(false))
eq(showTracks[1].bIsEvalDisabled, false, 'forward fade-in restored')

-- 倒放淡入动画 / PlayMode=Reverse 是淡出：必须掐轨道。
HOOKS[REVERSE].pre(param(layout), param(showAnimation), param(1), param(false))
eq(showTracks[1].bIsEvalDisabled, true, 'reverse fade-in suppressed')
HOOKS[PLAY].pre(param(layout), param(showAnimation), param(0), param(1), param(1), param(1), param(false))
eq(showTracks[1].bIsEvalDisabled, true, 'reverse PlayMode suppressed')
HOOKS[PLAY].pre(param(layout), param(showAnimation), param(0), param(1), param(0), param(1), param(false))
eq(showTracks[1].bIsEvalDisabled, false, 'forward fade-in restored again')

-- 钩子失联时的方向兜底：查 UUserWidget 的播放方向，不读 SequencePlayer。
showTracks[1].bIsEvalDisabled = false
layout.showPlaying, layout.showForward = true, false
step(0.3)
eq(showTracks[1].bIsEvalDisabled, true, 'widget query detects reverse fade-in')
layout.showForward = true
step(0.3)
eq(showTracks[1].bIsEvalDisabled, false, 'widget query restores forward fade-in')
layout.showPlaying = false

-- 非原生 HUD 不影响。
HOOKS[PLAY].pre(param(stub({})), param(hideAnimation), param(0), param(1), param(0), param(1), param(false))
eq(hideTracks[1].bIsEvalDisabled, true, 'other widgets cannot change our tracks')

-- 过场：立即交还游戏，轨道还原。
sequenceManager.inSequence = true
step(0.35)
eq(PBZHudAlwaysOn.state.armed, false, 'cutscene disarms')
eq(hideTracks[1].bIsEvalDisabled, false, 'cutscene restores fade-out tracks')
eq(layout.WantToShowHPHUD, false, 'cutscene restores original want flag')
eq(layout['Is Show'], false, 'cutscene restores original show flag')
eq(layout.HUDDisappearTime, 3.0, 'cutscene restores original hide delay')
eq(layout.hudMode, 0, 'cutscene restores original game HUD mode')
eq(layout.hideCalls, 1, 'cutscene triggers native HidePlayerHUD')
sequenceManager.inSequence = false
step(0.35)
eq(PBZHudAlwaysOn.state.armed, true, 're-arm after cutscene')
eq(layout.WantToShowHPHUD, true, 're-arm holds native flags again')

-- 对话与菜单：两拍确认后交还。
HOOKS[DIALOGUE_BEGIN].pre()
step(0.35)
step(0.35)
eq(PBZHudAlwaysOn.state.armed, false, 'dialogue disarms')
HOOKS[DIALOGUE_END].pre()
step(0.35)
eq(PBZHudAlwaysOn.state.armed, true, 're-arm after dialogue')

router.menu = true
step(0.35)
step(0.35)
eq(PBZHudAlwaysOn.state.armed, false, 'menu disarms')
router.menu = false
step(0.35)
eq(PBZHudAlwaysOn.state.armed, true, 're-arm after menu')

-- 死亡：死亡菜单控件可见或角色带 CharacterState.Dead 时立即交还。
deathWidget.__visible = true
pawn.dead = true
local hideCallsBeforeDeath = layout.hideCalls
step(0.35)
step(0.35)
eq(deadTagSeen > 0, true, 'death tag queried on ASC')
eq(PBZHudAlwaysOn.state.armed, false, 'death menu disarms')
eq(layout.hudMode, 0, 'death restores original game HUD mode')
eq(layout.hideCalls, hideCallsBeforeDeath + 1, 'death triggers native HidePlayerHUD')
-- 死亡菜单收走的是整层容器；复活后只恢复容器层。
-- 具体功能控件（血条 / 武器 / 药瓶）不归本模组管，交给游戏和其他模组。
hudLayer.Visibility = 2
deathWidget.__visible = false
pawn.dead = false
step(0.35)
eq(PBZHudAlwaysOn.state.armed, true, 're-arm after respawn')
eq(hudLayer.Visibility, 0, 'respawn restores hidden HUD parent layer')
eq(layout.hudMode, 1, 'respawn switches game HUD back to AlwaysShow')

-- 复活可能换掉 HUD 实例：旧引用还 valid 也必须重绑到新布局。
activeLayout = layout2
step(0.6)
eq(PBZHudAlwaysOn.state.layout, layout2, 'rebinds to new HUD layout after respawn')
eq(PBZHudAlwaysOn.state.rebinds, 1, 'layout swap counted once')
eq(hideTracks[1].bIsEvalDisabled, true, 'new layout disables fade-out track')
eq(hpBar2.Visibility, 2, 'new layout leaves externally hidden HP bar alone')
eq(quickslot2.Visibility, 2, 'new layout leaves externally hidden potion quickslot alone')
eq(layout2.hudMode, 1, 'new layout switched to AlwaysShow')

-- 换图冻结：冻结期一帧都不读 UObject。
HOOKS[EARLY].pre()
eq(PBZHudAlwaysOn.state.frozen, true, 'map freeze entered')
LOAD_PRE()
local before = READS
for _ = 1, 8 do FRAME() end
eq(READS, before, 'zero UObject reads during freeze')
LOAD_POST()
step(3.2)
eq(PBZHudAlwaysOn.state.frozen, false, 'map guard released')
eq(PBZHudAlwaysOn.state.armed, true, 're-arm after map load')

-- 总开关：ini 默认开、热键默认 F1；关闭立刻交还游戏，再按一次重新接管。
eq(PBZHudAlwaysOn.config.loaded, true, 'config ini read from next to main.lua')
eq(PBZHudAlwaysOn.config.enabled, true, 'config switch defaults to on')
eq(PBZHudAlwaysOn.config.toggleKey, 'F1', 'config toggle key defaults to F1')
eq(#KEY_BINDS, 1, 'toggle key bound once')
eq(KEY_BINDS[1].key, 'F1', 'F1 is the bound toggle key')

local function iniEnabled()
  local handle = assert(io.open('PBZHudAlwaysOn/Scripts/Settings.ini', 'r'))
  local body = handle:read('*a')
  handle:close()
  return body:match('enabled%s*=%s*([%w]+)')
end
local function iniBody()
  local handle = assert(io.open('PBZHudAlwaysOn/Scripts/Settings.ini', 'r'))
  local body = handle:read('*a')
  handle:close()
  return body
end
local iniBefore = iniBody()
eq(iniEnabled(), 'true', 'Settings.ini starts with enabled=true')

local hideCallsBeforeToggle = layout2.hideCalls
KEY_BINDS[1].fn()
eq(PBZHudAlwaysOn.state.enabled, false, 'key press turns always-on off')
eq(iniEnabled(), 'false', 'key press writes enabled=false back to Settings.ini')
step(0.3)
eq(PBZHudAlwaysOn.state.armed, false, 'disabled state hands the HUD back')
eq(layout2.hudMode, 0, 'disabled state restores the game HUD mode')
eq(layout2.hideCalls, hideCallsBeforeToggle + 1, 'disabled state hides through the game')

KEY_BINDS[1].fn()
eq(PBZHudAlwaysOn.state.enabled, true, 'second press turns it back on')
eq(iniEnabled(), 'true', 'second press writes enabled=true back')
eq(iniBody(), iniBefore, 'write-back keeps comments and layout untouched')
step(0.3)
eq(PBZHudAlwaysOn.state.armed, true, 're-armed after switching back on')
eq(layout2.hudMode, 1, 'switch-on re-applies AlwaysShow')

-- 静态约束：不抢写透明度，不依赖 PBZMoConfig。
local file = assert(io.open('PBZHudAlwaysOn/Scripts/main.lua', 'r'))
local source = file:read('*a')
file:close()
eq(source:find('RenderOpacity%s*=', 1) == nil, true, 'no opacity write-back')
eq(source:find('Visibility%s*=', 1) == nil, true, 'no visibility write-back')
eq(source:find('UMG.Widget:SetVisibility', 1, true) == nil, true, 'no visibility write hook')
eq(source:find('valueParam:set(0)', 1, true) == nil, true, 'never forces Visible on widgets')
eq(source:find('nextPartsAt', 1, true) == nil, true, 'no periodic sub-widget restore')
eq(source:find('WB_quickslot', 1, true) == nil, true, 'never touches potion widget')
eq(source:find('W_WeaponUI', 1, true) == nil, true, 'never touches weapon widget')
eq(source:find('require(', 1, true) == nil, true, 'standalone single file')
eq(source:find('SharedBus', 1, true) == nil, true, 'no shared bus')
eq(source:find('Boot.VERSION', 1, true) == nil, true, 'no framework boot')
eq(source:find('WantToShowHPHUD%s*==', 1) == nil, true, 'no state-machine field read')

-- 卸载：轨道还原，钩子注销。
PBZHudAlwaysOn.shutdown()
eq(hideTracks[1].bIsEvalDisabled, false, 'shutdown restores fade-out tracks')
eq(UNREGISTERED, hookCount, 'all hooks unregistered')

print('assertions: ' .. checks)
