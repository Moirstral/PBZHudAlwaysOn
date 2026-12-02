# PBZHudAlwaysOn

影之刃零独立 UE4SS Lua 模组：游戏原生 HUD 常显。配置只有两项——总开关（默认开）和切换热键（默认 F1）。

## 安装

退出游戏后把整个 `PBZHudAlwaysOn` 目录放进 `ue4ss/Mods/`，保留 `enabled.txt`、`Scripts/main.lua` 和 `Scripts/Settings.ini`。开发目录可运行：

```bash
python PBZHudAlwaysOn/install_to_game.py --mods-dir <Mods目录>            # 预览
python PBZHudAlwaysOn/install_to_game.py --mods-dir <Mods目录> --apply --sync
```

安装器只复制运行时文件与默认配置，不碰游戏自己的存档和设置。`--sync` 更新代码时会保留安装目录里已有的 `Settings.ini`，玩家改过的值不会被重置；想恢复默认就删掉那个文件再装一次。

## 配置

`Scripts/Settings.ini`，与 `main.lua` 同目录，只有两项：

```ini
enabled    = true   ; true = 接管原生 HUD 让它常显；false = 完全交还游戏
toggle_key = F1     ; 切换总开关的按键，UE4SS 键名；none = 不绑定
```

- `enabled = false` 时模组照常加载、钩子照常注册，但不接管 HUD，游戏行为与没装模组一致；随时可以按热键打开。
- `toggle_key` 每次按下切换一次，并把新的 `enabled` 值写回 `Settings.ini`——只改那一行的值，注释、`toggle_key` 和空行都原样保留，重启后保持切换后的状态。`F1` 可能与其他模组冲突（例如 AnalogMovement 占用 F1、F7~F10），可改成 `END`、`F12` 之类；换键要重启。
- 文件缺失、键名拼错或值读不懂时用默认值（开 + F1），日志里会写明，不会因为配置问题静默失效。

本模组只负责 HUD 容器层常显，不干预具体控件，因此可以和 PBZMoHUD 的「隐藏原生 HUD」共存；但不要同时打开 PBZMoHUD 的 `NativeHudAlwaysVisible`，两套常显都会去还原动画轨道，会互相打架。

## 原理

原生 HUD 的自动隐藏是 `W_FrontEndHUDLayout` 的蓝图状态机加两条 UMG 动画：`hudhide` 淡出，`hudshowencounter` 淡入；蓝图隐藏时还会把淡入动画倒着播一遍做淡出。动画每帧由 MovieScene 直接写控件的 `RenderOpacity` 和 `Visibility`，事后写回 1 必然露出一帧，这就是闪烁的来源。

实机验证发现 `bIsEvalDisabled` 会被引擎重写，单靠禁轨道挡不住淡出。因此常显采用三层拦截，都不做「动画写完再改回」的事后补丁：

1. **拆掉隐藏链条**：每帧按住 `WantToShowHPHUD` / `Is Show` / `HUDDisappearTime`，并用 `K2_ClearTimerHandle` 清掉接管前已经挂好的 `HideTimer`。这一步不能放进节流块，否则旧计时器到点照样触发 `HidePlayerHUD`。
2. **动画一播放就停**：钩住 `UUserWidget` 的 `PlayAnimation` / `PlayAnimationReverse` / `PlayAnimationTimeRange` 及对应 `Queue*` 与 `ReverseAnimation` / `SetPlaybackSpeed`，在 post 钩子里立刻 `StopAnimation` 掉淡出方向（`hudhide` 一律停，`hudshowencounter` 仅倒放时停）。UMG 要到下一次 tick 才把轨道写进控件，所以这一帧不会有任何透明度变化。
3. **只对容器层的透明度兜底**：钩住 `UWidget:SetRenderOpacity`，仅当目标是 `playerhud` 容器及其父链、且值被写成小于 1 时拉回 1。**刻意不钩 `SetVisibility`**——那是其他模组隐藏武器、药瓶等具体控件的入口，钩住会把它们的隐藏改回可见。

正放的 `hudshowencounter` 原样放行，保留原生淡入。接管时若 HUD 已经被隐藏且没有淡入在播，会调用游戏自己的 `hudshowencounter` 正放一次，让 HUD 平滑显示。轨道禁评估仍保留作为额外一层，但不再作为唯一手段。

## 交还游戏的时机

以下状态撤销接管并把轨道还原，由游戏自己的逻辑隐藏 HUD：

- 过场动画：`PBZLevelSequenceManager:IsInSequence()` 为 true。
- 对话：`PBZSMStateMachineComponent:BeginDialogue` / `EndDialogue` 之间，兼查 `EventPipelineManager.CurrentDialogueActor` 与黑屏控件。
- 打开界面：`PBZUIActionRouterBase:IsMenuInputModeUI()` 为 true，或玩家控制器显示鼠标光标。
- 死亡：`W_PlayerDead_C` 死亡菜单可见，或角色 AbilitySystemComponent 带 `CharacterState.Dead` 标签；菜单消失、标签清除后自动重新接管。

进入抑制立即生效；离开需连续两拍确认（过场和黑屏除外），避免光标状态抖动导致来回切换。交还时除了还原动画轨道，还会把接管前记录的 `WantToShowHPHUD` / `Is Show` / `HUDDisappearTime` 与游戏 HUD 状态模式原值写回去，并主动调用一次 `HidePlayerHUD`——否则常显期间被按住的隐藏链条仍然失效，地图和铃铛交互时 HUD 不会消失。重新接管时若 HUD 已隐藏，会走原生淡入恢复。

死亡菜单绕过淡出动画收走的是 `playerhud` 所在的整层容器，复活后不一定写回。恢复范围只有 `playerhud` 及其向上 8 层父控件，且只在接管/重绑的那一下恢复一次；**不周期性扫描，也不碰血条、武器、药瓶这类具体功能控件**——它们可能被其他模组的「隐藏原生 HUD」主动设为 Hidden，写回就成了抢显示。

这一条是兼容性的关键：本模组只保证 HUD 容器层常显，容器里各个控件显示还是隐藏，交给游戏和其他模组决定。

复活还可能换掉 HUD 实例。常显期间每 0.5 秒主动问一次 `GetHUDLayout`，地址变化就立刻重绑到新布局，避免一直挂在旧布局上；首次接管和每次重新接管也都强制查询当前布局。

地图切换期间冻结：从 `PreLoadMap` 起不读任何 UObject，`LoadMap` 后经过沉降与观察期才重新绑定，避免换图瞬间的访问违例。

## 日志与排查

状态迁移写入 `UE4SS.log`，前缀 `[PBZHudAlwaysOn]`：

- `loaded; enabled=true, toggle key F1`（ini 没读到时末尾带 `(defaults)`）、`config: F1 toggles always-on`
- `animation hooks installed: 10/10`、`opacity guard hook installed: true`、`dialogue hooks installed: true/true`
- `bound HUD layout; fade-out tracks=N fade-in tracks=M parts=K hud-mode=X`
- `always-visible armed; disabled N fade-out tracks`
- `replayed hudshowencounter to reveal hidden HUD (K widgets restored)`
- `rebound active HUD layout; disabled N fade-out tracks`（复活换实例后出现）
- `enabled by key (saved to Settings.ini): taking over the HUD again` / `disabled by key (saved to Settings.ini): handing the HUD back to the game`；写盘失败时括号里是 `not saved to Settings.ini`
- `handed HUD back to the game (cutscene|dialogue|menu|ui-cursor|dead|disabled|shutdown)`
- `map freeze: ...` / `map guard released`
- `bind pending: <原因>`（每 5 秒最多一条，绑定成功后不再出现）

日志里没有 `bound HUD layout` 时，先看 `bind pending` 的原因：找不到控制器说明还没进关卡；`GetHUDLayout returned nothing` 说明静态函数调用路径失效；`no hudhide / hudshowencounter` 说明拿到的不是 `W_FrontEndHUDLayout_C`。如果 `fade-out tracks=0`，说明本版本游戏的动画绑定结构不同，接管无效；需要先按实际 SDK dump 调整轨道读取路径。

UE4SS 反射出的 UFunction 是带 `__call` 的 userdata，`type()` 不是 `function`。调用反射函数时不能按 Lua function 过滤，否则 `GetHUDLayout` 与子系统查询会静默失败，表现为 Mod 加载了但 HUD 照常自动隐藏。

## 源码与测试

```bash
node PBZHudAlwaysOn/tests/run.js compile
node PBZHudAlwaysOn/tests/run.js
python PBZHudAlwaysOn/install_to_game.py
```

离线用例覆盖钩子注册、淡出禁用 / 淡入放行、过场与对话与界面与死亡交还、外部隐藏功能控件后不被抢回、换图冻结期零 UObject 访问、ini 默认值与热键切换后交还/重新接管、静态无透明度抢写与无框架依赖。离线用例不代替实机验收：真实动画绑定、对话状态机、界面输入模式与热键注册仍需在游戏内确认。

## 许可证

AGPL-3.0，见 `LICENSE`。
