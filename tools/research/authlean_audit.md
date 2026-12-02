# authlean 原版演出入口与引擎调用静态审计（生成文件，勿手改）

由 `tools/research/authlean_audit.py` 扫描安装版 `Content/Scripts` 生成（`--check` 防漂移）。

## 1. 统计摘要

- 全局 Lua 函数总数：**4300**
- 原生引擎调用总数：**261**（未分类：0）
  - `pure_visual`：71（权威跳过安全）
  - `query_debug`：74（只读查询/调试）
  - `input_or_time`：8（输入封锁/时间倍率/配置，需保留或按机制接管）
  - `gameplay`：90（玩法级引擎副作用，**禁止跳过**）
  - `wait_notify`：18（事件等待/通知注册）
- `*Presentation` 函数合计：**899**
  - `PureVisual`：**233**（可替换为 `wait(n)` 或空操作）
  - `WaitEvent`：**3**（无状态写但含同步 `waitUntil`/输入等待）
  - `StateOrEngine`：**663**（含状态写或玩法级引擎调用，**禁止跳过**）
- 全部常见演出入口（含 `RoomEntrance*`/`BossIntro`/`SetupFlashback*`/`DisplayInfo*`/`FullScreenFade*` 等）合计：**949**
  - `PureVisual`：**236**，`WaitEvent`：**5**，`StateOrEngine`：**708**

## 2. 引擎调用清单表

| 引擎调用 | 类别 | 权威可跳过 | 引用次数 | 文件数 | 说明 |
| --- | --- | --- | ---: | ---: | --- |
| `PlaySound` | `pure_visual` | 是 | 1682 | 85 | Audio playback |
| `SetAnimation` | `pure_visual` | 是 | 1548 | 104 | Play animation on thing |
| `SetAlpha` | `pure_visual` | 是 | 1447 | 88 | Opacity / fade |
| `CreateAnimation` | `pure_visual` | 是 | 867 | 86 | Spawn visual VFX animation |
| `ModifyTextBox` | `pure_visual` | 是 | 528 | 62 | Modify UI text box |
| `Destroy` | `gameplay` | **否** | 478 | 78 | Destroy engine entity/obstacle/unit |
| `SpawnObstacle` | `gameplay` | **否** | 360 | 54 | Spawn obstacle or VFX anchor |
| `AngleTowardTarget` | `gameplay` | **否** | 306 | 42 | Turn unit facing toward target |
| `RemoveInputBlock` | `input_or_time` | **否** | 284 | 70 | Unblock player input |
| `StopAnimation` | `pure_visual` | 是 | 284 | 49 | Stop animation |
| `SetThingProperty` | `gameplay` | **否** | 283 | 38 | Modify thing property (ElapsedTimeMultiplier/Graphic/etc.) |
| `AddInputBlock` | `input_or_time` | **否** | 272 | 69 | Block player input |
| `PanCamera` | `pure_visual` | 是 | 245 | 29 | Camera pan |
| `CreateTextBox` | `pure_visual` | 是 | 228 | 53 | Create UI text box |
| `Teleport` | `gameplay` | **否** | 221 | 47 | Move unit/object position immediately |
| `GetIdsByType` | `query_debug` | 是 | 219 | 41 | Query object ids by type |
| `UseableOff` | `gameplay` | **否** | 210 | 55 | Disable interaction on object |
| `SetUnitProperty` | `gameplay` | **否** | 197 | 25 | Modify unit gameplay property |
| `SetScale` | `gameplay` | **否** | 192 | 50 | Modify entity scale (may affect hitbox) |
| `AdjustColorGrading` | `pure_visual` | 是 | 191 | 25 | Fullscreen color grading |
| `SetSoundCueValue` | `pure_visual` | 是 | 175 | 19 | Set sound cue parameter |
| `Move` | `gameplay` | **否** | 173 | 40 | Move unit/obstacle continuously |
| `SetColor` | `pure_visual` | 是 | 171 | 42 | Tint color |
| `DebugAssert` | `query_debug` | 是 | 164 | 42 | Debug assertion |
| `AdjustFullscreenBloom` | `pure_visual` | 是 | 163 | 19 | Fullscreen bloom |
| `FocusCamera` | `pure_visual` | 是 | 150 | 29 | Camera zoom focus |
| `CreateProjectileFromUnit` | `gameplay` | **否** | 147 | 14 | Spawn projectile from unit |
| `SetWeaponProperty` | `gameplay` | **否** | 146 | 20 | Modify weapon gameplay property |
| `ShakeScreen` | `pure_visual` | 是 | 138 | 21 | Screen camera shake |
| `Attach` | `gameplay` | **否** | 132 | 36 | Attach entity to parent |
| `GetIds` | `query_debug` | 是 | 126 | 25 | Query object ids by group |
| `StopSound` | `pure_visual` | 是 | 123 | 31 | Stop audio playback |
| `DebugPrint` | `query_debug` | 是 | 121 | 35 | Debug log print |
| `Flash` | `pure_visual` | 是 | 119 | 37 | Hit-flash visual |
| `Stop` | `gameplay` | **否** | 118 | 23 | Stop unit/obstacle motion |
| `LockCamera` | `pure_visual` | 是 | 115 | 25 | Camera lock |
| `UseableOn` | `gameplay` | **否** | 113 | 41 | Enable interaction on object |
| `ClearEffect` | `gameplay` | **否** | 111 | 22 | Clear status effect |
| `SetConfigOption` | `input_or_time` | **否** | 109 | 29 | Write engine config option (may persist or block timer) |
| `AdjustRadialBlurStrength` | `pure_visual` | 是 | 97 | 19 | Fullscreen radial blur strength |
| `GetDistance` | `query_debug` | 是 | 97 | 25 | Query distance between ids |
| `ApplyEffect` | `gameplay` | **否** | 96 | 17 | Apply status effect |
| `ExpireProjectiles` | `gameplay` | **否** | 93 | 23 | Destroy/expire active projectiles |
| `AddToGroup` | `gameplay` | **否** | 91 | 27 | Add entity to named group |
| `TeleportCursor` | `pure_visual` | 是 | 89 | 33 | Move UI gamepad cursor |
| `GetClosest` | `query_debug` | 是 | 88 | 26 | Query closest object id |
| `AdjustRadialBlurDistance` | `pure_visual` | 是 | 85 | 19 | Fullscreen radial blur distance |
| `GetAngle` | `query_debug` | 是 | 85 | 16 | Query unit angle |
| `SetInteractProperty` | `gameplay` | **否** | 85 | 32 | Modify interaction property |
| `SetAnimationFrameTarget` | `pure_visual` | 是 | 84 | 14 | Jump animation frame |
| `SetGoalAngle` | `gameplay` | **否** | 81 | 23 | Set unit turn goal angle |
| `AdjustZLocation` | `pure_visual` | 是 | 75 | 19 | Visual Z height offset |
| `GetConfigOptionValue` | `query_debug` | 是 | 75 | 25 | Read engine config option |
| `Shake` | `pure_visual` | 是 | 74 | 23 | Sprite visual shake |
| `GetAngleBetween` | `query_debug` | 是 | 72 | 24 | Query angle between two ids |
| `RemoveFromGroup` | `gameplay` | **否** | 70 | 19 | Remove entity from named group |
| `FadeIn` | `pure_visual` | 是 | 62 | 18 | Screen fade in |
| `AttachLua` | `gameplay` | **否** | 61 | 35 | Bind Lua table to engine object |
| `RunWeaponMethod` | `gameplay` | **否** | 61 | 13 | Invoke weapon method |
| `AdjustZoom` | `pure_visual` | 是 | 56 | 16 | Camera zoom |
| `GetClosestUnitOfType` | `query_debug` | 是 | 55 | 21 | Query closest unit of type |
| `NotifyWithinDistance` | `wait_notify` | **否** | 55 | 11 | Notify when units enter distance |
| `GetWeaponDataValue` | `query_debug` | 是 | 54 | 11 | Query weapon data property |
| `Activate` | `gameplay` | **否** | 53 | 21 | Activate dormant entity |
| `SpawnUnit` | `gameplay` | **否** | 52 | 18 | Spawn gameplay unit |
| `ApplyUpwardForce` | `gameplay` | **否** | 49 | 17 | Apply vertical impulse |
| `ApplyForce` | `gameplay` | **否** | 48 | 15 | Apply physics impulse |
| `SetVolume` | `pure_visual` | 是 | 48 | 13 | Adjust audio volume |
| `Halt` | `gameplay` | **否** | 47 | 19 | Halt unit velocity |
| `DestroyTextBox` | `pure_visual` | 是 | 46 | 28 | Destroy UI text box |
| `SetAudioEffectState` | `pure_visual` | 是 | 45 | 12 | Set audio DSP effect |
| `GetBaseDataValue` | `query_debug` | 是 | 43 | 10 | Query base data property |
| `SetCameraClamp` | `pure_visual` | 是 | 43 | 12 | Camera bounds clamp |
| `DrawScreenRelative` | `pure_visual` | 是 | 42 | 11 | Draw thing in screen space |
| `GetClosestIds` | `query_debug` | 是 | 41 | 13 | Query closest object ids |
| `ClearCameraClamp` | `pure_visual` | 是 | 38 | 13 | Clear camera bounds |
| `GetZLocation` | `query_debug` | 是 | 38 | 13 | Query unit Z height |
| `LoadPackages` | `pure_visual` | 是 | 35 | 17 | Load texture/asset packages |
| `FadeOut` | `pure_visual` | 是 | 32 | 15 | Screen fade out |
| `SetAngle` | `gameplay` | **否** | 32 | 13 | Set unit/projectile facing angle |
| `IsAlive` | `query_debug` | 是 | 30 | 12 | Check unit alive |
| `SetHSV` | `pure_visual` | 是 | 30 | 12 | HSV color adjustment |
| `SetScaleX` | `gameplay` | **否** | 30 | 16 | Modify entity X scale |
| `GetLocation` | `query_debug` | 是 | 29 | 8 | Query unit world position |
| `IgnoreGravity` | `gameplay` | **否** | 29 | 8 | Disable physics gravity on unit |
| `GetThingDataValue` | `query_debug` | 是 | 28 | 11 | Query thing data property |
| `CreateGroup` | `gameplay` | **否** | 27 | 5 | Create named entity group |
| `SetObstacleProperty` | `gameplay` | **否** | 27 | 9 | Modify obstacle property |
| `GetUnitDataValue` | `query_debug` | 是 | 25 | 12 | Query unit data property |
| `CanAttack` | `query_debug` | 是 | 24 | 1 | Check unit can attack |
| `SwapAnimation` | `pure_visual` | 是 | 24 | 8 | Swap animation |
| `FireWeaponFromUnit` | `gameplay` | **否** | 22 | 8 | Fire weapon from unit |
| `IsWithinDistance` | `query_debug` | 是 | 22 | 7 | Check distance threshold |
| `IsLocationBlocked` | `query_debug` | 是 | 21 | 8 | Check navigation blocked |
| `CancelWeaponFireRequests` | `gameplay` | **否** | 20 | 7 | Cancel queued weapon fire |
| `EndRamWeapons` | `gameplay` | **否** | 20 | 12 | Interrupt ram weapons |
| `GetInactiveIdsByType` | `query_debug` | 是 | 20 | 9 | Query inactive ids by type |
| `GetProjectileDataValue` | `query_debug` | 是 | 19 | 6 | Query projectile data property |
| `FlipHorizontal` | `pure_visual` | 是 | 18 | 10 | Visual sprite horizontal flip |
| `GetDisplayName` | `query_debug` | 是 | 18 | 12 | Query localized display name |
| `IsControlDown` | `query_debug` | 是 | 18 | 6 | Check control input state |
| `NotifyOnControlPressed` | `wait_notify` | **否** | 18 | 13 | Notify on player button press |
| `SetLifeProperty` | `gameplay` | **否** | 18 | 8 | Modify life/health property |
| `AddEffectBlock` | `gameplay` | **否** | 17 | 6 | Block status effect |
| `AdjustFrame` | `pure_visual` | 是 | 17 | 9 | Adjust animation frame |
| `InsertGroupInFront` | `gameplay` | **否** | 17 | 4 | Reorder entity group |
| `GetProjectileProperty` | `query_debug` | 是 | 16 | 2 | Query projectile property |
| `HasEffect` | `query_debug` | 是 | 16 | 4 | Check unit status effect |
| `NotifyOutsideDistance` | `wait_notify` | **否** | 16 | 8 | Notify when units leave distance |
| `NotifyWithinDistanceAny` | `wait_notify` | **否** | 16 | 5 | Notify when any unit enters distance |
| `ProjectileExists` | `query_debug` | 是 | 16 | 5 | Check projectile exists |
| `NotifyOnWeaponCharge` | `wait_notify` | **否** | 15 | 5 | Notify on weapon charge threshold |
| `ObeyGravity` | `gameplay` | **否** | 15 | 5 | Enable physics gravity on unit |
| `SetProjectileProperty` | `gameplay` | **否** | 15 | 5 | Modify projectile property |
| `SetScaleY` | `gameplay` | **否** | 15 | 10 | Modify entity Y scale |
| `IsInputAllowed` | `query_debug` | 是 | 14 | 8 | Check player input allowed |
| `IsHorizontallyFlipped` | `query_debug` | 是 | 13 | 6 | Check sprite flip |
| `NotifyOnAnimationTimeRemaining` | `wait_notify` | **否** | 13 | 8 | Notify near end of animation |
| `SetRGB` | `pure_visual` | 是 | 13 | 4 | RGB color adjustment |
| `AddOutline` | `pure_visual` | 是 | 12 | 9 | Render outline |
| `IsCharmed` | `query_debug` | 是 | 12 | 3 | Check unit charmed |
| `StopFlashing` | `pure_visual` | 是 | 12 | 7 | Stop hit-flash |
| `SwapWeapon` | `gameplay` | **否** | 12 | 4 | Swap unit weapon |
| `Track` | `query_debug` | 是 | 12 | 2 | Telemetry/debug counter |
| `EquipWeapon` | `gameplay` | **否** | 11 | 7 | Equip weapon on unit |
| `NotifyOnStopped` | `wait_notify` | **否** | 11 | 5 | Notify when unit stops moving |
| `AttachProjectiles` | `gameplay` | **否** | 10 | 3 | Attach projectiles to unit |
| `GetInactiveIds` | `query_debug` | 是 | 10 | 7 | Query inactive ids |
| `GetWeaponProperty` | `query_debug` | 是 | 10 | 5 | Query weapon property |
| `HasLineOfSight` | `query_debug` | 是 | 10 | 4 | Check line of sight |
| `InsertGroupBehind` | `gameplay` | **否** | 10 | 2 | Reorder entity group |
| `SetCameraZoomWeight` | `pure_visual` | 是 | 10 | 4 | Camera zoom weight |
| `SetUntargetable` | `gameplay` | **否** | 10 | 6 | Make unit untargetable |
| `CreateAnimationsBetween` | `pure_visual` | 是 | 9 | 5 | Spawn VFX beam/chain between ids |
| `PauseSound` | `pure_visual` | 是 | 9 | 5 | Pause audio playback |
| `RemoveEffectBlock` | `gameplay` | **否** | 9 | 7 | Unblock status effect |
| `ResumeSound` | `pure_visual` | 是 | 9 | 5 | Resume audio playback |
| `Rumble` | `pure_visual` | 是 | 9 | 6 | Gamepad rumble vibration |
| `UnequipWeapon` | `gameplay` | **否** | 9 | 5 | Unequip weapon from unit |
| `BlockVfx` | `pure_visual` | 是 | 8 | 5 | Suppress VFX on target |
| `IsInvulnerable` | `query_debug` | 是 | 8 | 4 | Check unit invulnerable |
| `IsUntargetable` | `query_debug` | 是 | 8 | 2 | Check unit untargetable |
| `ModifySubtitles` | `pure_visual` | 是 | 8 | 3 | Subtitle display update |
| `SetRichPresence` | `gameplay` | **否** | 8 | 2 | Steam rich presence |
| `ToggleControl` | `input_or_time` | **否** | 8 | 3 | Enable/disable control action |
| `Unattach` | `gameplay` | **否** | 8 | 5 | Detach entity from parent |
| `ClipEvent` | `gameplay` | **否** | 7 | 6 | Steam timeline clip marker |
| `CreateCameraWalls` | `pure_visual` | 是 | 7 | 3 | Create camera clamp walls |
| `NotifyOnCanAttack` | `wait_notify` | **否** | 7 | 1 | Notify when unit can attack |
| `NotifyOutsideDistanceAll` | `wait_notify` | **否** | 7 | 2 | Notify when all units leave distance |
| `RemoveOutline` | `pure_visual` | 是 | 7 | 5 | Remove render outline |
| `BlockProjectileSpawns` | `gameplay` | **否** | 6 | 5 | Block projectile spawns |
| `DetachProjectiles` | `gameplay` | **否** | 6 | 2 | Detach projectiles from unit |
| `GetLanguage` | `query_debug` | 是 | 6 | 4 | Query active language |
| `GetName` | `query_debug` | 是 | 6 | 3 | Query object name |
| `LoadVoiceBank` | `pure_visual` | 是 | 6 | 4 | Load voice bank |
| `SetDamageRadiusMultiplier` | `gameplay` | **否** | 6 | 4 | Modify AoE damage radius |
| `SwitchActiveUnit` | `gameplay` | **否** | 6 | 3 | Switch engine active player unit |
| `UnloadPackages` | `pure_visual` | 是 | 6 | 4 | Unload asset packages |
| `EndAllControlSwaps` | `input_or_time` | **否** | 5 | 3 | Clear control swaps |
| `IsUseable` | `query_debug` | 是 | 5 | 5 | Check object useable |
| `SwapSound` | `pure_visual` | 是 | 5 | 4 | Swap sound cue |
| `AdjustSimulationSpeed` | `input_or_time` | **否** | 4 | 2 | Change world simulation time scale |
| `ArmAndDetonateProjectiles` | `gameplay` | **否** | 4 | 2 | Detonate projectiles |
| `CancelNotify` | `wait_notify` | **否** | 4 | 1 | Cancel pending engine notification |
| `EndBlinkWeapons` | `gameplay` | **否** | 4 | 3 | Interrupt blink weapons |
| `GetAvgFps` | `query_debug` | 是 | 4 | 1 | Query average FPS |
| `GetGroupName` | `query_debug` | 是 | 4 | 3 | Query entity group name |
| `GetInProjectilesBlast` | `query_debug` | 是 | 4 | 3 | Query units in projectile blast |
| `HideTopMenuScreenTooltips` | `pure_visual` | 是 | 4 | 4 | Hide UI tooltips |
| `RefreshProjectile` | `gameplay` | **否** | 4 | 1 | Refresh projectile state |
| `SetLightBarColor` | `pure_visual` | 是 | 4 | 4 | Controller light bar color |
| `SetMenuOptions` | `gameplay` | **否** | 4 | 2 | Configure engine menu options |
| `SetMoveAIProperty` | `gameplay` | **否** | 4 | 1 | Modify AI movement property |
| `SetSoundPosition` | `pure_visual` | 是 | 4 | 3 | Spatial audio position |
| `Shift` | `gameplay` | **否** | 4 | 3 | Shift unit/obstacle position |
| `StopAmbientSound` | `pure_visual` | 是 | 4 | 3 | Stop ambient sound |
| `ValidateCheckpoint` | `gameplay` | **否** | 4 | 3 | Mark checkpoint valid |
| `AddWeaponControl` | `input_or_time` | **否** | 3 | 2 | Register weapon control binding |
| `GetAutoLockId` | `query_debug` | 是 | 3 | 2 | Query current auto-lock target |
| `GetEffectDataValue` | `query_debug` | 是 | 3 | 2 | Query effect data property |
| `GetLifeDataValue` | `query_debug` | 是 | 3 | 3 | Query life data property |
| `GetProjectileCount` | `query_debug` | 是 | 3 | 3 | Query active projectile count |
| `GetUseTargetId` | `query_debug` | 是 | 3 | 1 | Query current use target |
| `GetWeaponChargeFraction` | `query_debug` | 是 | 3 | 3 | Query weapon charge fraction |
| `HasMarker` | `query_debug` | 是 | 3 | 2 | Check object marker |
| `IdExists` | `query_debug` | 是 | 3 | 2 | Check entity id exists |
| `IsLocationValid` | `query_debug` | 是 | 3 | 3 | Check location valid |
| `ModifyFormatContainer` | `pure_visual` | 是 | 3 | 2 | Modify UI text format container |
| `NotifyOnEffectExpired` | `wait_notify` | **否** | 3 | 2 | Notify when effect expires |
| `NotifyOnRotationComplete` | `wait_notify` | **否** | 3 | 1 | Notify when rotation finishes |
| `SetAnimationSpeedMultiplier` | `pure_visual` | 是 | 3 | 3 | Animation playback speed |
| `SetEffectProperty` | `gameplay` | **否** | 3 | 2 | Set status effect property |
| `SetGeometry` | `gameplay` | **否** | 3 | 3 | Modify collision/polygon geometry |
| `SetLanguage` | `gameplay` | **否** | 3 | 1 | Change game language |
| `SetNextWaveTime` | `gameplay` | **否** | 3 | 1 | Schedule wave timing |
| `SetSoundSource` | `pure_visual` | 是 | 3 | 2 | Bind sound source |
| `SetTargetable` | `gameplay` | **否** | 3 | 3 | Make unit targetable |
| `StopSpeech` | `pure_visual` | 是 | 3 | 3 | Stop speech |
| `AddAutoLockTarget` | `gameplay` | **否** | 2 | 2 | Register auto-aim target |
| `ApplyEffectFromWeapon` | `gameplay` | **否** | 2 | 2 | Apply weapon status effect |
| `CreateAnimations` | `pure_visual` | 是 | 2 | 2 | Spawn multiple VFX animations |
| `CreateFormatContainer` | `pure_visual` | 是 | 2 | 2 | Create UI text format container |
| `DestroyCameraWalls` | `pure_visual` | 是 | 2 | 2 | Destroy camera clamp walls |
| `GetEffectTimeRemaining` | `query_debug` | 是 | 2 | 1 | Query effect remaining time |
| `GetMoveAIProperty` | `query_debug` | 是 | 2 | 1 | Query AI move property |
| `HasDisplayName` | `query_debug` | 是 | 2 | 2 | Check localized display name |
| `IsMoving` | `query_debug` | 是 | 2 | 2 | Check unit moving |
| `NotifyOnControlReleased` | `wait_notify` | **否** | 2 | 2 | Notify on player button release |
| `NotifyOnInputAllowed` | `wait_notify` | **否** | 2 | 2 | Notify when input becomes allowed |
| `NotifyOnInteract` | `wait_notify` | **否** | 2 | 2 | Notify on interact input |
| `NotifyOnPlayerInput` | `wait_notify` | **否** | 2 | 2 | Notify on any player input |
| `NumAlive` | `query_debug` | 是 | 2 | 1 | Count living entities |
| `PlaySpeech` | `pure_visual` | 是 | 2 | 1 | Play voice line cue |
| `RemoveAutoLockTarget` | `gameplay` | **否** | 2 | 2 | Remove auto-aim target |
| `SetInvulnerable` | `gameplay` | **否** | 2 | 1 | Make unit invulnerable |
| `SetProjectileScale` | `gameplay` | **否** | 2 | 2 | Modify projectile scale |
| `SetVulnerable` | `gameplay` | **否** | 2 | 1 | Make unit vulnerable |
| `ToggleMove` | `input_or_time` | **否** | 2 | 1 | Enable/disable movement |
| `UnlockAchievement` | `gameplay` | **否** | 2 | 1 | Steam achievement unlock |
| `CanMove` | `query_debug` | 是 | 1 | 1 | Check unit can move |
| `ClearAutoLock` | `gameplay` | **否** | 1 | 1 | Clear auto-aim targets |
| `ClearUseTarget` | `gameplay` | **否** | 1 | 1 | Clear interaction target |
| `FlipVertical` | `pure_visual` | 是 | 1 | 1 | Visual sprite vertical flip |
| `GetCharmDuration` | `query_debug` | 是 | 1 | 1 | Query charm duration |
| `GetClosestInactiveId` | `query_debug` | 是 | 1 | 1 | Query closest inactive id |
| `GetCursorScreenLocation` | `query_debug` | 是 | 1 | 1 | Query cursor screen coordinates |
| `GetCursorWorldLocation` | `query_debug` | 是 | 1 | 1 | Query cursor world coordinates |
| `GetFarthest` | `query_debug` | 是 | 1 | 1 | Query farthest object id |
| `GetGroupWithSubGroups` | `query_debug` | 是 | 1 | 1 | Query group hierarchy |
| `GetIntersectingIds` | `query_debug` | 是 | 1 | 1 | Query intersecting ids |
| `GetMixingId` | `query_debug` | 是 | 1 | 1 | Query audio mixing id |
| `GetRandomSacrificeTraitData` | `query_debug` | 是 | 1 | 1 | Query random sacrifice trait |
| `GetScrollOffsetFraction` | `query_debug` | 是 | 1 | 1 | Query UI scroll fraction |
| `GetTime` | `query_debug` | 是 | 1 | 1 | Query engine clock time |
| `GetUnitProperty` | `query_debug` | 是 | 1 | 1 | Query unit property |
| `GetUsername` | `query_debug` | 是 | 1 | 1 | Query OS/platform username |
| `GetVelocity` | `query_debug` | 是 | 1 | 1 | Query unit velocity |
| `LoadCheckpoint` | `gameplay` | **否** | 1 | 1 | Load checkpoint from disk |
| `LoadMapInternal` | `gameplay` | **否** | 1 | 1 | Native map transition |
| `ModifyEffect` | `gameplay` | **否** | 1 | 1 | Modify status effect |
| `NotifyOnInteractOrControlPressed` | `wait_notify` | **否** | 1 | 1 | Notify on interact or control press |
| `NotifyOnProjectilesDead` | `wait_notify` | **否** | 1 | 1 | Notify when projectiles clear |
| `OpenMenu` | `gameplay` | **否** | 1 | 1 | Open engine menu/screen |
| `PauseSpeech` | `pure_visual` | 是 | 1 | 1 | Pause speech |
| `PerfStartCapture` | `query_debug` | 是 | 1 | 1 | Start profiler capture |
| `PerfStopCapture` | `query_debug` | 是 | 1 | 1 | Stop profiler capture |
| `ResetWeapon` | `gameplay` | **否** | 1 | 1 | Reset weapon state |
| `ResumeSpeech` | `pure_visual` | 是 | 1 | 1 | Resume speech |
| `RunPhysicsMethod` | `gameplay` | **否** | 1 | 1 | Invoke physics method on entity |
| `SaveCheckpoint` | `gameplay` | **否** | 1 | 1 | Persist checkpoint to disk |
| `SaveProfile` | `gameplay` | **否** | 1 | 1 | Persist profile to disk |
| `SendProgressionEvents` | `gameplay` | **否** | 1 | 1 | Telemetry/Steam progression |
| `SetAsNonGridManaged` | `gameplay` | **否** | 1 | 1 | Change spatial grid management |
| `SpawnScreenObstacle` | `pure_visual` | 是 | 1 | 1 | Spawn UI screen obstacle |
| `StopUnattachedAnimation` | `pure_visual` | 是 | 1 | 1 | Stop unattached VFX |
| `SwitchAllegiance` | `gameplay` | **否** | 1 | 1 | Change unit team allegiance |
| `UnloadPackageGroup` | `pure_visual` | 是 | 1 | 1 | Unload package group |
| `UnloadVoiceBanks` | `pure_visual` | 是 | 1 | 1 | Unload voice banks |
| `UpdateAttackTarget` | `gameplay` | **否** | 1 | 1 | Update AI attack target |
| `savebinary` | `gameplay` | **否** | 1 | 1 | Serialize save binary |

## 3. PureVisual 与 WaitEvent 演出入口清单

| 函数 | 位置 | 分类 | 固定等待 (s) | 动态等待 | 依据 |
| --- | --- | --- | ---: | --- | --- |
| `ActivateFusePresentation` | `CombatPresentation.lua:3208` | `PureVisual` | 0.05 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3208) |
| `AddReadiedMassiveAttackPolymorphPresentation` | `EventPresentation.lua:2897` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2897) |
| `AddReadiedMassiveAttackPresentation` | `EventPresentation.lua:2885` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2885) |
| `AllyHitPresentation` | `CombatPresentation.lua:4523` | `PureVisual` | 0.15 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4523) |
| `AltTavernaStartPresentation` | `HubPresentation.lua:1213` | `WaitEvent` | 1.25 | False | via FullScreenFadeOutAnimation: waits via NotifyOnAnimationTimeRemaining, waitUntil (RoomPresentation.lua:635) |
| `AltarExitPresentation` | `HubPresentation.lua:3393` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HubPresentation.lua:3393) |
| `ArachneCombatRewardSpawnPresentation` | `EventPresentation.lua:3755` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3755) |
| `ArmorBreakPresentation` | `CombatPresentation.lua:641` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:641) |
| `ArtemisStartSingingPresentation` | `AudioPresentation.lua:68` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (AudioPresentation.lua:68) |
| `ArtemisStopSingingPresentation` | `AudioPresentation.lua:77` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (AudioPresentation.lua:77) |
| `AtLastStandMaxPresentation` | `EventPresentation.lua:21` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:21) |
| `BanUnpickedBoonPresentation` | `ShrinePresentation.lua:703` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:703) |
| `BecomingCloserMorosRepeatablePresentation` | `HubPresentation.lua:2150` | `PureVisual` | 7.1 | False | visual/audio/fixed-wait only (HubPresentation.lua:2150) |
| `BiomeStateStartedPresentation` | `BiomeStatePresentation.lua:1` | `PureVisual` | 1.0 | False | visual/audio/fixed-wait only (BiomeStatePresentation.lua:1) |
| `BoonSkipShrineUpgradePresentation` | `ShrinePresentation.lua:492` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:492) |
| `BossHealthBarPresentation` | `UILogic.lua:1417` | `PureVisual` | 0.005 | False | visual/audio/fixed-wait only (UILogic.lua:1417) |
| `BountyReadyConfirmPresentation` | `ShrinePresentation.lua:695` | `PureVisual` | 2.6 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:695) |
| `CannotAffordMetaUpgradeLimitPresentation` | `MetaUpgradeCardScreenPresentation.lua:69` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:69) |
| `CannotUpgradeMaxLevelMetaUpgradePresentation` | `MetaUpgradeCardScreenPresentation.lua:66` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:66) |
| `CastArmedPresentation` | `CombatPresentation.lua:4219` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4219) |
| `CastSpeedPresentation` | `EffectPresentation.lua:260` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EffectPresentation.lua:260) |
| `CatFamiliarAttackPresentation` | `FamiliarPresentation.lua:393` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:393) |
| `CatFamiliarGoToSleepPresentation` | `FamiliarPresentation.lua:326` | `PureVisual` | 2.0 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:326) |
| `CatFamiliarGoToSleepQuickPresentation` | `FamiliarPresentation.lua:332` | `PureVisual` | 0.66 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:332) |
| `CharonPointsGrantedPresentation` | `MailboxPresentation.lua:113` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MailboxPresentation.lua:113) |
| `CharybdisRevealPresentation` | `PresentationBiomeG.lua:578` | `PureVisual` | 5.9 | False | visual/audio/fixed-wait only (PresentationBiomeG.lua:578) |
| `CharybdisScyllaFightStartPresentation` | `PresentationBiomeG.lua:493` | `PureVisual` | 9.0 | False | visual/audio/fixed-wait only (PresentationBiomeG.lua:493) |
| `CharybdisTentacleSurfacePresentation` | `PresentationBiomeG.lua:570` | `PureVisual` | 1.2 | True | visual/audio/fixed-wait only (PresentationBiomeG.lua:570) |
| `CheckLavaPresentation` | `PowersLogic.lua:363` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PowersLogic.lua:363) |
| `CheckLavaSplashPresentation` | `PowersLogic.lua:369` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PowersLogic.lua:369) |
| `CheckPlayerTempArmorFalloffPresentation` | `EventPresentation.lua:3117` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3117) |
| `CheckSpawnNearIdEndPresentation` | `EventPresentation.lua:2585` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (EventPresentation.lua:2585) |
| `CheckSpawnNearIdPresentation` | `EventPresentation.lua:2575` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2575) |
| `ChronosEndTimeSlowPresentation` | `RoomPresentation.lua:3287` | `PureVisual` | 0.3 | False | visual/audio/fixed-wait only (RoomPresentation.lua:3287) |
| `ChronosInvincibubblePresentation` | `RoomPresentation.lua:2504` | `PureVisual` | 1.0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:2504) |
| `ChronosPolymorphChallengeStartPresentation` | `EncounterPresentation.lua:731` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EncounterPresentation.lua:731) |
| `ChronosRemainsEnterTriggerPresentation` | `PresentationBiomeI.lua:249` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeI.lua:249) |
| `ChronosRemainsLeaveTriggerPresentation` | `PresentationBiomeI.lua:259` | `PureVisual` | 0.3 | False | visual/audio/fixed-wait only (PresentationBiomeI.lua:259) |
| `ChronosTimeSlowPresentation` | `RoomPresentation.lua:3264` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:3264) |
| `CirceBlessingPreChoicePresentation` | `PresentationBiomeO.lua:352` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeO.lua:352) |
| `CirceEnlargePresentation` | `EventPresentation.lua:3371` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3371) |
| `CirceShrinkPresentation` | `EventPresentation.lua:3378` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3378) |
| `CloseSpellScreenPresentation` | `RoomPresentation.lua:2105` | `PureVisual` | 0.27 | False | visual/audio/fixed-wait only (RoomPresentation.lua:2105) |
| `CloseWeaponUpgradeScreenPresentation` | `HubPresentation.lua:3700` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (HubPresentation.lua:3700) |
| `CocoonHitPresentation` | `CombatPresentation.lua:1703` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:1703) |
| `CodexScreenClosedPresentation` | `CodexPresentation.lua:138` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CodexPresentation.lua:138) |
| `CodexScreenOpenChapterPresentation` | `CodexPresentation.lua:113` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CodexPresentation.lua:113) |
| `CodexScreenOpenedPresentation` | `CodexPresentation.lua:123` | `PureVisual` | 0.08 | False | visual/audio/fixed-wait only (CodexPresentation.lua:123) |
| `CodexScreenSwapPortraitPresentation` | `CodexPresentation.lua:117` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CodexPresentation.lua:117) |
| `CollectRemainingMercenariesPresentation` | `EventPresentation.lua:2681` | `PureVisual` | 2.0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2681) |
| `CosmeticDogsApproachPresentation` | `CosmeticsPresentation.lua:134` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (CosmeticsPresentation.lua:134) |
| `CreateAlliedEnemyPresentation` | `PowersPresentation.lua:18` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PowersPresentation.lua:18) |
| `CreateShadeMercAspectPresentation` | `PowersPresentation.lua:23` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PowersPresentation.lua:23) |
| `DaggerBlockClearedPresentation` | `EventPresentation.lua:2856` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2856) |
| `DelayedHephaestusLeapPresentation` | `SpellPresentation.lua:583` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (SpellPresentation.lua:583) |
| `DimRainPresentation` | `BiomeStatePresentation.lua:32` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (BiomeStatePresentation.lua:32) |
| `DionysusBathHouseEndPresentation` | `PresentationBiomeP.lua:936` | `WaitEvent` | 6.0 | False | via FullScreenFadeOutAnimation: waits via NotifyOnAnimationTimeRemaining, waitUntil (RoomPresentation.lua:635) |
| `DionysusChoiceScreenPresentation` | `PresentationBiomeP.lua:595` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeP.lua:595) |
| `DisableTempInvulnerabilityPresentation` | `EventPresentation.lua:137` | `PureVisual` | 0.1 | False | visual/audio/fixed-wait only (EventPresentation.lua:137) |
| `DoomContextArtPresentation` | `RoomPresentation.lua:1729` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:1729) |
| `DreamSpeechPresentation` | `PresentationBiomeI.lua:1297` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeI.lua:1297) |
| `EffectApplyPresentation` | `EffectPresentation.lua:1` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EffectPresentation.lua:1) |
| `EncounterEndPresentation` | `EncounterPresentation.lua:156` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EncounterPresentation.lua:156) |
| `EncounterStartInvulnerableWarnPresentation` | `EventPresentation.lua:2687` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2687) |
| `EndClearCastPresentation` | `EventPresentation.lua:3064` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3064) |
| `EndLavaPresentation` | `CombatPresentation.lua:3121` | `PureVisual` | 0.5 | True | visual/audio/fixed-wait only (CombatPresentation.lua:3121) |
| `EndSpellSlowPresentation` | `EventPresentation.lua:2643` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2643) |
| `EquipMetaUpgradeBonusCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:43` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:43) |
| `ErisLitterPresentation` | `InteractPresentation.lua:458` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (InteractPresentation.lua:458) |
| `ErisReloadJamPresentation` | `CombatPresentation.lua:4493` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4493) |
| `FamiliarCostumeItemPurchasedPresentation` | `FamiliarCostumePresentation.lua:195` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarCostumePresentation.lua:195) |
| `FamiliarCostumeScreenCloseFinishedPresentation` | `FamiliarCostumePresentation.lua:17` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarCostumePresentation.lua:17) |
| `FamiliarCostumeScreenCloseStartPresentation` | `FamiliarCostumePresentation.lua:11` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarCostumePresentation.lua:11) |
| `FamiliarRavenStartNewRunPresentation` | `FamiliarPresentation.lua:514` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:514) |
| `FamiliarShopItemPurchasedPresentation` | `FamiliarShopPresentation.lua:32` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarShopPresentation.lua:32) |
| `FamiliarShopScreenCloseFinishedPresentation` | `FamiliarShopPresentation.lua:26` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarShopPresentation.lua:26) |
| `FamiliarShopScreenCloseStartPresentation` | `FamiliarShopPresentation.lua:19` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarShopPresentation.lua:19) |
| `FamiliarTeleportPresentation` | `FamiliarPresentation.lua:1031` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:1031) |
| `FirstTimeDuoTalentPresentation` | `SpellPresentation.lua:588` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:588) |
| `FishingCaughtPresentation` | `HarvestPresentation.lua:942` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:942) |
| `FishingReadyForInputPresentation` | `HarvestPresentation.lua:938` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:938) |
| `FloodTrapFireEndPresentation` | `PresentationBiomeG.lua:559` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeG.lua:559) |
| `FloodTrapFireStartPresentation` | `PresentationBiomeG.lua:542` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (PresentationBiomeG.lua:542) |
| `FreezeEscapeInputPresentation` | `EventPresentation.lua:698` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:698) |
| `FullScreenFadeInAnimation` | `RoomPresentation.lua:615` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:615) |
| `FullScreenFadeInAnimationReroll` | `RoomPresentation.lua:657` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:657) |
| `FullScreenFadeOutAnimation` | `RoomPresentation.lua:635` | `WaitEvent` | 0.05 | False | waits via NotifyOnAnimationTimeRemaining, waitUntil (RoomPresentation.lua:635) |
| `FullScreenFadeOutAnimationReroll` | `RoomPresentation.lua:675` | `PureVisual` | 0.3 | False | visual/audio/fixed-wait only (RoomPresentation.lua:675) |
| `GainLastStandPresentation` | `CombatPresentation.lua:848` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:848) |
| `GameStatsScreenShowCategoryPresentation` | `GameStatsPresentation.lua:5` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GameStatsPresentation.lua:5) |
| `GardenHarvestEndPresentation` | `GardenPresentation.lua:153` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GardenPresentation.lua:153) |
| `GardenPlotSetupPresentation` | `GardenPresentation.lua:54` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GardenPresentation.lua:54) |
| `GardenPlotTimeUpdatePresentation` | `GardenPresentation.lua:94` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GardenPresentation.lua:94) |
| `GenericDamagePresentation` | `CombatPresentation.lua:3299` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3299) |
| `GenericMouseOverPresentation` | `UIPresentation.lua:597` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (UIPresentation.lua:597) |
| `GenericScrollPresentation` | `UIPresentation.lua:607` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (UIPresentation.lua:607) |
| `GhostAdminItemPurchasedPresentation` | `GhostAdminPresentation.lua:89` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GhostAdminPresentation.lua:89) |
| `GhostAdminSelectCategoryPresentation` | `GhostAdminPresentation.lua:2` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (GhostAdminPresentation.lua:2) |
| `GiftActivityFishingEndPresentation` | `HarvestPresentation.lua:854` | `PureVisual` | 5.0 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:854) |
| `GigarosSpellPresentation` | `PresentationBiomeI.lua:1317` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (PresentationBiomeI.lua:1317) |
| `GodLootPickupPresentation` | `EventPresentation.lua:1304` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:1304) |
| `GroupHealthBarPresentation` | `UILogic.lua:1284` | `PureVisual` | 0.005 | False | visual/audio/fixed-wait only (UILogic.lua:1284) |
| `HarvestEndPresentation` | `HarvestPresentation.lua:90` | `PureVisual` | 0.2 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:90) |
| `HealthTickDecrementPresentation` | `CombatPresentation.lua:1774` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:1774) |
| `HeavyArmorInitialPresentation` | `PowersPresentation.lua:1` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PowersPresentation.lua:1) |
| `HecateCloneHitPresentation` | `PresentationBiomeF.lua:361` | `PureVisual` | 0.15 | False | visual/audio/fixed-wait only (PresentationBiomeF.lua:361) |
| `HecateDarkSideEndPresentation` | `PresentationBiomeF.lua:424` | `PureVisual` | 0.2 | False | visual/audio/fixed-wait only (PresentationBiomeF.lua:424) |
| `HeraclesIntroPresentation` | `PresentationBiomeP.lua:92` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeP.lua:92) |
| `HeraclesPreSpawnPresentation` | `EncounterPresentation.lua:1141` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EncounterPresentation.lua:1141) |
| `HeroRootApplyPresentation` | `CombatPresentation.lua:4211` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4211) |
| `HeroRootClearPresentation` | `CombatPresentation.lua:4215` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4215) |
| `HitBySmokeTrapWeaponPresentation` | `CombatPresentation.lua:3080` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (CombatPresentation.lua:3080) |
| `HuntersMarkUnitDeathPresentation` | `CombatPresentation.lua:4434` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4434) |
| `IcarusPreChoicePresentation` | `EncounterPresentation.lua:957` | `PureVisual` | 1.0 | False | visual/audio/fixed-wait only (EncounterPresentation.lua:957) |
| `InfestedCerberusSpawnPostEndingPresentation` | `PresentationBiomeH.lua:824` | `PureVisual` | 2.7 | False | visual/audio/fixed-wait only (PresentationBiomeH.lua:824) |
| `InfestedCerberusSpawnPresentation` | `PresentationBiomeH.lua:808` | `PureVisual` | 3.0 | False | visual/audio/fixed-wait only (PresentationBiomeH.lua:808) |
| `InvalidTalentActionPresentation` | `TalentScreenLogic.lua:472` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (TalentScreenLogic.lua:472) |
| `InventoryScreenChangeCategoryPresentation` | `ResourcePresentation.lua:14` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:14) |
| `InventoryScreenClosePresentation` | `ResourcePresentation.lua:9` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:9) |
| `InventoryScreenRemovePinPresentation` | `ResourcePresentation.lua:180` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:180) |
| `KeepsakeScreenClearSaveFirstPresentation` | `EventPresentation.lua:3103` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3103) |
| `KeepsakeScreenSaveFirstPresentation` | `EventPresentation.lua:3100` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3100) |
| `LastShotFiredPresentation` | `EventPresentation.lua:3760` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3760) |
| `LootSpawnPresentation` | `ResourcePresentation.lua:536` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:536) |
| `LostLastStandPresentation` | `CombatPresentation.lua:858` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:858) |
| `MailboxScreenClosePresentation` | `MailboxPresentation.lua:5` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MailboxPresentation.lua:5) |
| `MarketPurchaseSuccessRepeatablePresentation` | `MarketPresentation.lua:50` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MarketPresentation.lua:50) |
| `MarketRapidPurchasePresentation` | `MarketPresentation.lua:56` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MarketPresentation.lua:56) |
| `MaxHealthChangedPresentation` | `EventPresentation.lua:104` | `PureVisual` | 0.1 | True | visual/audio/fixed-wait only (EventPresentation.lua:104) |
| `MaxManaChangedPresentation` | `EventPresentation.lua:116` | `PureVisual` | 0.1 | True | visual/audio/fixed-wait only (EventPresentation.lua:116) |
| `MedeaCursePreChoicePresentation` | `EventPresentation.lua:3096` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3096) |
| `MetaUpgradeCardMaxLevelPresentation` | `MetaUpgradeCardScreenPresentation.lua:331` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:331) |
| `MirrorOffPresentation` | `PresentationBiomeI.lua:1007` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeI.lua:1007) |
| `MoneyDropPresentation` | `RoomPresentation.lua:2454` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:2454) |
| `MoneyGainPresentation` | `ResourcePresentation.lua:191` | `PureVisual` | 0.16 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:191) |
| `MoneyLossPresentation` | `ResourcePresentation.lua:187` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:187) |
| `MusicPlayerItemPurchasedPresentation` | `MusicPlayerPresentation.lua:67` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MusicPlayerPresentation.lua:67) |
| `MusicPlayerPlaySongPresentation` | `MusicPlayerPresentation.lua:137` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MusicPlayerPresentation.lua:137) |
| `MusicPlayerStopSongPresentation` | `MusicPlayerPresentation.lua:155` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MusicPlayerPresentation.lua:155) |
| `NarcissusAdmirerHeartPresentation` | `PresentationBiomeG.lua:206` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (PresentationBiomeG.lua:206) |
| `NemesisDamageContestFinalHitPresentation` | `EventPresentation.lua:3420` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3420) |
| `NemesisDamageContestHitPresentation` | `EventPresentation.lua:3416` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3416) |
| `NemesisDropPresentation` | `TradePresentation.lua:24` | `PureVisual` | 1.6 | False | visual/audio/fixed-wait only (TradePresentation.lua:24) |
| `NemesisEncounterEndPresentation` | `EncounterPresentation.lua:1838` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EncounterPresentation.lua:1838) |
| `NemesisFieldsBackAwayFromPresentation` | `EncounterPresentation.lua:1789` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (EncounterPresentation.lua:1789) |
| `NewBonePresentation` | `MetaUpgradeCardScreenPresentation.lua:30` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:30) |
| `NyxBuffEndPresentation` | `WeaponPresentation.lua:136` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponPresentation.lua:136) |
| `NyxBuffReadyEndPresentation` | `WeaponPresentation.lua:117` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponPresentation.lua:117) |
| `NyxBuffReadyPresentation` | `WeaponPresentation.lua:110` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponPresentation.lua:110) |
| `OlympusEaglePreSpawnPresentation` | `PresentationBiomeP.lua:781` | `PureVisual` | 1.7 | False | visual/audio/fixed-wait only (PresentationBiomeP.lua:781) |
| `OverheatStartPresentation` | `EventPresentation.lua:3075` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3075) |
| `PerfectChargeRefundPresentation` | `EventPresentation.lua:2877` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2877) |
| `PickaxeDepositDamagedPresentation` | `HarvestPresentation.lua:392` | `PureVisual` | 0.1 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:392) |
| `PolecatFamiliarUnburrowPresentation` | `FamiliarPresentation.lua:890` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:890) |
| `PolyphemusGrabOngoingPresentation` | `PresentationBiomeN.lua:20` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (PresentationBiomeN.lua:20) |
| `PoseidonClearCastPresentation` | `EventPresentation.lua:2993` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2993) |
| `PoseidonPotionPresentation` | `EventPresentation.lua:3193` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3193) |
| `PoseidonPotionWarnPresentation` | `SpellPresentation.lua:361` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:361) |
| `PostActivatFusePresentation` | `CombatPresentation.lua:3231` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3231) |
| `PostBossFirstFloorPresentation` | `HubPresentation.lua:3398` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HubPresentation.lua:3398) |
| `PostBossSecondFloorPresentation` | `HubPresentation.lua:3403` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HubPresentation.lua:3403) |
| `PostFuseRevivePresentation` | `CombatPresentation.lua:3240` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3240) |
| `PostRerollPanelPresentation` | `EventPresentation.lua:945` | `PureVisual` | 0.45 | False | visual/audio/fixed-wait only (EventPresentation.lua:945) |
| `PowerWordPresentation` | `EventPresentation.lua:2123` | `PureVisual` | 0.5 | True | visual/audio/fixed-wait only (EventPresentation.lua:2123) |
| `PulseContextActionPresentation` | `UIPresentation.lua:686` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (UIPresentation.lua:686) |
| `QuestLogScreenClosePresentation` | `QuestPresentation.lua:383` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (QuestPresentation.lua:383) |
| `RainEndPresentation` | `BiomeStatePresentation.lua:44` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (BiomeStatePresentation.lua:44) |
| `RainPresentation` | `BiomeStatePresentation.lua:21` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (BiomeStatePresentation.lua:21) |
| `RavenFamiliarAttackPresentation` | `FamiliarPresentation.lua:604` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:604) |
| `RavenFamiliarDropExitPresentation` | `FamiliarPresentation.lua:578` | `PureVisual` | 0.8 | False | visual/audio/fixed-wait only (FamiliarPresentation.lua:578) |
| `RemoveHitShieldPresentation` | `CombatPresentation.lua:475` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:475) |
| `RemovePlayerTempArmorPresentation` | `EventPresentation.lua:3126` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3126) |
| `RemoveStoreItemPinPresentation` | `ResourcePresentation.lua:582` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:582) |
| `RerollSpendPresentation` | `ResourcePresentation.lua:265` | `PureVisual` | 0.66 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:265) |
| `RespawnEggCountdownTickPresentation` | `ShrinePresentation.lua:502` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:502) |
| `RespawnEggPickedUpPresentation` | `ShrinePresentation.lua:516` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:516) |
| `RiverGhostPresentation` | `HubPresentation.lua:4710` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (HubPresentation.lua:4710) |
| `RunClearMessagePresentation` | `UIPresentation.lua:498` | `PureVisual` | 2.0 | False | visual/audio/fixed-wait only (UIPresentation.lua:498) |
| `ScreenEdgeIndicatorSpawnPresentation` | `RoomPresentation.lua:2493` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (RoomPresentation.lua:2493) |
| `ScyllaActivatePresentation` | `PresentationBiomeG.lua:488` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeG.lua:488) |
| `SetRunHistoryThemePresentation` | `RunHistoryPresentation.lua:25` | `PureVisual` | 0.02 | False | visual/audio/fixed-wait only (RunHistoryPresentation.lua:25) |
| `SetupElementalTraitUpdatedPresentation` | `EventPresentation.lua:1763` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:1763) |
| `ShouldDoLastKillPresentation` | `EncounterLogic.lua:1541` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EncounterLogic.lua:1541) |
| `ShrinePointRefundPresentation` | `ShrinePresentation.lua:32` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:32) |
| `ShrinePointSpendPresentation` | `ShrinePresentation.lua:22` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:22) |
| `ShrineScreenAlreadyAtMinPresentation` | `ShrinePresentation.lua:280` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:280) |
| `ShrineScreenOpenFinishedPresentation` | `ShrinePresentation.lua:12` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:12) |
| `ShrineScreenResetPresentation` | `ShrinePresentation.lua:276` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ShrinePresentation.lua:276) |
| `SpellChargeEndTimeSlowPresentation` | `CombatPresentation.lua:4471` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4471) |
| `SpellChargeTimeSlowPresentation` | `CombatPresentation.lua:4453` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:4453) |
| `SpellHintPresentation` | `SpellPresentation.lua:324` | `WaitEvent` | 0 | False | waits via NotifyOnControlPressed, waitUntil (SpellPresentation.lua:324) |
| `SpellReloadPresentation` | `SpellPresentation.lua:1` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:1) |
| `SpellSlowWarnPresentation` | `EventPresentation.lua:2638` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2638) |
| `SpellTransformEndPresentation` | `SpellPresentation.lua:366` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:366) |
| `SpellTransformStartPresentation` | `SpellPresentation.lua:348` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:348) |
| `SpellTransformWarnPresentation` | `SpellPresentation.lua:353` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:353) |
| `SpellUnreadyPresentation` | `SpellPresentation.lua:261` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:261) |
| `SprintPhasingMelPresentation` | `CombatPresentation.lua:1689` | `PureVisual` | 0.082 | False | visual/audio/fixed-wait only (CombatPresentation.lua:1689) |
| `SprintPhasingUnitPresentation` | `CombatPresentation.lua:1675` | `PureVisual` | 0.15 | False | visual/audio/fixed-wait only (CombatPresentation.lua:1675) |
| `StackUpgradePickupPresentation` | `RoomPresentation.lua:1938` | `PureVisual` | 0.37 | False | visual/audio/fixed-wait only (RoomPresentation.lua:1938) |
| `StaffHealPresentation` | `EventPresentation.lua:2829` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2829) |
| `StartHeroLowHealthPresentation` | `EventPresentation.lua:441` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:441) |
| `StartOrRefreshLavaPresentation` | `CombatPresentation.lua:3105` | `PureVisual` | 0.5 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3105) |
| `StopIdleManaRegenerationPresentation` | `ManaPresentation.lua:172` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ManaPresentation.lua:172) |
| `StoreRestockPresentation` | `EventPresentation.lua:3687` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3687) |
| `StoreRewardRandomStackPresentation` | `EventPresentation.lua:1572` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:1572) |
| `SwitchToSpeedupPresentation` | `SurfaceShopPresentation.lua:1` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SurfaceShopPresentation.lua:1) |
| `TeleportSummonPresentation` | `SpellPresentation.lua:45` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (SpellPresentation.lua:45) |
| `TempArmorEndWarnPresentation` | `EventPresentation.lua:2692` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:2692) |
| `ToolExorcismBookUnlockedPresentation` | `WeaponShopPresentation.lua:448` | `PureVisual` | 2.0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:448) |
| `ToolFishingRodUnlockedPresentation` | `WeaponShopPresentation.lua:521` | `PureVisual` | 2.5 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:521) |
| `ToolShovelUnlockedPresentation` | `WeaponShopPresentation.lua:491` | `PureVisual` | 2.37 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:491) |
| `TradeOptionPressedPresentation` | `TradePresentation.lua:39` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (TradePresentation.lua:39) |
| `TraitTrayHoverOnPresentation` | `UIPresentation.lua:486` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (UIPresentation.lua:486) |
| `TraitTrayPinOffPresentation` | `UIPresentation.lua:494` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (UIPresentation.lua:494) |
| `TraitTrayPinOnPresentation` | `UIPresentation.lua:490` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (UIPresentation.lua:490) |
| `TyphonCameraRaindropsPresentation` | `PresentationBiomeQ.lua:2309` | `PureVisual` | 0 | True | visual/audio/fixed-wait only (PresentationBiomeQ.lua:2309) |
| `TyphonHeadGustPresentation` | `PresentationBiomeQ.lua:2285` | `PureVisual` | 5.5 | False | visual/audio/fixed-wait only (PresentationBiomeQ.lua:2285) |
| `TyphonHeadRoarPresentation` | `PresentationBiomeQ.lua:2297` | `PureVisual` | 4.5 | False | visual/audio/fixed-wait only (PresentationBiomeQ.lua:2297) |
| `TyphonSpeakingEndPresentation` | `PresentationBiomeQ.lua:1542` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (PresentationBiomeQ.lua:1542) |
| `TyphonSpeakingPresentation` | `PresentationBiomeQ.lua:1531` | `PureVisual` | 2.0 | False | visual/audio/fixed-wait only (PresentationBiomeQ.lua:1531) |
| `UnDimRainPresentation` | `BiomeStatePresentation.lua:38` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (BiomeStatePresentation.lua:38) |
| `UnequipMetaUpgradeBonusCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:55` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:55) |
| `UnequipMetaUpgradeCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:38` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:38) |
| `UnusedWeaponBonusPresentation` | `CombatPresentation.lua:3653` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:3653) |
| `UnviewedLastResourceGainedPresentation` | `ResourcePresentation.lua:526` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (ResourcePresentation.lua:526) |
| `UpgradeModeAvailablePresentation` | `MetaUpgradeCardScreenPresentation.lua:340` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (MetaUpgradeCardScreenPresentation.lua:340) |
| `UseLastStandDropPresentation` | `CombatPresentation.lua:844` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (CombatPresentation.lua:844) |
| `UsedDreamRunExitDoorPresentation` | `DreamRunPresentation.lua:200` | `PureVisual` | 0.36 | False | visual/audio/fixed-wait only (DreamRunPresentation.lua:200) |
| `UsedFishingPointOnExitPresentation` | `HarvestPresentation.lua:1091` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:1091) |
| `UsedShovelPointOnExitPresentation` | `HarvestPresentation.lua:211` | `PureVisual` | 0.12 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:211) |
| `UsedTrashPointPresentation` | `HarvestPresentation.lua:77` | `PureVisual` | 0.57 | False | visual/audio/fixed-wait only (HarvestPresentation.lua:77) |
| `WaitForEndOverlookAdvancedInput` | `HubPresentation.lua:4824` | `WaitEvent` | 0 | False | waits via NotifyOnControlPressed, waitUntil (HubPresentation.lua:4824) |
| `WeaponChargeStartPresentation` | `WeaponPresentation.lua:1` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponPresentation.lua:1) |
| `WeaponShopItemPurchasedPresentation` | `WeaponShopPresentation.lua:69` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:69) |
| `WeaponShopScreenCloseFinishedPresentation` | `WeaponShopPresentation.lua:62` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:62) |
| `WeaponShopScreenCloseStartPresentation` | `WeaponShopPresentation.lua:51` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:51) |
| `WeaponShopScreenOpenedPresentation` | `WeaponShopPresentation.lua:22` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:22) |
| `WeaponShopScreenSelectCategoryPresentation` | `WeaponShopPresentation.lua:47` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (WeaponShopPresentation.lua:47) |
| `WitchPostSpellPresentation` | `PresentationBiomeN.lua:90` | `PureVisual` | 0.25 | False | visual/audio/fixed-wait only (PresentationBiomeN.lua:90) |
| `WorldShopItemRestockPresentation` | `EventPresentation.lua:3691` | `PureVisual` | 0 | False | visual/audio/fixed-wait only (EventPresentation.lua:3691) |

## 4. StateOrEngine 高风险不可跳过函数（含 waitUntil 的条目与核心陷阱）

| 函数 | 位置 | 含 waitUntil | 依据 |
| --- | --- | --- | --- |
| `ActivateTempInvulnerabilityPresentation` | `EventPresentation.lua:128` | `-` | calls eng:Attach, eng:SpawnObstacle (EventPresentation.lua:128) |
| `AddAmmoPresentation` | `EventPresentation.lua:93` | `-` | via UpdateAmmoUI: via GetMaxAmmo: via GetHeroTraitValues: writes CurrentRun.Hero (TraitLogic.lua:398) |
| `AddStoreItemPinPresentation` | `ResourcePresentation.lua:564` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `AddedMetaUpgradePresentation` | `EventPresentation.lua:1601` | `-` | via ShowMetaUpgradeCard: calls eng:Destroy, eng:Move, eng:SetScale (EventPresentation.lua:1614) |
| `AltarEnterPresentation` | `HubPresentation.lua:3387` | `-` | writes SessionMapState.AltarEnterPresentation (HubPresentation.lua:3387) |
| `AnomalyEndPresentation` | `RoomPresentation.lua:3164` | `-` | via StopSecretMusic: via EndMusic: writes CurrentRun.CurrentRoom (AudioLogic.lua:404) |
| `AnomalyEntrancePresentation` | `RoomPresentation.lua:3092` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:SetGoalAngle, eng:Teleport (RoomPresentation.lua:3092) |
| `AnomalyExitPresentation` | `RoomPresentation.lua:3173` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:EndRamWeapons, eng:RemoveInputBlock, lua:ToggleCombatControl (RoomPresentation.lua:3173) |
| `AnomalyStartPresentation` | `RoomPresentation.lua:3139` | `-` | via CheckObjectiveSet: via ShowObjectiveSet: writes GameState.ActiveObjectiveSet, SessionMapState.PendingObjectiveSetName (ObjectiveLogic.lua:66) |
| `ArachneCostumeEndPresentation` | `CostumePresentation.lua:12` | `-` | calls eng:RemoveInputBlock (CostumePresentation.lua:12) |
| `ArachneCostumeStartPresentation` | `CostumePresentation.lua:1` | `-` | calls eng:AddInputBlock (CostumePresentation.lua:1) |
| `AresRendApplyPresentation` | `EventPresentation.lua:3636` | `-` | via DoWeaponHitSimulationSlow: via DoWeaponHitSimulationSlowThread: calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (CombatPresentation.lua:2447) |
| `ArmorDamagePresentation` | `CombatPresentation.lua:1736` | `-` | via DoUnitArmorShake: writes SessionMapState.SecondaryEffectsThisFrame (CombatPresentation.lua:2133) |
| `ArtemisAppearancePresentation` | `EncounterPresentation.lua:304` | `-` | calls eng:AngleTowardTarget (EncounterPresentation.lua:304) |
| `ArtemisExitPresentation` | `EncounterPresentation.lua:383` | `-` | writes CurrentRun.AnimationState (EncounterPresentation.lua:383) |
| `ArtemisFirstAppearancePresentation` | `EncounterPresentation.lua:333` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Move, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (EncounterPresentation.lua:333) |
| `ArtemisPreSpawnPresentation` | `EncounterPresentation.lua:267` | `-` | via DisplayInfoBanner: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `AthenaExitPresentation` | `EncounterPresentation.lua:1543` | `-` | calls lua:RemoveTimerBlock, eng:SetThingProperty, eng:SetUnitProperty, eng:UseableOff (EncounterPresentation.lua:1543) |
| `AthenaSpawnPresentation` | `EncounterPresentation.lua:1416` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls lua:AddInteractBlock, lua:AddTimerBlock, eng:AngleTowardTarget, eng:CreateProjectileFromUnit, eng:ExpireProjectiles, eng:IgnoreGravity, lua:Kill, eng:ObeyGravity, lua:RemoveInteractBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, lua:SetupUnit, eng:SpawnUnit (EncounterPresentation.lua:1416) |
| `AttemptUseDoorNemesisTookPresentation` | `RoomPresentation.lua:2692` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `BadgeCannotAffordPresentation` | `BadgePresentation.lua:101` | `-` | via CantAffordPresentation: via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BadgePurchasePresentation` | `BadgePresentation.lua:1` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, lua:FreezePlayerUnit, eng:RemoveInputBlock, lua:UnfreezePlayerUnit (BadgePresentation.lua:1) |
| `BadgeResourceSpendPresentation` | `BadgePresentation.lua:94` | `-` | via PlayInteractAnimation: calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget (InteractPresentation.lua:1) |
| `BankPayoutPresentation` | `EventPresentation.lua:3750` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BathHouseEndPresentation` | `HubPresentation.lua:1115` | `NotifyOnAnimationTimeRemaining,waitUntil` | via TeleportToConversationStartingPoint: calls eng:AngleTowardTarget, eng:Destroy, eng:Teleport (HubPresentation.lua:3221) |
| `BathHouseQuipPresentation` | `HubPresentation.lua:1103` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BathHouseStartPresentation` | `HubPresentation.lua:1044` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:1044) |
| `BecomingCloserErisPresentation` | `HubPresentation.lua:2587` | `-` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:2587) |
| `BecomingCloserErisRepeatablePresentation` | `HubPresentation.lua:2717` | `-` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:2717) |
| `BecomingCloserIcarusPresentation` | `HubPresentation.lua:2435` | `waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:2435) |
| `BecomingCloserIcarusRepeatablePresentation` | `HubPresentation.lua:2533` | `waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:2533) |
| `BecomingCloserMorosPresentation` | `HubPresentation.lua:2028` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BecomingCloserNemesisPresentation` | `HubPresentation.lua:2215` | `waitUntil` | calls eng:AngleTowardTarget, eng:SpawnObstacle, eng:Teleport (HubPresentation.lua:2215) |
| `BecomingCloserNemesisRepeatablePresentation` | `HubPresentation.lua:2336` | `-` | calls eng:AngleTowardTarget, eng:SpawnObstacle, eng:Teleport (HubPresentation.lua:2336) |
| `BecomingCloserPresentation` | `HubPresentation.lua:1945` | `-` | writes CurrentRun.TimePassageOccurred (HubPresentation.lua:1945) |
| `BedroomToChronosSanctumPresentation` | `PresentationBiomeI.lua:1323` | `NotifyOnAnimationTimeRemaining,NotifyWithinDistance,waitUntil` | calls eng:AngleTowardTarget, eng:SetScale, eng:Teleport (PresentationBiomeI.lua:1323) |
| `BiomeDamagePresentation` | `EventPresentation.lua:1105` | `-` | via DisplayPlayerDamageText: calls eng:Shift, eng:SpawnObstacle (EventPresentation.lua:326) |
| `BiomeMapPresentation` | `BiomeMapPresentation.lua:1` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes GameState.BiomeMapRecord (BiomeMapPresentation.lua:1) |
| `BiomeQBossExitPresentation` | `PresentationBiomeQ.lua:1111` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:SetUnitProperty, lua:ToggleCombatControl (PresentationBiomeQ.lua:1111) |
| `BiomeQLeaveRoomPresentation` | `PresentationBiomeQ.lua:1031` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, eng:SpawnObstacle, lua:ToggleCombatControl (PresentationBiomeQ.lua:1031) |
| `BiomeTimeCheckpointPresentation` | `RoomPresentation.lua:2416` | `-` | calls eng:Destroy, eng:Move (RoomPresentation.lua:2416) |
| `BiomeTimerAboutToExpirePresentation` | `EventPresentation.lua:1013` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `BiomeTimerExpiredPresentation` | `EventPresentation.lua:1060` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BlockAttackPresentation` | `CombatPresentation.lua:1714` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BlockDeathCanceledPresentation` | `CombatPresentation.lua:1082` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BlockedDamageInvulnerablePresentation` | `CombatPresentation.lua:3377` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `BlockedKeepsakePresentation` | `EventPresentation.lua:884` | `-` | via CheckCountInWindow: writes SessionState.GlobalCounts (UtilityLogic.lua:875) |
| `BloodDropUsePresentation` | `InteractPresentation.lua:472` | `-` | calls eng:Move (InteractPresentation.lua:472) |
| `BonusHealthAndManaPresentation` | `EventPresentation.lua:2973` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BonusManaPresentation` | `EventPresentation.lua:2982` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BoonGrantedPresentation` | `EventPresentation.lua:1663` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BoonInteractPresentation` | `RoomPresentation.lua:1942` | `-` | calls eng:SpawnObstacle (RoomPresentation.lua:1942) |
| `BoonManaReserveShrineUpgradePresentation` | `ShrinePresentation.lua:707` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BossChillKillPresentation` | `CombatPresentation.lua:2576` | `-` | calls lua:AddSimSpeedChange, eng:Destroy, lua:RemoveSimSpeedChange, eng:SpawnObstacle (CombatPresentation.lua:2576) |
| `BossIntro` | `EncounterLogic.lua:1824` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | writes CurrentRun.CurrentRoom, SessionMapState.BlockInfoBanners (EncounterLogic.lua:1824) |
| `BossResistChillKillPresentation` | `CombatPresentation.lua:2562` | `-` | calls lua:AddSimSpeedChange, eng:Destroy, lua:RemoveSimSpeedChange, eng:SpawnObstacle (CombatPresentation.lua:2562) |
| `BossShieldTriggeredPresentation` | `EventPresentation.lua:2839` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `BouldyBlessingPresentation` | `EventPresentation.lua:3384` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `BouldyHitPresentation` | `RoomPresentation.lua:2932` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BountyBoardIneligiblePresentation` | `BountyPresentation.lua:95` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BountyBoardOpenedPresentation` | `BountyPresentation.lua:83` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `BountyBoardUnlockedFirstPresentation` | `HubPresentation.lua:4998` | `-` | calls eng:AddInputBlock, eng:Move, eng:RemoveInputBlock (HubPresentation.lua:4998) |
| `BountyPackagePreRunStartPresentation` | `BountyPresentation.lua:100` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:SetScale (BountyPresentation.lua:100) |
| `CannotOpenCodexPresentation` | `CodexPresentation.lua:64` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `CannotRerollPanelPresentation` | `EventPresentation.lua:928` | `-` | via CheckCountInWindow: writes SessionState.GlobalCounts (UtilityLogic.lua:875) |
| `CannotRerollPresentation` | `RoomPresentation.lua:2187` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CannotUseDoorPresentation` | `EventPresentation.lua:775` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `CannotUseFieldsRewardFinderPresentation` | `EventPresentation.lua:863` | `-` | calls eng:UseableOff, eng:UseableOn (EventPresentation.lua:863) |
| `CannotUseKeepsakeRackPresentation` | `EventPresentation.lua:875` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `CannotUseObjectPresentation` | `EventPresentation.lua:839` | `-` | calls eng:UseableOff, eng:UseableOn (EventPresentation.lua:839) |
| `CannotUseZoomOutPresentation` | `EventPresentation.lua:851` | `-` | calls eng:UseableOff, eng:UseableOn (EventPresentation.lua:851) |
| `CantAffordPresentation` | `EventPresentation.lua:25` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CantPurchasePresentation` | `EventPresentation.lua:56` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CantPurchaseWorldItemPresentation` | `EventPresentation.lua:40` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `CapturePointEncounterEndPresentation` | `EncounterPresentation.lua:718` | `NotifyWithinDistance,waitUntil` | writes CurrentRun.CurrentRoom (EncounterPresentation.lua:718) |
| `CapturePointEncounterStartPresentation` | `EncounterPresentation.lua:696` | `-` | calls eng:Destroy, eng:SetScale (EncounterPresentation.lua:696) |
| `CatFamiliarAlertedPresentation` | `FamiliarPresentation.lua:378` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `CatFamiliarCostumedPresentation` | `FamiliarPresentation.lua:349` | `-` | calls lua:AddInteractBlock, lua:RemoveInteractBlock (FamiliarPresentation.lua:349) |
| `CatFamiliarGiftedPresentation` | `FamiliarPresentation.lua:338` | `-` | calls lua:AddInteractBlock, lua:RemoveInteractBlock (FamiliarPresentation.lua:338) |
| `CatFamiliarPreAttackPresentation` | `FamiliarPresentation.lua:387` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CatFamiliarSpawnPresentation` | `FamiliarPresentation.lua:358` | `-` | calls eng:SetGoalAngle, eng:SetThingProperty (FamiliarPresentation.lua:358) |
| `CatFamiliarTeleportToHeroPresentation` | `FamiliarPresentation.lua:397` | `-` | calls eng:AngleTowardTarget, eng:Teleport (FamiliarPresentation.lua:397) |
| `CauldronAssistCompletePresentation` | `HubPresentation.lua:3950` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CauldronCastingPresentation` | `HubPresentation.lua:3778` | `-` | calls eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (HubPresentation.lua:3778) |
| `CauldronIncantationPresentation` | `GhostAdminPresentation.lua:213` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:UseableOff (GhostAdminPresentation.lua:213) |
| `CauldronResourceSpendPresentation` | `GhostAdminPresentation.lua:177` | `waitUntil` | calls lua:SpendResource (GhostAdminPresentation.lua:177) |
| `CauldronWitchcraftPresentation` | `HubPresentation.lua:3994` | `waitUntil` | writes CurrentRun.CauldronWitchcraftOccurred, CurrentRun.Hero, GameState.CauldronWitchcraftCount, SessionMapState.CauldronWitchcraftOccurring (HubPresentation.lua:3994) |
| `ChallengeEncounterEndPresentation` | `EncounterPresentation.lua:160` | `-` | via EndMusic: writes CurrentRun.CurrentRoom (AudioLogic.lua:404) |
| `ChallengeEncounterStartPresentation` | `EncounterPresentation.lua:114` | `-` | via SurvivalEncounterStartPresentation: calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:625) |
| `ChaosHammerPresentation` | `EventPresentation.lua:1519` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ChaosInteractPresentation` | `RoomPresentation.lua:2863` | `-` | calls eng:SpawnObstacle (RoomPresentation.lua:2863) |
| `ChaosKeepsakeAcquiredPresentation` | `EventPresentation.lua:1676` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ChaosManaDrainPresentation` | `EventPresentation.lua:3503` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ChaosRewardIncreasedPresentation` | `EventPresentation.lua:3497` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ChaosTimerAboutToExpirePresentation` | `EventPresentation.lua:1022` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ChaosTimerExpirePresentation` | `EventPresentation.lua:1042` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ChaosTimerReallyAboutToExpirePresentation` | `EventPresentation.lua:1030` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ChaosTransformationPresentation` | `EventPresentation.lua:1743` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ChariotDeparturePresentation` | `PresentationBiomeI.lua:2191` | `-` | calls eng:AddInputBlock (PresentationBiomeI.lua:2191) |
| `CharybdisTentacleHidePresentation` | `PresentationBiomeG.lua:563` | `-` | calls eng:ClearEffect (PresentationBiomeG.lua:563) |
| `CheckSpellOutOfManaPresentation` | `SpellPresentation.lua:318` | `-` | via WeaponFailedNoManaPresentation: via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ChillApplyPresentation` | `EventPresentation.lua:540` | `-` | calls eng:SetThingProperty (EventPresentation.lua:540) |
| `ChillClearPresentation` | `EventPresentation.lua:553` | `-` | calls eng:SetThingProperty (EventPresentation.lua:553) |
| `ChooseMedeaIntroPresentation` | `PresentationBiomeN.lua:514` | `-` | via MedeaIntroPresentation: calls eng:SetGoalAngle (PresentationBiomeN.lua:523) |
| `ChronosCrouchPresentation` | `FlashbackPresentation.lua:453` | `NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SpawnObstacle (FlashbackPresentation.lua:453) |
| `ChronosGigarosKillPresentation` | `PresentationBiomeI.lua:157` | `-` | calls eng:Destroy, eng:SetGoalAngle, eng:SpawnObstacle, eng:Teleport (PresentationBiomeI.lua:157) |
| `ChronosKillPresentation` | `PresentationBiomeI.lua:11` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnInteractOrControlPressed,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes CurrentRun.CurrentRoom, CurrentRun.Hero (PresentationBiomeI.lua:11) |
| `ChronosPolymorphChallengeEndPresentation` | `EncounterPresentation.lua:735` | `-` | writes SessionMapState.ChronosPolymorphChallengeEndPresentation (EncounterPresentation.lua:735) |
| `ChronosRemainsPresentation` | `PresentationBiomeI.lua:402` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff (PresentationBiomeI.lua:402) |
| `ChronosSanctumExitPresentation` | `PresentationBiomeI.lua:1550` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeI.lua:1550) |
| `ChronosSpecialKillPresentation` | `PresentationBiomeI.lua:211` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:AngleTowardTarget, eng:SetUnitProperty, lua:SetupUnit, eng:SpawnUnit (PresentationBiomeI.lua:211) |
| `ChronosThronePresentation` | `PresentationBiomeI.lua:672` | `-` | calls eng:Destroy (PresentationBiomeI.lua:672) |
| `ChronosTyphonFightHitPresentation` | `CombatPresentation.lua:4500` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `CirceBlessingPostChoicePresentation` | `PresentationBiomeO.lua:356` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls lua:UnlockRoomExits (PresentationBiomeO.lua:356) |
| `CirceRemoveShrinePresentation` | `EventPresentation.lua:3364` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `CleanUpShoutPresentation` | `SpellPresentation.lua:575` | `-` | calls eng:Destroy (SpellPresentation.lua:575) |
| `CloseMetaUpgradeCardScreenPresentation` | `MetaUpgradeCardScreenPresentation.lua:308` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `CodexUnlockPresentation` | `CodexPresentation.lua:1` | `-` | via DisplayInfoToast: calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock (UIPresentation.lua:404) |
| `ConfirmStoryResetPresentation` | `StoryResetLogic.lua:52` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes GameState.PlayedRunOutros (StoryResetLogic.lua:52) |
| `ConsumableUsedPresentation` | `RoomPresentation.lua:2308` | `-` | via PlayInteractAnimation: calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget (InteractPresentation.lua:1) |
| `ContractExitPresentation` | `RoomPresentation.lua:3680` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.Hero (RoomPresentation.lua:3680) |
| `ConvertMetaRewardPresentation` | `EventPresentation.lua:3287` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock (EventPresentation.lua:3287) |
| `CosmeticsShopScreenClosedPresentation` | `CosmeticsPresentation.lua:15` | `-` | calls lua:AddInteractBlock, lua:RemoveInteractBlock (CosmeticsPresentation.lua:15) |
| `CrawlerMiniBossKillPresentation` | `PresentationBiomeG.lua:1` | `NotifyOnInteractOrControlPressed,waitUntil` | calls lua:AddTimerBlock, lua:RemoveTimerBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (PresentationBiomeG.lua:1) |
| `CrowdReactionPresentation` | `EncounterPresentation.lua:421` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `DaggerBlockActivePresentation` | `EventPresentation.lua:2860` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DaggerBlockTriggeredPresentation` | `EventPresentation.lua:2846` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DaggerFinalHitPresentation` | `EventPresentation.lua:2824` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DamagePresentation` | `CombatPresentation.lua:1786` | `-` | via DoUnitHitFlash: writes SessionMapState.SecondaryEffectsThisFrame (CombatPresentation.lua:2199) |
| `DeathAreaAttackFailPresentation` | `HubPresentation.lua:3825` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `DeathAreaRestorationIllustrationPresentation` | `PresentationBiomeI.lua:2048` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:Destroy, eng:Shift (PresentationBiomeI.lua:2048) |
| `DeathAreaRestorationPresentation` | `PresentationBiomeI.lua:1952` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes SessionMapState.BlockCodex (PresentationBiomeI.lua:1952) |
| `DeathAreaRestoredToCreditsPresentation` | `PresentationBiomeI.lua:2198` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeI.lua:2198) |
| `DeathPresentation` | `RoomPresentation.lua:1228` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes CurrentRun.NightmareOccurred, GameState.NightmaresOccurred, SessionMapState.PrevRequiredKillEnemies (RoomPresentation.lua:1228) |
| `DecayingBoostKeepsakeExpiredPresentation` | `EventPresentation.lua:1094` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DeferredCombatPresentation` | `CombatPresentation.lua:1` | `-` | via UpdateHealthBarReal: via UpdateHealthBarIcons: calls eng:Attach, eng:Destroy, eng:SetScale, eng:SpawnObstacle (CombatPresentation.lua:188) |
| `DestroyShipWheelPresentation` | `PresentationBiomeO.lua:972` | `-` | calls eng:Destroy, eng:SpawnObstacle (PresentationBiomeO.lua:972) |
| `DevotionTestPresentation` | `EncounterPresentation.lua:599` | `-` | via DisplayInfoBanner: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `DieHardShadeRevealPresentation` | `RoomPresentation.lua:3747` | `-` | via PlayEmoteSimple: calls eng:AngleTowardTarget (EventPresentation.lua:2296) |
| `DiminishingDodgeExpiredPresentation` | `EventPresentation.lua:1100` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DionysusBathHouseStartPresentation` | `PresentationBiomeP.lua:885` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `DirectionHintPresentation` | `EventPresentation.lua:892` | `-` | calls eng:Destroy, eng:Move, eng:SetAngle, eng:SetScale, eng:SpawnObstacle (EventPresentation.lua:892) |
| `DisplayInfoBanner` | `UIPresentation.lua:1` | `-` | calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `DisplayInfoToast` | `UIPresentation.lua:404` | `-` | calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock (UIPresentation.lua:404) |
| `DoFullSuperPresentation` | `SpellPresentation.lua:457` | `-` | calls eng:ApplyEffect, eng:Move, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:SetScaleX, eng:SpawnObstacle, eng:Teleport (SpellPresentation.lua:457) |
| `DoHadesSpeakingPresentation` | `EncounterPresentation.lua:192` | `-` | calls eng:Destroy, eng:SetScale, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:192) |
| `DoReactionPresentation` | `CombatPresentation.lua:3170` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DoRootApplyPresentation` | `EventPresentation.lua:598` | `-` | calls eng:SetThingProperty (EventPresentation.lua:598) |
| `DoomAppearancePresentation` | `RoomPresentation.lua:1676` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AddToGroup, eng:Halt, lua:PlayTextLines, eng:RemoveFromGroup, eng:RemoveInputBlock, lua:SetupUnit, eng:SpawnUnit (RoomPresentation.lua:1676) |
| `DoorGoldCostumePresentation` | `CostumePresentation.lua:18` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DoorHealKeepsakeExpiredPresentation` | `EventPresentation.lua:1088` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DoubleBoonPresentation` | `EventPresentation.lua:3179` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `DoubleRewardPresentation` | `EventPresentation.lua:3197` | `-` | writes CurrentRun.PoseidonDoubleRewardCount (EventPresentation.lua:3197) |
| `DoubleStrikePresentation` | `CombatPresentation.lua:1287` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `DreamBedPresentation` | `PresentationBiomeI.lua:1061` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeI.lua:1061) |
| `DreamIntroEntrancePresentation` | `DreamRunPresentation.lua:28` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Teleport (DreamRunPresentation.lua:28) |
| `DreamPostBossEntrancePresentation` | `DreamRunPresentation.lua:159` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Teleport (DreamRunPresentation.lua:159) |
| `DreamPostBossExitPresentation` | `DreamRunPresentation.lua:210` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (DreamRunPresentation.lua:210) |
| `DreamRunPreRunStartPresentation` | `DreamRunPresentation.lua:1` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AngleTowardTarget (DreamRunPresentation.lua:1) |
| `DreamRunRoomExitPresentation` | `DreamRunPresentation.lua:125` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:Stop (DreamRunPresentation.lua:125) |
| `EasyModeDisabledPresentation` | `RoomPresentation.lua:1819` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `EasyModeEnabledPresentation` | `RoomPresentation.lua:1800` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `EasyModeLevelUpPresentation` | `RoomPresentation.lua:1755` | `-` | writes GameState.EasyModeHadMaxPresentation (RoomPresentation.lua:1755) |
| `EchoDoubleBoonLevelPresentation` | `EventPresentation.lua:3474` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `EchoLastRunBoonPresentation` | `EventPresentation.lua:3467` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `EchoPostChoicePresentation` | `PresentationBiomeH.lua:338` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls lua:UnlockRoomExits (PresentationBiomeH.lua:338) |
| `ElementalIconsUnlockedPresentation` | `RoomPresentation.lua:2916` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `EliteChallengeSpawnPresentation` | `EncounterPresentation.lua:78` | `-` | calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (EncounterPresentation.lua:78) |
| `EliteEncounterStartPresentation` | `EncounterPresentation.lua:65` | `-` | via SurvivalEncounterStartPresentation: calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:625) |
| `EncounterCostDoorUsedPresentation` | `RoomPresentation.lua:2463` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, lua:FreezePlayerUnit, eng:RemoveInputBlock, lua:UnfreezePlayerUnit (RoomPresentation.lua:2463) |
| `EndBountyRunPresentation` | `BountyPresentation.lua:118` | `-` | writes CurrentRun.ActiveBiomeTimer, CurrentRun.BountyCleared (BountyPresentation.lua:118) |
| `EndDreamRunPresentation` | `DreamRunPresentation.lua:249` | `-` | writes CurrentRun.ActiveBiomeTimer (DreamRunPresentation.lua:249) |
| `EndEarlyAccessPresentation` | `RoomPresentation.lua:1836` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes CurrentRun.ActiveBiomeTimer, CurrentRun.Hero, GameState.PlayedRunOutros (RoomPresentation.lua:1836) |
| `EndPoisonPresentation` | `CombatPresentation.lua:3159` | `-` | writes CurrentRun.Hero (CombatPresentation.lua:3159) |
| `EndTimeSlowPresentation` | `EventPresentation.lua:2610` | `-` | writes SessionState.TimeStopSoundId (EventPresentation.lua:2610) |
| `EndingCreditsPresentation` | `PresentationBiomeI.lua:2346` | `-` | writes SessionMapState.PauseMusicOnPauseScreen, SessionMapState.WrappingMoveSpeed (PresentationBiomeI.lua:2346) |
| `EnemyDodgePresentation` | `CombatPresentation.lua:3056` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `EnsembleFamilyEnterPresentation` | `PresentationBiomeI.lua:2123` | `-` | calls eng:SetGoalAngle, eng:Teleport (PresentationBiomeI.lua:2123) |
| `EnsembleRidersEnterPresentation` | `PresentationBiomeI.lua:2148` | `-` | calls eng:Destroy, eng:SetGoalAngle, eng:Teleport (PresentationBiomeI.lua:2148) |
| `EnterBiomeGRoomPresentation` | `PresentationBiomeG.lua:444` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:SetScale, eng:SpawnObstacle, eng:Teleport (PresentationBiomeG.lua:444) |
| `EnterHubRoomPresentation` | `HubPresentation.lua:7` | `-` | writes CurrentRun.StoredHeroAngle, CurrentRun.StoredHeroLocation (HubPresentation.lua:7) |
| `EntranceFromAnomalyPresentation` | `RoomPresentation.lua:3211` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Teleport (RoomPresentation.lua:3211) |
| `EquipFamiliarPresentation` | `FamiliarPresentation.lua:3` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `EquipMetaUpgradeCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:11` | `-` | via GetCurrentMetaUpgradeCost: writes GameState.MetaUpgradeCostCache (MetaUpgradeCardScreenLogic.lua:763) |
| `EquipPlayerWeaponPresentation` | `CombatPresentation.lua:3457` | `-` | via HideAmmoUI: calls eng:Destroy (HUDLogic.lua:546) |
| `ErisCurseAppliedPresentation` | `ShrinePresentation.lua:527` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Stop, eng:UseableOff (ShrinePresentation.lua:527) |
| `ErisExitPresentation` | `HubPresentation.lua:5392` | `-` | writes CurrentRun.ErisExitedHub (HubPresentation.lua:5392) |
| `ErisFlyByPresentation` | `PresentationBiomeO.lua:1` | `-` | calls eng:AddToGroup, eng:ApplyEffect, eng:ClearEffect, eng:IgnoreGravity, eng:Move, eng:ObeyGravity, eng:RemoveFromGroup, eng:SetScale, eng:SetUnitProperty, eng:Stop, eng:Teleport (PresentationBiomeO.lua:1) |
| `ErisKillPresentation` | `PresentationBiomeO.lua:101` | `NotifyOnInteractOrControlPressed,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeO.lua:101) |
| `ExecutePresentation` | `CombatPresentation.lua:2553` | `-` | calls eng:Destroy, eng:SpawnObstacle (CombatPresentation.lua:2553) |
| `ExitBiomeGRoomPresentation` | `PresentationBiomeG.lua:388` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock, eng:SetThingProperty, eng:Stop, lua:ToggleCombatControl (PresentationBiomeG.lua:388) |
| `ExitDoorUnlockedPresentation` | `RoomPresentation.lua:1080` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ExitToAnomalyPresentation` | `RoomPresentation.lua:2971` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes CurrentRun.Hero (RoomPresentation.lua:2971) |
| `ExorcismFailPresentation` | `HarvestPresentation.lua:705` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ExorcismGhostEmotePresentation` | `HarvestPresentation.lua:805` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ExorcismInputCheckPresentation` | `HarvestPresentation.lua:614` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ExorcismNextMovePresentation` | `HarvestPresentation.lua:571` | `-` | via ExorcismGhostEmotePresentation: via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ExorcismPointChosenPresentation` | `HarvestPresentation.lua:419` | `-` | calls eng:SpawnObstacle (HarvestPresentation.lua:419) |
| `ExorcismStartPresentation` | `HarvestPresentation.lua:510` | `-` | calls eng:AngleTowardTarget, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (HarvestPresentation.lua:510) |
| `ExorcismSuccessPresentation` | `HarvestPresentation.lua:753` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ExtraDoorEncounterStartPresentation` | `EncounterPresentation.lua:1` | `-` | calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:1) |
| `FamiliarCostumePurchasePresentation` | `FamiliarCostumePresentation.lua:103` | `-` | calls eng:AddInputBlock, lua:FreezePlayerUnit, eng:RemoveInputBlock, lua:SpendResource, lua:UnfreezePlayerUnit (FamiliarCostumePresentation.lua:103) |
| `FamiliarCostumeReAddPresentation` | `FamiliarCostumePresentation.lua:159` | `-` | calls eng:AddInputBlock, lua:FreezePlayerUnit, eng:RemoveInputBlock, lua:UnfreezePlayerUnit (FamiliarCostumePresentation.lua:159) |
| `FamiliarCostumeScreenOpenedPresentation` | `FamiliarCostumePresentation.lua:1` | `-` | calls eng:AngleTowardTarget (FamiliarCostumePresentation.lua:1) |
| `FamiliarExorcismStartPresentation` | `HarvestPresentation.lua:464` | `NotifyOnStopped,waitUntil` | calls eng:AngleTowardTarget (HarvestPresentation.lua:464) |
| `FamiliarFishingPresentation` | `HarvestPresentation.lua:1098` | `NotifyOnStopped,waitUntil` | calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveTimerBlock, eng:Teleport (HarvestPresentation.lua:1098) |
| `FamiliarFledPresentation` | `FamiliarPresentation.lua:1001` | `-` | calls eng:Destroy, eng:UseableOff (FamiliarPresentation.lua:1001) |
| `FamiliarHarvestStartPresentation` | `HarvestPresentation.lua:94` | `NotifyOnStopped,waitUntil` | calls eng:AngleTowardTarget, eng:SetUnitProperty, eng:Teleport (HarvestPresentation.lua:94) |
| `FamiliarPickaxeStartPresentation` | `HarvestPresentation.lua:298` | `NotifyWithinDistance,waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HarvestPresentation.lua:298) |
| `FamiliarPointsGiftedPresentation` | `HubPresentation.lua:5835` | `-` | via ResourceGiftedPresentation: calls lua:AddResource (EventPresentation.lua:1960) |
| `FamiliarRecruitBannerPresentation` | `FamiliarPresentation.lua:39` | `-` | calls lua:CheckCodexUnlock (FamiliarPresentation.lua:39) |
| `FamiliarRecruitPresentation` | `FamiliarPresentation.lua:72` | `-` | writes CurrentRun.FamiliarsUnlocked, GameState.FamiliarsUnlocked (FamiliarPresentation.lua:72) |
| `FamiliarRoomExitPresentation` | `FamiliarPresentation.lua:988` | `-` | calls eng:Stop (FamiliarPresentation.lua:988) |
| `FamiliarShopPurchasePostActivatePresentation` | `FamiliarShopPresentation.lua:76` | `-` | calls eng:RemoveInputBlock, lua:UnfreezePlayerUnit (FamiliarShopPresentation.lua:76) |
| `FamiliarShopPurchasePreActivatePresentation` | `FamiliarShopPresentation.lua:40` | `-` | calls eng:AddInputBlock, lua:FreezePlayerUnit (FamiliarShopPresentation.lua:40) |
| `FamiliarShopScreenOpenedPresentation` | `FamiliarShopPresentation.lua:14` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `FamiliarShovelStartPresentation` | `HarvestPresentation.lua:229` | `NotifyOnStopped,waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HarvestPresentation.lua:229) |
| `FamiliarVictoryPresentation` | `FamiliarPresentation.lua:975` | `waitUntil` | via GenericPresentation: calls eng:Activate, eng:AddInputBlock, lua:AddInteractBlock, eng:AddToGroup, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveInteractBlock, eng:SetAngle, eng:SetScale, eng:SetThingProperty, eng:SetUntargetable, eng:UseableOff, eng:UseableOn (EventPresentation.lua:2386) |
| `FamilyRescuePresentation` | `PresentationBiomeI.lua:1838` | `NotifyOnControlPressed,NotifyOnInteract,NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Halt, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SpawnObstacle, eng:Stop (PresentationBiomeI.lua:1838) |
| `FastEnterPresentation` | `RoomPresentation.lua:372` | `-` | calls eng:SetUnitProperty (RoomPresentation.lua:372) |
| `FastExitPresentation` | `RoomPresentation.lua:1021` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, lua:ToggleCombatControl (RoomPresentation.lua:1021) |
| `FatedValidityStatePresentation` | `EventPresentation.lua:3725` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `FieldsEncounterActivatedPresentation` | `PresentationBiomeH.lua:725` | `-` | via FieldsEncounterStartPresentation: calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (PresentationBiomeH.lua:737) |
| `FieldsEncounterEndPresentation` | `PresentationBiomeH.lua:369` | `-` | writes CurrentRun.CurrentRoom (PresentationBiomeH.lua:369) |
| `FieldsEncounterStartPresentation` | `PresentationBiomeH.lua:737` | `-` | calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (PresentationBiomeH.lua:737) |
| `FieldsExitsReadyPresentation` | `PresentationBiomeH.lua:380` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `FieldsLeaveRoomPresentation` | `PresentationBiomeH.lua:702` | `NotifyOnAnimationTimeRemaining,waitUntil` | via LeaveRoomPresentation: calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, lua:ToggleCombatControl (RoomPresentation.lua:945) |
| `FieldsRoomEntrancePresentation` | `PresentationBiomeH.lua:691` | `-` | via RoomEntranceStandard: calls eng:SetUnitProperty (RoomPresentation.lua:323) |
| `FinishedTextLinesPresentation` | `EventPresentation.lua:1408` | `-` | via ResumeMusicianMusic: writes SessionState.AmbientMusicPaused (AudioLogic.lua:296) |
| `FirstPylonHubReturnPresentation` | `PresentationBiomeN.lua:110` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:Activate, eng:AddInputBlock, eng:Move, eng:RemoveInputBlock (PresentationBiomeN.lua:110) |
| `FirstSummonHitPresentation` | `EventPresentation.lua:3648` | `-` | via DoWeaponHitSimulationSlow: via DoWeaponHitSimulationSlowThread: calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (CombatPresentation.lua:2447) |
| `FirstTimeWeaponPickupPresentation` | `EventPresentation.lua:994` | `-` | calls eng:AngleTowardTarget (EventPresentation.lua:994) |
| `FirstUnityBoonPresentation` | `RoomPresentation.lua:2925` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `FishingEndPresentation` | `HarvestPresentation.lua:947` | `-` | writes CurrentRun.FishCaught, CurrentRun.FishingFails, CurrentRun.FishingSuccesses, CurrentRun.FishingSuccessesFamiliar, CurrentRun.FishingSuccessesManual, CurrentRun.Hero, GameState.FishCaught, GameState.FishingFails, GameState.FishingSuccesses, GameState.FishingSuccessesFamiliar, GameState.FishingSuccessesManual (HarvestPresentation.lua:947) |
| `FishingInProgressPresentation` | `HarvestPresentation.lua:918` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `FishingPierEndPresentation` | `HubPresentation.lua:1159` | `NotifyOnAnimationTimeRemaining,waitUntil` | via TeleportToConversationStartingPoint: calls eng:AngleTowardTarget, eng:Destroy, eng:Teleport (HubPresentation.lua:3221) |
| `FishingPierStartPresentation` | `HubPresentation.lua:1133` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:1133) |
| `FishingStartPresentation` | `HarvestPresentation.lua:865` | `-` | calls eng:AngleTowardTarget, eng:Destroy (HarvestPresentation.lua:865) |
| `Flashback03MemoryPresentation` | `FlashbackPresentation.lua:489` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:Destroy, lua:MelBackToBedroomPresentation, eng:RemoveInputBlock, eng:SetUnitProperty (FlashbackPresentation.lua:489) |
| `FloodEncounterStartPresentation` | `PresentationBiomeG.lua:513` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ForceBoonChosenPresentation` | `RewardPresentation.lua:384` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `FortressMainDoorOpenPresentation` | `PresentationBiomeQ.lua:681` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, eng:SpawnObstacle, lua:ToggleCombatControl (PresentationBiomeQ.lua:681) |
| `FountainDamagePresentation` | `RoomPresentation.lua:2303` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `FreezePlayerUnit` | `UILogic.lua:848` | `-` | calls eng:Stop, lua:ToggleCombatControl (UILogic.lua:848) |
| `FrogFamiliarSpawnPresentation` | `FamiliarPresentation.lua:234` | `-` | calls eng:SetGoalAngle (FamiliarPresentation.lua:234) |
| `FrozenPresentation` | `EventPresentation.lua:656` | `-` | calls eng:SetThingProperty (EventPresentation.lua:656) |
| `GameStatScreenClosePresentation` | `GameStatsPresentation.lua:9` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GameStatsScreenOpenPresentation` | `GameStatsPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GameStatsSetActiveColumnPresentation` | `GameStatsPresentation.lua:15` | `-` | calls eng:Move (GameStatsPresentation.lua:15) |
| `GameplayTimerDisabledPresentation` | `RoomPresentation.lua:1832` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GameplayTimerEnabledPresentation` | `RoomPresentation.lua:1828` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GardenBonusSeedPresentation` | `GardenPresentation.lua:159` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GardenHarvestStartPresentation` | `GardenPresentation.lua:126` | `-` | calls eng:AngleTowardTarget (GardenPresentation.lua:126) |
| `GardenPlantSeedPresentation` | `GardenPresentation.lua:1` | `-` | calls eng:AngleTowardTarget (GardenPresentation.lua:1) |
| `GenericBossKillPresentation` | `CombatPresentation.lua:2590` | `NotifyOnInteractOrControlPressed,waitUntil` | writes CurrentRun.CurrentRoom (CombatPresentation.lua:2590) |
| `GenericInfoPresentation` | `UIPresentation.lua:611` | `waitUntil` | calls eng:OpenMenu (UIPresentation.lua:611) |
| `GenericPresentation` | `EventPresentation.lua:2386` | `waitUntil` | calls eng:Activate, eng:AddInputBlock, lua:AddInteractBlock, eng:AddToGroup, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveInteractBlock, eng:SetAngle, eng:SetScale, eng:SetThingProperty, eng:SetUntargetable, eng:UseableOff, eng:UseableOn (EventPresentation.lua:2386) |
| `GenericScreenCloseFinishedPresentation` | `UIPresentation.lua:589` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GenericScreenClosePresentation` | `UIPresentation.lua:578` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GenericScreenOpenEndPresentation` | `UIPresentation.lua:565` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GenericScreenOpenStartPresentation` | `UIPresentation.lua:544` | `waitUntil` | calls eng:AngleTowardTarget (UIPresentation.lua:544) |
| `GhostAdminScreenClosedPresentation` | `GhostAdminPresentation.lua:65` | `-` | writes SessionMapState.CauldronBackgroundIllustration (GhostAdminPresentation.lua:65) |
| `GhostAdminScreenRevealNewItemsPresentation` | `GhostAdminPresentation.lua:9` | `-` | writes CurrentRun.WorldUpgradesRevealed, GameState.WorldUpgradesRevealed (GhostAdminPresentation.lua:9) |
| `GhostAdminUpdateScrollbarPresentation` | `GhostAdminPresentation.lua:98` | `-` | calls eng:Move, eng:UseableOff, eng:UseableOn (GhostAdminPresentation.lua:98) |
| `GhostFollowerGainAggroPresentation` | `HubPresentation.lua:4338` | `-` | calls eng:AngleTowardTarget (HubPresentation.lua:4338) |
| `GhostFollowerLoseAggroPresentation` | `HubPresentation.lua:4356` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `GhostRecruitSpecialInteractPresentation` | `InteractPresentation.lua:420` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff, eng:UseableOn (InteractPresentation.lua:420) |
| `GhostWallCollidePresentation` | `PresentationBiomeH.lua:295` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `GiftActivityFishingStartPresentation` | `HarvestPresentation.lua:842` | `-` | calls eng:Activate (HarvestPresentation.lua:842) |
| `GiftFamiliarUpgradePresentation` | `FamiliarShopPresentation.lua:1` | `-` | via AngleNPCToHero: calls eng:AngleTowardTarget (EncounterPresentation.lua:567) |
| `GiftPointEpicRefundPresentation` | `EventPresentation.lua:1938` | `-` | calls lua:AddResource (EventPresentation.lua:1938) |
| `GiftPointRareRefundPresentation` | `EventPresentation.lua:1930` | `-` | calls lua:AddResource (EventPresentation.lua:1930) |
| `GiftPointRefundPresentation` | `EventPresentation.lua:1922` | `-` | calls lua:AddResource (EventPresentation.lua:1922) |
| `GoSomeplaceStartPresentation` | `HubPresentation.lua:1671` | `-` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:1671) |
| `GoldifyPresentation` | `EventPresentation.lua:3951` | `-` | writes SessionMapState.GoldifySource (EventPresentation.lua:3951) |
| `GrantedLowHealthBonusBuffStatePresentation` | `EventPresentation.lua:3696` | `-` | via LowHealthBonusBuffStatePresentation: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HUDTraitAddedPresentation` | `UIPresentation.lua:632` | `-` | via HUDHideTrait: calls eng:UseableOff (HUDLogic.lua:1813) |
| `HadesKeepsakeAcquiredPresentation` | `EventPresentation.lua:1711` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HadesPreDamagePresentation` | `EventPresentation.lua:2800` | `-` | calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (EventPresentation.lua:2800) |
| `HadesSpeakingPresentation` | `EncounterPresentation.lua:184` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `HammerKeepsakeAcquiredPresentation` | `EventPresentation.lua:1685` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HammerKeepsakeLostPresentation` | `EventPresentation.lua:1706` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HarvestBlockedPresentation` | `HarvestPresentation.lua:1` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HarvestNoToolPresentation` | `HarvestPresentation.lua:7` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HarvestPointAvailablePresentation` | `RoomPresentation.lua:2356` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HarvestStartPresentation` | `HarvestPresentation.lua:19` | `-` | calls eng:AngleTowardTarget (HarvestPresentation.lua:19) |
| `HecateDarkSideTransformPresentation` | `PresentationBiomeF.lua:374` | `-` | calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (PresentationBiomeF.lua:374) |
| `HecateKidnappingEntrancePresentation` | `PresentationBiomeF.lua:436` | `-` | calls eng:SetUntargetable (PresentationBiomeF.lua:436) |
| `HecateKidnappingExitPresentation` | `PresentationBiomeF.lua:444` | `-` | calls eng:AddInputBlock, lua:AddTimerBlock, eng:Destroy, eng:RemoveInputBlock (PresentationBiomeF.lua:444) |
| `HecateKillPresentation` | `PresentationBiomeF.lua:76` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnInteractOrControlPressed,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeF.lua:76) |
| `HecateMissingPresentation` | `PresentationBiomeF.lua:475` | `-` | calls lua:AddTimerBlock (PresentationBiomeF.lua:475) |
| `HeraManaRestorePresentation` | `CombatPresentation.lua:1189` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HeraTraitRarityPresentation` | `EventPresentation.lua:1502` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HeraclesBountySpawnPresentation` | `EncounterPresentation.lua:1979` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HeraclesEncounterEndPresentation` | `EncounterPresentation.lua:1275` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `HeraclesEncounterStartPresentation` | `EncounterPresentation.lua:1259` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `HeraclesKillPresentation` | `PresentationBiomeP.lua:214` | `-` | calls eng:Stop (PresentationBiomeP.lua:214) |
| `HeraclesObjectiveResultPresentation` | `EncounterPresentation.lua:1283` | `-` | via MarkObjectiveComplete: writes CurrentRun.ObjectivesCompleted, GameState.ObjectivesCompleted (ObjectiveLogic.lua:274) |
| `HeraclesRequiredKillPresentation` | `EncounterPresentation.lua:1388` | `-` | via FlyTextToUI: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SpawnObstacle (ResourcePresentation.lua:318) |
| `HeraclesSpawnPresentation` | `EncounterPresentation.lua:1146` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, lua:Kill, eng:ObeyGravity, lua:PlayTextLines, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:Teleport (EncounterPresentation.lua:1146) |
| `HermesWipePresentation` | `SurfaceShopPresentation.lua:25` | `-` | calls eng:Destroy, eng:Move, eng:SetScaleX, eng:SpawnObstacle, eng:Teleport (SurfaceShopPresentation.lua:25) |
| `HeroDamageLowHealthPresentation` | `EventPresentation.lua:435` | `-` | via HeroLowHealthBarPulseThread: writes SessionMapState.LowHealthBarPulsing (EventPresentation.lua:460) |
| `HeroDamagePresentation` | `EventPresentation.lua:147` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HeroShopDeliveryPresentation` | `EventPresentation.lua:498` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HeroTraitTransformPresentation` | `EventPresentation.lua:485` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HideCombatUI` | `HUDLogic.lua:114` | `-` | via HideAmmoUI: calls eng:Destroy (HUDLogic.lua:546) |
| `HideDoomContextArtPresentation` | `RoomPresentation.lua:1744` | `-` | calls eng:Destroy (RoomPresentation.lua:1744) |
| `HighHealthCombatTextPresentation` | `CombatPresentation.lua:1181` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HighRollHitPresentation` | `CombatPresentation.lua:4487` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `HitByMiasmaPresentation` | `RoomPresentation.lua:3563` | `-` | calls eng:SpawnObstacle (RoomPresentation.lua:3563) |
| `HitInvulnerablePresentation` | `CombatPresentation.lua:3014` | `-` | calls eng:ExpireProjectiles (CombatPresentation.lua:3014) |
| `HoundFamiliarSpawnPresentation` | `FamiliarPresentation.lua:664` | `-` | calls eng:SetGoalAngle (FamiliarPresentation.lua:664) |
| `HouseFrontDoorUsedPresentation` | `PresentationBiomeI.lua:937` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Stop, lua:UnlockRoomExits, eng:UseableOff (PresentationBiomeI.lua:937) |
| `HubEastSideEnterPresentation` | `HubPresentation.lua:3376` | `-` | writes SessionMapState.OnWestSide (HubPresentation.lua:3376) |
| `HubPostBountyStartPresentation` | `HubPresentation.lua:292` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetConfigOption, eng:Teleport (HubPresentation.lua:292) |
| `HubPostCreditsStartPresentation` | `HubPresentation.lua:5558` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | writes GameState.ResourcesInEscrow (HubPresentation.lua:5558) |
| `HubPostDreamStartPresentation` | `HubPresentation.lua:370` | `-` | writes GameState.CompletedDreamRunsCache (HubPresentation.lua:370) |
| `HubPostStoryResetStartPresentation` | `HubPresentation.lua:5681` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SetUnitProperty, eng:Teleport (HubPresentation.lua:5681) |
| `HubWestSideEnterPresentation` | `HubPresentation.lua:3365` | `-` | writes SessionMapState.OnWestSide (HubPresentation.lua:3365) |
| `HuntersMarkApplyPresentation` | `CombatPresentation.lua:4430` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `HypnosDream01EndPresentation` | `HubPresentation.lua:3137` | `-` | writes SessionState.InDreamSequence (HubPresentation.lua:3137) |
| `HypnosDream01StartPresentation` | `HubPresentation.lua:2888` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes SessionState.InDreamSequence (HubPresentation.lua:2888) |
| `HypnosDream02StartPresentation` | `HubPresentation.lua:3003` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:Activate, eng:AngleTowardTarget, eng:Attach, eng:CreateGroup, eng:InsertGroupInFront, eng:SetScale, lua:SetupUnit, eng:SpawnObstacle, eng:Teleport (HubPresentation.lua:3003) |
| `HypnosDream03StartPresentation` | `HubPresentation.lua:3088` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:Activate, eng:AngleTowardTarget, lua:SetupUnit, eng:Teleport (HubPresentation.lua:3088) |
| `HypnosExitPresentation` | `HubPresentation.lua:5744` | `-` | writes CurrentRun.AnimationState (HubPresentation.lua:5744) |
| `HypnosPointRefundPresentation` | `EventPresentation.lua:1954` | `-` | calls lua:AddResource (EventPresentation.lua:1954) |
| `IcarusAppearancePresentation` | `EncounterPresentation.lua:1066` | `-` | calls eng:AddToGroup, eng:AngleTowardTarget, eng:IgnoreGravity, eng:ObeyGravity, eng:RemoveFromGroup, eng:SetScale, eng:SetUnitProperty (EncounterPresentation.lua:1066) |
| `IcarusExitPresentation` | `EncounterPresentation.lua:980` | `-` | writes CurrentRun.AnimationState (EncounterPresentation.lua:980) |
| `IcarusFlyByPresentation` | `EncounterPresentation.lua:1093` | `-` | calls eng:AddToGroup, eng:IgnoreGravity, eng:Move, eng:ObeyGravity, eng:RemoveFromGroup, eng:SetGoalAngle, eng:SetScale, eng:SetUnitProperty, eng:Stop, eng:Teleport (EncounterPresentation.lua:1093) |
| `IcarusHubExitPresentation` | `HubPresentation.lua:5426` | `-` | writes CurrentRun.IcarusExitedHub (HubPresentation.lua:5426) |
| `IcarusPostChoicePresentation` | `EncounterPresentation.lua:964` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `IcarusPreSpawnPresentation` | `EncounterPresentation.lua:1032` | `-` | writes SessionMapState.IcarusPlayedEncounterStartLines (EncounterPresentation.lua:1032) |
| `InRunFateDisabledPresentation` | `EventPresentation.lua:3736` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `IncreasedHammerRarityPresentation` | `EventPresentation.lua:1590` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `IncreasedTraitLevelPresentation` | `EventPresentation.lua:1486` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `IncreasedTraitRarityPresentation` | `EventPresentation.lua:1579` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `IndestructibleObstacleHitPresentation` | `CombatPresentation.lua:1870` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `InfestedCerberusHorribleRaceConditionForTempPresentation` | `PresentationBiomeH.lua:270` | `-` | calls eng:SetScale, eng:SetThingProperty (PresentationBiomeH.lua:270) |
| `InfestedCerberusKillPresentation` | `PresentationBiomeH.lua:1` | `NotifyOnControlPressed,NotifyOnInteract,NotifyOnInteractOrControlPressed,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeH.lua:1) |
| `InfestedCerberusSetupPresentation` | `PresentationBiomeH.lua:790` | `-` | calls eng:SetGoalAngle (PresentationBiomeH.lua:790) |
| `InteractBlockedByEnemiesPresentation` | `EventPresentation.lua:1299` | `-` | via RepulseFromObject: calls eng:ApplyForce, eng:SetThingProperty (EventPresentation.lua:1117) |
| `InterstitialWaitForInput` | `UIPresentation.lua:352` | `NotifyOnControlPressed,waitUntil` | writes SessionMapState.PlayingInterstitial (UIPresentation.lua:352) |
| `InventoryScreenOpenPresentation` | `ResourcePresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `KeepsakeLevelUpPresentation` | `EventPresentation.lua:510` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `KillPresentation` | `CombatPresentation.lua:3397` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `LastKillPresentation` | `CombatPresentation.lua:2506` | `-` | writes CurrentRun.Hero (CombatPresentation.lua:2506) |
| `LeaveHubRoomPresentation` | `HubPresentation.lua:40` | `waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ClearEffect, eng:RemoveInputBlock, eng:SetUnitProperty, lua:ToggleCombatControl (HubPresentation.lua:40) |
| `LeaveRoomHBossPresentation` | `PresentationBiomeH.lua:512` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (PresentationBiomeH.lua:512) |
| `LeaveRoomHPostBossPresentation` | `PresentationBiomeH.lua:573` | `NotifyOnAnimationTimeRemaining,NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetScale, eng:Stop (PresentationBiomeH.lua:573) |
| `LeaveRoomIPreBoss01Presentation` | `PresentationBiomeI.lua:533` | `waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (PresentationBiomeI.lua:533) |
| `LeaveRoomIPreBoss02Presentation` | `PresentationBiomeI.lua:589` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (PresentationBiomeI.lua:589) |
| `LeaveRoomPresentation` | `RoomPresentation.lua:945` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, lua:ToggleCombatControl (RoomPresentation.lua:945) |
| `LeaveRoomSecretDoorPresentation` | `RoomPresentation.lua:2705` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (RoomPresentation.lua:2705) |
| `LeaveRoomSecretExitDoorPresentation` | `RoomPresentation.lua:2790` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:Destroy, eng:RemoveInputBlock, eng:Stop, lua:ToggleCombatControl (RoomPresentation.lua:2790) |
| `LeaveRoomStartPresentation` | `RoomPresentation.lua:925` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `LegendaryAspectPresentation` | `RoomPresentation.lua:2148` | `-` | calls eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (RoomPresentation.lua:2148) |
| `LockExtraExitsPresentation` | `RoomPresentation.lua:1073` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `LockedSurfaceRunPresentation` | `HubPresentation.lua:3242` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `LootPickupPresentation` | `EventPresentation.lua:1312` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | writes CurrentRun.HadBoughtLootConversation, CurrentRun.HadDuoConversation, SessionMapState.BlockInfoBanners (EventPresentation.lua:1312) |
| `LoungeRevelryPresentation` | `HubPresentation.lua:1562` | `-` | writes CurrentRun.TimePassageOccurred, SessionMapState.BlockInfoBanners (HubPresentation.lua:1562) |
| `LowHealthBonusBuffStatePresentation` | `EventPresentation.lua:3711` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `LowHealthCombatTextPresentation` | `CombatPresentation.lua:1163` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `LowHealthCritKeepsakeExpiredPresentation` | `EventPresentation.lua:1082` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `MagicWordPresentation` | `EventPresentation.lua:2180` | `-` | via PlayInteractAnimation: calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget (InteractPresentation.lua:1) |
| `MailboxPurchaseFailPresentation` | `MailboxPresentation.lua:9` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MailboxPurchaseSuccessPresentation` | `MailboxPresentation.lua:17` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MailboxScreenOpenPresentation` | `MailboxPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MajorQuestCompletedPresentation` | `QuestPresentation.lua:282` | `-` | writes CurrentRun.Hero, SessionMapState.BlockInfoBanners (QuestPresentation.lua:282) |
| `ManaChargeCompletePresentation` | `ManaPresentation.lua:23` | `-` | calls eng:SetWeaponProperty (ManaPresentation.lua:23) |
| `ManaDropUsePresentation` | `InteractPresentation.lua:462` | `-` | calls eng:Move (InteractPresentation.lua:462) |
| `ManaFountainHintPresentation` | `ManaPresentation.lua:104` | `-` | via DirectionHintPresentation: calls eng:Destroy, eng:Move, eng:SetAngle, eng:SetScale, eng:SpawnObstacle (EventPresentation.lua:892) |
| `ManaFountainUsedPresentation` | `RoomPresentation.lua:1100` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ManaRegenPresentation` | `ManaPresentation.lua:1` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `MarketPurchaseFailPresentation` | `MarketPresentation.lua:19` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MarketPurchaseSuccessPresentation` | `MarketPresentation.lua:36` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `MarketScreenClosePresentation` | `MarketPresentation.lua:5` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MarketScreenOpenPresentation` | `MarketPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MarketScreenPurchaseFinishPresentation` | `MarketPresentation.lua:72` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MarketSellAllPresentation` | `MarketPresentation.lua:60` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `MarketSessionCompletePresentation` | `MarketPresentation.lua:10` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `MaxedRelationshipPresentation` | `GiftPresentation.lua:105` | `-` | writes SessionMapState.BlockCodex, SessionMapState.BlockInventory (GiftPresentation.lua:105) |
| `MedeaCursePostChoicePresentation` | `PresentationBiomeN.lua:58` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:AngleTowardTarget, lua:UnlockRoomExits (PresentationBiomeN.lua:58) |
| `MedeaIntroPresentation` | `PresentationBiomeN.lua:523` | `-` | calls eng:SetGoalAngle (PresentationBiomeN.lua:523) |
| `MelBackToBedroomPresentation` | `PresentationBiomeI.lua:1597` | `-` | writes CurrentRun.Hero, SessionState.InFlashback (PresentationBiomeI.lua:1597) |
| `MetaPointRoomRewardPresentation` | `EventPresentation.lua:75` | `-` | via MetaPointRoomRewardPresentationThread: via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `MetaUpgradeCardOverLimitPresentation` | `MetaUpgradeCardScreenPresentation.lua:156` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MetaUpgradeCardScreenOpenPresentation` | `MetaUpgradeCardScreenPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MetaUpgradeCardZoomPresentation` | `MetaUpgradeCardScreenPresentation.lua:227` | `-` | calls eng:Move, eng:SetScale, eng:Teleport (MetaUpgradeCardScreenPresentation.lua:227) |
| `MiasmaClearedPresentation` | `RoomPresentation.lua:3593` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `MirrorOnPresentation` | `PresentationBiomeI.lua:1018` | `-` | calls eng:UseableOn (PresentationBiomeI.lua:1018) |
| `MoneyShieldBlockPresentation` | `EventPresentation.lua:3673` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `MoneyShieldDeactivatedPresentation` | `EventPresentation.lua:3679` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `MouseOverMetaUpgradeLimitPresentation` | `MetaUpgradeCardScreenPresentation.lua:74` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `MoveHeroToRoomPosition` | `RoomPresentation.lua:809` | `NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Halt, eng:Move, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:SetUnitProperty, eng:Stop (RoomPresentation.lua:809) |
| `MultipleEncounterStartPresentation` | `EventPresentation.lua:2648` | `-` | writes CurrentRun.CurrentRoom (EventPresentation.lua:2648) |
| `MusicPlayerClosedPresentation` | `MusicPlayerPresentation.lua:55` | `-` | calls lua:AddInteractBlock, lua:RemoveInteractBlock (MusicPlayerPresentation.lua:55) |
| `MusicPlayerPurchasePostActivatePresentation` | `MusicPlayerPresentation.lua:94` | `-` | calls eng:RemoveInputBlock, lua:UnfreezePlayerUnit (MusicPlayerPresentation.lua:94) |
| `MusicPlayerPurchasePreActivatePresentation` | `MusicPlayerPresentation.lua:72` | `-` | calls eng:AddInputBlock, lua:FreezePlayerUnit, lua:SpendResource (MusicPlayerPresentation.lua:72) |
| `MusicPlayerShufflePresentation` | `MusicPlayerPresentation.lua:171` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NarcissusAdmirersPresentation` | `PresentationBiomeG.lua:196` | `-` | calls eng:SetObstacleProperty (PresentationBiomeG.lua:196) |
| `NarcissusDropPresentation` | `InteractPresentation.lua:445` | `-` | calls eng:SetScale (InteractPresentation.lua:445) |
| `NarcissusPostChoicePresentation` | `PresentationBiomeG.lua:168` | `-` | calls eng:AngleTowardTarget, lua:FreezePlayerUnit, lua:UnfreezePlayerUnit (PresentationBiomeG.lua:168) |
| `NemesisBetPresentation` | `EncounterPresentation.lua:1856` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `NemesisDamageContestCountdownPresentation` | `EventPresentation.lua:3410` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `NemesisDamageContestFailPresentation` | `EventPresentation.lua:3450` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NemesisDamageContestGreatSuccessPresentation` | `EventPresentation.lua:3437` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NemesisDamageContestStartPresentation` | `EventPresentation.lua:3404` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NemesisDamageContestSuccessPresentation` | `EventPresentation.lua:3424` | `-` | calls eng:AngleTowardTarget (EventPresentation.lua:3424) |
| `NemesisEncounterStartPresentation` | `EncounterPresentation.lua:1820` | `-` | via SetupAI: writes SessionMapState.EnemySpawnDelays (RoomLogic.lua:3557) |
| `NemesisFieldsApproachPresentation` | `EncounterPresentation.lua:1764` | `-` | calls eng:AngleTowardTarget (EncounterPresentation.lua:1764) |
| `NemesisInteractionBlockedPresentation` | `InteractPresentation.lua:477` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `NemesisLeaveRoomPresentation` | `RoomPresentation.lua:2628` | `-` | calls eng:SetUnitProperty, eng:Stop (RoomPresentation.lua:2628) |
| `NemesisPostDropPresentation` | `TradePresentation.lua:30` | `-` | via NemesisTeleportExitPresentation: calls eng:IgnoreGravity, eng:SetThingProperty, eng:SetUnitProperty, eng:UseableOff (EncounterPresentation.lua:1882) |
| `NemesisSpawnPresentation` | `EncounterPresentation.lua:1605` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, lua:PlayTextLines, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (EncounterPresentation.lua:1605) |
| `NemesisTakeDamagePostCostPresentation` | `TradePresentation.lua:66` | `-` | calls lua:RemoveSimSpeedChange (TradePresentation.lua:66) |
| `NemesisTakeDamagePreCostPresentation` | `TradePresentation.lua:45` | `-` | calls lua:AddSimSpeedChange, eng:AngleTowardTarget, eng:ApplyForce (TradePresentation.lua:45) |
| `NemesisTeleportExitPresentation` | `EncounterPresentation.lua:1882` | `-` | calls eng:IgnoreGravity, eng:SetThingProperty, eng:SetUnitProperty, eng:UseableOff (EncounterPresentation.lua:1882) |
| `NemesisThemePresentation` | `EncounterPresentation.lua:1733` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NemesisTradePostCostPresentation` | `TradePresentation.lua:18` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `NoSuitSpecialTargetPresentation` | `WeaponPresentation.lua:88` | `-` | writes SessionMapState.ManaIndicatorCustomColor, SessionMapState.ManaIndicatorCustomHSV (WeaponPresentation.lua:88) |
| `NyxBuffStartPresentation` | `WeaponPresentation.lua:121` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `NyxExitPresentation` | `HubPresentation.lua:5455` | `-` | writes CurrentRun.AnimationState (HubPresentation.lua:5455) |
| `NyxFarewellPresentation` | `PresentationBiomeI.lua:2109` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `OlympusChronosPortalExitPresentation` | `PresentationBiomeP.lua:379` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeP.lua:379) |
| `OlympusEagleFirstSpawnPresentation` | `PresentationBiomeP.lua:848` | `-` | writes GameState.IntroducedEagle (PresentationBiomeP.lua:848) |
| `OlympusEagleSpawnPresentation` | `PresentationBiomeP.lua:802` | `-` | calls eng:AddToGroup, eng:AngleTowardTarget, eng:Halt, eng:IgnoreGravity, eng:Move, eng:ObeyGravity, eng:RemoveFromGroup, eng:SetGoalAngle, eng:SetScale, eng:Stop, eng:Teleport (PresentationBiomeP.lua:802) |
| `OlympusSkyEntrancePresentation` | `RoomPresentation.lua:3307` | `NotifyOnControlPressed,waitUntil` | writes GameState.SkyEntranceInputSuccess, GameState.SkyEntranceIntroduced, SessionMapState.SkyEntranceInProgress (RoomPresentation.lua:3307) |
| `OlympusSkyExitPresentation` | `PresentationBiomeP.lua:287` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeP.lua:287) |
| `OlympusTremorPresentation` | `PresentationBiomeP.lua:248` | `-` | calls eng:Destroy, eng:Move, eng:SpawnObstacle (PresentationBiomeP.lua:248) |
| `OnInvisStartPresentation` | `CombatPresentation.lua:3069` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `OncePerRunTentExitPresentation` | `HubPresentation.lua:3354` | `-` | calls lua:CheckCodexUnlock (HubPresentation.lua:3354) |
| `OpenShrineScreenPostPresentation` | `ShrinePresentation.lua:16` | `-` | via UnzeroMouseTether: calls eng:SetConfigOption (UILogic.lua:822) |
| `OpenShrineScreenPrePresentation` | `ShrinePresentation.lua:1` | `-` | via PlayInteractAnimation: calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget (InteractPresentation.lua:1) |
| `OpenSpellScreenPresentation` | `RoomPresentation.lua:2096` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PackagedBountyEarnedPresentation` | `BountyPresentation.lua:1` | `-` | writes CurrentRun.Hero (BountyPresentation.lua:1) |
| `ParryAttackPresentation` | `CombatPresentation.lua:1656` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `PartnersChattingPresentation` | `EventPresentation.lua:1871` | `-` | calls eng:Destroy, eng:SpawnObstacle (EventPresentation.lua:1871) |
| `PerfectClearEncounterEndPresentation` | `EncounterPresentation.lua:56` | `-` | via EndMusic: writes CurrentRun.CurrentRoom (AudioLogic.lua:404) |
| `PerfectClearEncounterStartPresentation` | `EncounterPresentation.lua:42` | `-` | via SurvivalEncounterStartPresentation: calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:625) |
| `PerfectClearObjectiveFailedPresentation` | `CombatPresentation.lua:1196` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PermafyShopItemPresentation` | `EventPresentation.lua:3168` | `-` | calls eng:SpawnObstacle (EventPresentation.lua:3168) |
| `PickaxeDepositDestroyedPresentation` | `HarvestPresentation.lua:397` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PickaxeStartPresentation` | `HarvestPresentation.lua:366` | `-` | calls eng:AngleTowardTarget (HarvestPresentation.lua:366) |
| `PickupWeaponKitInteractPresentation` | `InteractPresentation.lua:31` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget (InteractPresentation.lua:31) |
| `PlantAdmirePresentation` | `InteractPresentation.lua:405` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock (InteractPresentation.lua:405) |
| `PlayerArmorBreakPresentation` | `EventPresentation.lua:2920` | `-` | calls eng:Attach, eng:Move, eng:SetThingProperty, eng:SpawnObstacle (EventPresentation.lua:2920) |
| `PlayerDodgePresentation` | `CombatPresentation.lua:2035` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `PlayerLastStandHealingPresentation` | `CombatPresentation.lua:833` | `-` | writes CurrentRun.Hero (CombatPresentation.lua:833) |
| `PlayerLastStandPresentationEnd` | `CombatPresentation.lua:743` | `-` | writes CurrentRun.Hero (CombatPresentation.lua:743) |
| `PlayerLastStandPresentationStart` | `CombatPresentation.lua:693` | `-` | calls lua:AddSimSpeedChange, eng:AddToGroup, eng:RemoveFromGroup, eng:SpawnObstacle (CombatPresentation.lua:693) |
| `PlayerMissPresentation` | `CombatPresentation.lua:2043` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `PlayerReceivedGiftPresentation` | `GiftPresentation.lua:186` | `-` | via DisplayInfoBanner: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `PolecatFamiliarBurrowPresentation` | `FamiliarPresentation.lua:866` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `PolecatFamiliarGuardEndPresentation` | `FamiliarPresentation.lua:839` | `-` | calls eng:AddToGroup, lua:GameplaySetElapsedTimeMultiplier, eng:RemoveFromGroup, eng:SetScale (FamiliarPresentation.lua:839) |
| `PolecatFamiliarGuardPresentation` | `FamiliarPresentation.lua:797` | `-` | calls eng:AddToGroup, lua:GameplaySetElapsedTimeMultiplier, eng:RemoveFromGroup, eng:SetGoalAngle, eng:SetScale (FamiliarPresentation.lua:797) |
| `PolecatFamiliarSpawnPresentation` | `FamiliarPresentation.lua:764` | `-` | calls eng:SetGoalAngle (FamiliarPresentation.lua:764) |
| `PolecatFamiliarVictoryPresentation` | `FamiliarPresentation.lua:780` | `-` | calls eng:AngleTowardTarget (FamiliarPresentation.lua:780) |
| `PolymorphApplyPresentation` | `CombatPresentation.lua:3936` | `-` | calls eng:Attach, eng:EndRamWeapons, eng:SetLifeProperty, eng:SetScale, eng:SetThingProperty, eng:SetUnitProperty, eng:SetWeaponProperty, eng:Unattach (CombatPresentation.lua:3936) |
| `PolymorphClearPresentation` | `CombatPresentation.lua:4101` | `-` | calls eng:Attach, eng:SetLifeProperty, eng:SetScale, eng:SetThingProperty, eng:SetUnitProperty, eng:SetWeaponProperty, eng:Unattach (CombatPresentation.lua:4101) |
| `PolyphemusBoulderIncomingPresentation` | `PresentationBiomeN.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PolyphemusInterruptWeaponPresentation` | `PresentationBiomeN.lua:47` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `PolyphemusPlayerGrabApplyPresentation` | `PresentationBiomeN.lua:5` | `-` | calls eng:AddInputBlock (PresentationBiomeN.lua:5) |
| `PolyphemusPlayerGrabClearPresentation` | `PresentationBiomeN.lua:32` | `-` | calls eng:ApplyForce, eng:RemoveInputBlock (PresentationBiomeN.lua:32) |
| `PoseidonSprintBallDetachPresentation` | `EventPresentation.lua:3660` | `-` | calls eng:SpawnObstacle (EventPresentation.lua:3660) |
| `PostActivateCosmeticPresentation` | `CosmeticsPresentation.lua:79` | `-` | calls eng:AngleTowardTarget, eng:RemoveInputBlock, lua:UnfreezePlayerUnit (CosmeticsPresentation.lua:79) |
| `PostActivateCriticalItemPresentation` | `GhostAdminPresentation.lua:306` | `-` | calls eng:RemoveInputBlock, lua:UnfreezePlayerUnit (GhostAdminPresentation.lua:306) |
| `PostEnemyKillPresentation` | `CombatPresentation.lua:1228` | `-` | via RemoveEnemyUI: via RemoveEnemyHealthBar: calls eng:Destroy, eng:SetScaleX, eng:SetScaleY (CombatPresentation.lua:517) |
| `PostEpiloguePresentation` | `EventPresentation.lua:3837` | `-` | writes GameState.PlayedQuestInterstitials (EventPresentation.lua:3837) |
| `PostRerollPresentation` | `RoomPresentation.lua:2243` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PostRevealTavernaPresentation` | `HubPresentation.lua:4536` | `-` | via PlayEmoteSimple: calls eng:AngleTowardTarget (EventPresentation.lua:2296) |
| `PotionClearCastPresentation` | `EventPresentation.lua:2988` | `-` | via DrainClearCastMeter: calls eng:Attach, eng:Destroy, eng:SetScale, eng:SpawnObstacle (EventPresentation.lua:3035) |
| `PreActivateCosmeticPresentation` | `CosmeticsPresentation.lua:30` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, lua:FreezePlayerUnit, lua:SpendResource (CosmeticsPresentation.lua:30) |
| `PreActivateCriticalItemBackgroundPresentation` | `GhostAdminPresentation.lua:130` | `-` | writes SessionMapState.CauldronBackgroundIllustration (GhostAdminPresentation.lua:130) |
| `PreActivateCriticalItemPresentation` | `GhostAdminPresentation.lua:138` | `NotifyOnAnimationTimeRemaining,waitUntil` | via CauldronIncantationPresentation: calls eng:UseableOff (GhostAdminPresentation.lua:213) |
| `PreDamagePresentation` | `EventPresentation.lua:2783` | `-` | via DisplayDamageText: writes SessionMapState.LastDoubleDamageCoalesceTime (CombatPresentation.lua:1302) |
| `PreOpenWeaponUpgradeScreenPresentation` | `HubPresentation.lua:3675` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock (HubPresentation.lua:3675) |
| `PreRerollPanelPresentation` | `EventPresentation.lua:936` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `PreRerollPresentation` | `RoomPresentation.lua:2194` | `-` | via PlayInteractAnimation: calls eng:AddInputBlock, lua:AddTimerBlock, eng:AngleTowardTarget (InteractPresentation.lua:1) |
| `PreRunBacktrackHintPresentation` | `HubPresentation.lua:5484` | `-` | writes SessionState.PreRunBacktrackHintTrigger (HubPresentation.lua:5484) |
| `PreRunCameraPresentation` | `HubPresentation.lua:4862` | `-` | writes SessionMapState.SkipBountyReviveVoiceLines (HubPresentation.lua:4862) |
| `PrometheusForesightPresentation` | `PresentationBiomeP.lua:96` | `-` | calls lua:AddSimSpeedChange, lua:RemoveSimSpeedChange (PresentationBiomeP.lua:96) |
| `PrometheusKillPresentation` | `PresentationBiomeP.lua:134` | `NotifyOnControlPressed,NotifyOnInteract,NotifyOnInteractOrControlPressed,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeP.lua:134) |
| `PrometheusMemoryIntroPresentation` | `PresentationBiomeP.lua:610` | `NotifyWithinDistance,waitUntil` | writes CurrentRun.CurrentRoom (PresentationBiomeP.lua:610) |
| `PrometheusMemoryOutroPresentation` | `PresentationBiomeP.lua:668` | `NotifyWithinDistance,waitUntil` | calls eng:AddToGroup, eng:AngleTowardTarget, eng:Halt, eng:Move, eng:ObeyGravity, eng:RemoveFromGroup, eng:SetScale, eng:SetTargetable, eng:SetUnitProperty, eng:Stop (PresentationBiomeP.lua:668) |
| `PrometheusSummonPresentation` | `PresentationBiomeP.lua:737` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | calls eng:Destroy, eng:IgnoreGravity, eng:Move, eng:SetGoalAngle, eng:SetScale, eng:SetUnitProperty, lua:SetupUnit, eng:SpawnUnit (PresentationBiomeP.lua:737) |
| `QIntroEntrancePresentation` | `RoomPresentation.lua:3474` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:CreateProjectileFromUnit, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:SetUnitProperty, eng:Teleport (RoomPresentation.lua:3474) |
| `QuestAddedPresentation` | `QuestPresentation.lua:165` | `-` | calls eng:Destroy (QuestPresentation.lua:165) |
| `QuestCashedOutPresentation` | `QuestPresentation.lua:349` | `waitUntil` | via QuestLogPlayInterstitial: writes GameState.PlayedQuestInterstitials (QuestPresentation.lua:400) |
| `QuestCompletedPresentation` | `QuestPresentation.lua:243` | `-` | calls eng:Destroy (QuestPresentation.lua:243) |
| `QuestLogOpenFinishPresentation` | `QuestPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `QuestUpdatedPresentation` | `QuestPresentation.lua:208` | `-` | calls eng:Destroy (QuestPresentation.lua:208) |
| `RaiseDeadPresentation` | `EventPresentation.lua:2965` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RandomStoreItemPresentation` | `EventPresentation.lua:1554` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RangedFailedNoAmmoPresentation` | `EventPresentation.lua:84` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `RavenFamiliarDropEnterPresentation` | `FamiliarPresentation.lua:550` | `-` | calls eng:AngleTowardTarget, eng:Teleport (FamiliarPresentation.lua:550) |
| `RavenFamiliarRoomExitPresentation` | `FamiliarPresentation.lua:592` | `-` | via RavenFamiliarStopAI: calls lua:RemoveInteractBlock, eng:Stop (FamiliarLogic.lua:691) |
| `RavenFamiliarSpawnPresentation` | `FamiliarPresentation.lua:519` | `NotifyOutsideDistance,waitUntil` | calls eng:SetGoalAngle, eng:SetThingProperty (FamiliarPresentation.lua:519) |
| `RavenFamiliarVictoryPresentation` | `FamiliarPresentation.lua:608` | `-` | calls eng:AngleTowardTarget (FamiliarPresentation.lua:608) |
| `ReattachCameraOnInput` | `RoomPresentation.lua:799` | `NotifyOnPlayerInput,waitUntil` | via UnzeroMouseTether: calls eng:SetConfigOption (UILogic.lua:822) |
| `ReceivedGiftPresentation` | `GiftPresentation.lua:156` | `-` | calls eng:AngleTowardTarget (GiftPresentation.lua:156) |
| `RefundKeepsakeExpiredPresentation` | `EventPresentation.lua:1076` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RelationshipAdvancedPresentation` | `GiftPresentation.lua:1` | `-` | writes CurrentRun.Hero, CurrentRun.RelationshipsAdvanced, SessionMapState.BlockInfoBanners (GiftPresentation.lua:1) |
| `RemoveReadiedMassiveAttackPresentation` | `EventPresentation.lua:2909` | `-` | writes SessionMapState.ReadiedMassiveAttacks (EventPresentation.lua:2909) |
| `ResourceGainNewTotalPresentation` | `ResourcePresentation.lua:396` | `-` | calls eng:Destroy (ResourcePresentation.lua:396) |
| `ResourceGainPresentation` | `ResourcePresentation.lua:459` | `-` | via FlyTextToUI: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SpawnObstacle (ResourcePresentation.lua:318) |
| `ResourceGiftedInEventPresentation` | `EventPresentation.lua:1972` | `-` | calls lua:AddResource (EventPresentation.lua:1972) |
| `ResourceGiftedPresentation` | `EventPresentation.lua:1960` | `-` | calls lua:AddResource (EventPresentation.lua:1960) |
| `ResourceSpendPresentation` | `ResourcePresentation.lua:487` | `-` | via PopOverheadText: calls eng:Destroy, eng:Move, eng:SpawnObstacle (EventPresentation.lua:1172) |
| `RespawnEggRespawnPresentation` | `ShrinePresentation.lua:509` | `-` | calls eng:SetScale (ShrinePresentation.lua:509) |
| `RestoreUnlockRoomExitsPresentation` | `RoomPresentation.lua:110` | `-` | via GatherRoomPresentationObjects: writes CurrentRun.NextHeroEndPoint, CurrentRun.NextHeroStartPoint (RoomPresentation.lua:1122) |
| `RevealBathHousePresentation` | `HubPresentation.lua:4584` | `-` | via ClearMapBlockers: calls eng:Destroy (DeathLoopLogic.lua:624) |
| `RevealFishingPointPresentation` | `HubPresentation.lua:4577` | `-` | via ClearMapBlockers: calls eng:Destroy (DeathLoopLogic.lua:624) |
| `RevealMetaUpgradeCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:126` | `-` | via MetaUpgradeCardRevealComplete: via MetaupgradeUpdateCardZoom: calls eng:AddToGroup, eng:Move, eng:RemoveFromGroup, eng:SetScale (MetaUpgradeCardScreenLogic.lua:907) |
| `RevealTavernaPresentation` | `HubPresentation.lua:4529` | `-` | via ClearMapBlockers: calls eng:Destroy (DeathLoopLogic.lua:624) |
| `RoomEntranceBoss` | `RoomPresentation.lua:405` | `waitUntil` | calls eng:AngleTowardTarget (RoomPresentation.lua:405) |
| `RoomEntranceBoss02BiomeG` | `PresentationBiomeG.lua:369` | `waitUntil` | via RoomEntranceBoss02TentaclePresentation: calls eng:AngleTowardTarget (PresentationBiomeG.lua:374) |
| `RoomEntranceBoss02TentaclePresentation` | `PresentationBiomeG.lua:374` | `-` | calls eng:AngleTowardTarget (PresentationBiomeG.lua:374) |
| `RoomEntranceBossBiomeG` | `PresentationBiomeG.lua:310` | `waitUntil` | calls eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:SetScale, eng:SpawnObstacle, eng:Teleport (PresentationBiomeG.lua:310) |
| `RoomEntranceBossFields` | `PresentationBiomeH.lua:490` | `waitUntil` | calls eng:UseableOff (PresentationBiomeH.lua:490) |
| `RoomEntranceBossPrometheus` | `PresentationBiomeP.lua:2` | `waitUntil` | via MoveHeroToRoomPosition: calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Halt, eng:Move, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:SetUnitProperty, eng:Stop (RoomPresentation.lua:809) |
| `RoomEntranceBossShips` | `PresentationBiomeO.lua:546` | `waitUntil` | calls eng:SetGoalAngle, eng:Teleport (PresentationBiomeO.lua:546) |
| `RoomEntranceBossTwins` | `PresentationBiomeQ.lua:2333` | `waitUntil` | calls eng:AngleTowardTarget (PresentationBiomeQ.lua:2333) |
| `RoomEntranceBountyStart` | `RoomPresentation.lua:207` | `-` | calls eng:AngleTowardTarget, eng:SetGoalAngle, eng:Teleport (RoomPresentation.lua:207) |
| `RoomEntranceCBossPresentation` | `RoomPresentation.lua:3614` | `waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:Destroy, eng:RemoveInputBlock, eng:SetScale, eng:SpawnObstacle, eng:Teleport (RoomPresentation.lua:3614) |
| `RoomEntranceCharybdis` | `PresentationBiomeO.lua:623` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetTargetable, eng:SetUntargetable (PresentationBiomeO.lua:623) |
| `RoomEntranceChronos` | `PresentationBiomeI.lua:426` | `-` | calls eng:AngleTowardTarget, lua:CheckCodexUnlock, lua:CheckQuestStatus, eng:UseableOff (PresentationBiomeI.lua:426) |
| `RoomEntranceCrawlerMiniBoss` | `PresentationBiomeG.lua:226` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock (PresentationBiomeG.lua:226) |
| `RoomEntranceDisplayLocationText` | `RoomPresentation.lua:304` | `-` | via DisplayBiomeLocationBanner: via DisplayInfoBanner: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `RoomEntranceDreamBiomeStart` | `DreamRunPresentation.lua:292` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SetThingProperty, eng:Teleport (DreamRunPresentation.lua:292) |
| `RoomEntranceDrop` | `RoomPresentation.lua:496` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:RemoveInputBlock, eng:SetScale, eng:SpawnObstacle, eng:Teleport (RoomPresentation.lua:496) |
| `RoomEntranceEndCredits` | `PresentationBiomeI.lua:2215` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `RoomEntranceIChronosFlashback` | `PresentationBiomeI.lua:1054` | `waitUntil` | calls eng:SetWeaponProperty (PresentationBiomeI.lua:1054) |
| `RoomEntranceIPostBoss` | `PresentationBiomeI.lua:1047` | `-` | calls eng:SetWeaponProperty (PresentationBiomeI.lua:1047) |
| `RoomEntranceMaterialize` | `RoomPresentation.lua:144` | `-` | calls eng:Destroy, eng:FireWeaponFromUnit, eng:SetGoalAngle, eng:SpawnObstacle, eng:Teleport (RoomPresentation.lua:144) |
| `RoomEntrancePortal` | `RoomPresentation.lua:557` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:Destroy, eng:RemoveInputBlock, eng:SetScale, eng:SpawnObstacle, eng:Teleport (RoomPresentation.lua:557) |
| `RoomEntrancePortalFields` | `PresentationBiomeH.lua:501` | `-` | via RoomEntrancePortal: calls eng:AddInputBlock, eng:AngleTowardTarget, eng:ApplyUpwardForce, eng:Destroy, eng:RemoveInputBlock, eng:SetScale, eng:SpawnObstacle, eng:Teleport (RoomPresentation.lua:557) |
| `RoomEntranceStandard` | `RoomPresentation.lua:323` | `-` | calls eng:SetUnitProperty (RoomPresentation.lua:323) |
| `RoomEntranceTyphonHead` | `PresentationBiomeQ.lua:1263` | `-` | calls eng:AngleTowardTarget, eng:Destroy, eng:Move, eng:SpawnObstacle, eng:Teleport, eng:UseableOff (PresentationBiomeQ.lua:1263) |
| `RoomEntranceTyphonHeadEM` | `PresentationBiomeQ.lua:1358` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | calls eng:AngleTowardTarget, eng:Destroy, eng:Move, lua:PlayTextLines, eng:SpawnObstacle, eng:Teleport, eng:UseableOff (PresentationBiomeQ.lua:1358) |
| `RoomRewardPreSpawnPresentation` | `ResourcePresentation.lua:530` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `RoomRewardSpawnPresentation` | `ResourcePresentation.lua:542` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `RoomStartLowHealthBonusBuffStatePresentation` | `EventPresentation.lua:3702` | `waitUntil` | via LowHealthBonusBuffStatePresentation: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RootApplyPresentation` | `EventPresentation.lua:568` | `-` | via DoRootApplyPresentation: calls eng:SetThingProperty (EventPresentation.lua:598) |
| `RootClearPresentation` | `EventPresentation.lua:606` | `-` | calls eng:RemoveEffectBlock, eng:SetThingProperty (EventPresentation.lua:606) |
| `RunHistoryScreenClosedPresentation` | `RunHistoryPresentation.lua:57` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `RunHistoryScreenOpenPresentation` | `RunHistoryPresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `RunInterstitialPresentation` | `UIPresentation.lua:185` | `-` | writes SessionMapState.PlayingInterstitial (UIPresentation.lua:185) |
| `RunStartChaosBlessingPresentation` | `EventPresentation.lua:1734` | `-` | via ChaosKeepsakeAcquiredPresentation: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RunStartHadesKeepsakeAcquiredPresentation` | `EventPresentation.lua:1717` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `RunStartHammerKeepsakeAcquiredPresentation` | `EventPresentation.lua:1692` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `SatyrGuestHitPresentation` | `PresentationBiomeP.lua:869` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ScreenCantAffordPresentation` | `UIPresentation.lua:517` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ScyllaFinalStandPresentation` | `PresentationBiomeG.lua:934` | `-` | writes CurrentRun.CurrentRoom (PresentationBiomeG.lua:934) |
| `ScyllaKillPresentation` | `PresentationBiomeG.lua:55` | `NotifyOnInteractOrControlPressed,waitUntil` | writes GameState.ScyllaDefeatMusicRecord (PresentationBiomeG.lua:55) |
| `ScyllaNewSongPresentation` | `PresentationBiomeG.lua:1038` | `-` | calls lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (PresentationBiomeG.lua:1038) |
| `ScyllaQuestPearlPresentation` | `PresentationBiomeG.lua:971` | `NotifyOnAnimationTimeRemaining,NotifyOnControlPressed,NotifyOnInteract,NotifyOnProjectilesDead,NotifyOnRotationComplete,NotifyWithinDistance,waitUntil` | writes GameState.Flags (PresentationBiomeG.lua:971) |
| `ScyllaSpotlightPresentation` | `PresentationBiomeG.lua:71` | `-` | calls lua:AddSimSpeedChange, eng:ExpireProjectiles, lua:RemoveSimSpeedChange, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable (PresentationBiomeG.lua:71) |
| `SelectSpellPresentation` | `SpellPresentation.lua:17` | `-` | via GetProcessedTraitData: via ProcessTraitData: via GetHeroTraitValues: writes CurrentRun.Hero (TraitLogic.lua:398) |
| `SeleneExitPresentation` | `RoomPresentation.lua:2254` | `-` | writes CurrentRun.AnimationState (RoomPresentation.lua:2254) |
| `SetPlayerTempArmorPresentation` | `EventPresentation.lua:3108` | `-` | writes SessionMapState.TempArmorPresentation, SessionMapState.TempArmorPresentationOut (EventPresentation.lua:3108) |
| `SetupCauldronCookActivePresentation` | `GhostAdminPresentation.lua:482` | `-` | writes SessionMapState.CauldronCookTimerId, SessionMapState.CauldronCookTopId (GhostAdminPresentation.lua:482) |
| `SetupCauldronWitchcraftPresentation` | `HubPresentation.lua:3955` | `-` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:3955) |
| `SetupFlashback01` | `FlashbackPresentation.lua:2` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | writes SessionState.InFlashback (FlashbackPresentation.lua:2) |
| `SetupFlashback02` | `FlashbackPresentation.lua:214` | `-` | writes CurrentRun.BlockDeathAreaTransitions, CurrentRun.CurrentRoom, SessionState.InFlashback (FlashbackPresentation.lua:214) |
| `SetupFlashback02_DeathArea` | `FlashbackPresentation.lua:294` | `-` | writes CurrentRun.BlockDeathAreaTransitions, CurrentRun.CurrentRoom, SessionState.InFlashback (FlashbackPresentation.lua:294) |
| `SetupFlashback03` | `FlashbackPresentation.lua:357` | `waitUntil` | writes SessionState.InFlashback (FlashbackPresentation.lua:357) |
| `SetupFlashbackMusic` | `FlashbackPresentation.lua:745` | `-` | via StopSecretMusic: via EndMusic: writes CurrentRun.CurrentRoom (AudioLogic.lua:404) |
| `SetupFlashbackPlayerUnitChronos` | `FlashbackPresentation.lua:720` | `-` | writes CurrentRun.Hero (FlashbackPresentation.lua:720) |
| `SetupFlashbackPlayerUnitHades` | `FlashbackPresentation.lua:704` | `-` | writes CurrentRun.Hero (FlashbackPresentation.lua:704) |
| `SetupFlashbackPlayerUnitMel` | `FlashbackPresentation.lua:695` | `-` | calls eng:AngleTowardTarget, eng:EquipWeapon, lua:ToggleCombatControl, eng:UnequipWeapon (FlashbackPresentation.lua:695) |
| `SetupMailboxDeliveryPendingPresentation` | `MailboxPresentation.lua:41` | `-` | writes SessionMapState.MailboxTimerId (MailboxPresentation.lua:41) |
| `ShipWheelUsedPresentation` | `PresentationBiomeO.lua:831` | `-` | writes CurrentRun.CurrentRoom (PresentationBiomeO.lua:831) |
| `ShipsExitsUnlockedPresentation` | `PresentationBiomeO.lua:781` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShipsLeaveRoomPresentation` | `PresentationBiomeO.lua:399` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Halt, eng:RemoveInputBlock, eng:RunWeaponMethod, lua:ToggleCombatControl (PresentationBiomeO.lua:399) |
| `ShipsRoomEntrancePresentation` | `PresentationBiomeO.lua:471` | `-` | calls eng:SetGoalAngle, eng:SpawnObstacle, eng:Teleport (PresentationBiomeO.lua:471) |
| `ShipsSteeringWheelChoicePresentation` | `PresentationBiomeO.lua:803` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShipsSteeringWheelSelectionPresentation` | `PresentationBiomeO.lua:825` | `-` | via HeraclesExit: writes CurrentRun.AnimationState (EncounterPresentation.lua:1293) |
| `ShoppingFailedPresentation` | `EncounterPresentation.lua:531` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShoppingFidgetPresentation` | `EncounterPresentation.lua:484` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShoppingSuccessHeraclesPresentation` | `EncounterPresentation.lua:495` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShoppingSuccessItemPresentation` | `EncounterPresentation.lua:516` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ShoppingSuccessNemesisPresentation` | `EncounterPresentation.lua:506` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShovelEndPresentation` | `HarvestPresentation.lua:217` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShovelPointBombPresentation` | `HarvestPresentation.lua:223` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShovelStartPresentation` | `HarvestPresentation.lua:172` | `-` | calls eng:AngleTowardTarget (HarvestPresentation.lua:172) |
| `ShowCombatUI` | `HUDLogic.lua:7` | `-` | via ShowTraitUI: writes SessionMapState.HUDTraitsShown (HUDLogic.lua:915) |
| `ShowCrystalPresentation` | `EventPresentation.lua:2997` | `-` | writes SessionMapState.Crystals (EventPresentation.lua:2997) |
| `ShowMemorySequence` | `FlashbackPresentation.lua:662` | `NotifyOnAnimationTimeRemaining,waitUntil` | writes CurrentRun.Hero (FlashbackPresentation.lua:662) |
| `ShowRunHistoryPresentation` | `RunHistoryPresentation.lua:49` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `ShrineBountyEarnedPresentation` | `BountyPresentation.lua:44` | `-` | via DisplayInfoBanner: calls eng:Destroy, eng:Move, eng:SetScale, eng:SetScaleX, eng:SetThingProperty (UIPresentation.lua:1) |
| `ShrineEliteAttributeManaDrainTickPresentation` | `ShrinePresentation.lua:521` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ShrineScreenAlreadyAtMaxPresentation` | `ShrinePresentation.lua:298` | `-` | via CheckCountInWindow: writes SessionState.GlobalCounts (UtilityLogic.lua:875) |
| `ShrineScreenRankDownPresentation` | `ShrinePresentation.lua:256` | `-` | via ShrineScreenMouseOverItem: writes GameState.WorldUpgradesViewed (ShrinePresentation.lua:133) |
| `ShrineScreenRankUpPresentation` | `ShrinePresentation.lua:285` | `-` | via ShrineScreenMouseOverItem: writes GameState.WorldUpgradesViewed (ShrinePresentation.lua:133) |
| `ShrineUnlockedFirstPresentation` | `HubPresentation.lua:5037` | `-` | calls eng:AddInputBlock, eng:Move, eng:RemoveInputBlock (HubPresentation.lua:5037) |
| `SirenKillPresentation` | `PresentationBiomeG.lua:15` | `waitUntil` | via GenericPresentation: calls eng:Activate, eng:AddInputBlock, lua:AddInteractBlock, eng:AddToGroup, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveInteractBlock, eng:SetAngle, eng:SetScale, eng:SetThingProperty, eng:SetUntargetable, eng:UseableOff, eng:UseableOn (EventPresentation.lua:2386) |
| `SkellyHitQuestCompletePresentation` | `HubPresentation.lua:5379` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `SkipEncounterEndPresentation` | `EventPresentation.lua:3270` | `-` | writes SessionMapState.SkipEncounterIds (EventPresentation.lua:3270) |
| `SkipEncounterPresentation` | `EventPresentation.lua:3214` | `-` | writes SessionMapState.SkipEncounterIds (EventPresentation.lua:3214) |
| `SpawnCredit` | `PresentationBiomeI.lua:2386` | `-` | calls eng:Move (PresentationBiomeI.lua:2386) |
| `SpawnKillPresentation` | `CombatPresentation.lua:4479` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `SpecialHitPresentation` | `CombatPresentation.lua:1830` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `SpellBloodMoonBeamHitPresentation` | `SpellPresentation.lua:446` | `-` | calls eng:ApplyEffect (SpellPresentation.lua:446) |
| `SpellChargeEndPresentation` | `SpellPresentation.lua:412` | `-` | writes CurrentRun.Hero (SpellPresentation.lua:412) |
| `SpellChargePresentation` | `SpellPresentation.lua:406` | `-` | writes CurrentRun.Hero (SpellPresentation.lua:406) |
| `SpellDropInteractPresentation` | `RoomPresentation.lua:2019` | `-` | calls eng:AngleTowardTarget, eng:SpawnObstacle (RoomPresentation.lua:2019) |
| `SpellFailToFirePresentation` | `SpellPresentation.lua:49` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `SpellHasManaPresentation` | `SpellPresentation.lua:270` | `-` | via TraitUIActivateTrait: calls eng:Attach (HUDLogic.lua:1600) |
| `SpellHasNoManaPresentation` | `SpellPresentation.lua:295` | `-` | via TraitUIDeactivateTrait: calls eng:Destroy (HUDLogic.lua:1642) |
| `SpellMeteorPresentation` | `SpellPresentation.lua:374` | `-` | via SpellMeteorPresentationThreaded: calls eng:SpawnObstacle (SpellPresentation.lua:378) |
| `SpellPolymorphResistedPresentation` | `SpellPresentation.lua:120` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `SpellPotionRefillPresentation` | `InteractPresentation.lua:452` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `SpellPotionUsedPresentation` | `SpellPresentation.lua:41` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `SpellReadyPresentation` | `SpellPresentation.lua:98` | `-` | via TraitUIDeactivateTrait: calls eng:Destroy (HUDLogic.lua:1642) |
| `SprintShieldEndPresentation` | `PowersLogic.lua:2999` | `-` | writes SessionMapState.SprintShieldPresentation (PowersLogic.lua:2999) |
| `SprintShieldPresentation` | `PowersLogic.lua:2992` | `-` | writes SessionMapState.SprintShieldPresentation (PowersLogic.lua:2992) |
| `SprintShieldTriggeredPresentation` | `EventPresentation.lua:2833` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `StartBlinkTrailPresentation` | `EventPresentation.lua:2697` | `-` | calls eng:Attach, eng:Destroy, eng:SpawnObstacle (EventPresentation.lua:2697) |
| `StartBlockDeathPresentation` | `CombatPresentation.lua:941` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `StartChronosFakeBossPresentation` | `RoomPresentation.lua:2552` | `-` | via CreateHealthBar: calls eng:Attach, eng:Destroy, eng:SetScaleX, eng:SpawnObstacle (CombatPresentation.lua:18) |
| `StartDeathLoopPresentation` | `HubPresentation.lua:105` | `NotifyOnControlPressed,waitUntil` | calls eng:AddInputBlock, eng:Destroy, eng:FireWeaponFromUnit, eng:Move, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SetScale, eng:SetUnitProperty, eng:SpawnObstacle, lua:ToggleCombatControl (HubPresentation.lua:105) |
| `StartDevotionTestPresentation` | `RoomPresentation.lua:2380` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, lua:PlayTextLines (RoomPresentation.lua:2380) |
| `StartNewDreamRunPresentation` | `DreamRunPresentation.lua:86` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:SetThingProperty, eng:Stop (DreamRunPresentation.lua:86) |
| `StartNewRunPresentation` | `HubPresentation.lua:3268` | `-` | calls eng:FireWeaponFromUnit, eng:SetAngle, eng:SetUnitProperty (HubPresentation.lua:3268) |
| `StartPoisonPresentation` | `CombatPresentation.lua:3132` | `waitUntil` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `StartRoomPresentation` | `RoomPresentation.lua:5` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:SetConfigOption, eng:Teleport (RoomPresentation.lua:5) |
| `StartSpellSlowPresentation` | `EventPresentation.lua:2625` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `StartSurfacePenaltyPresentation` | `PresentationBiomeN.lua:232` | `-` | via SurfacePenaltyPresentation: calls eng:AddInputBlock, eng:RemoveInputBlock, eng:Stop (PresentationBiomeN.lua:237) |
| `StartTimeSlowPresentation` | `EventPresentation.lua:2595` | `-` | writes SessionState.TimeStopSoundId (EventPresentation.lua:2595) |
| `StartWavePresentation` | `CombatPresentation.lua:2924` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `StartedTextLinesPresentation` | `EventPresentation.lua:1387` | `-` | via PauseMusicianMusic: writes SessionState.AmbientMusicPaused (AudioLogic.lua:290) |
| `StasisPresentation` | `EventPresentation.lua:634` | `-` | calls eng:SetThingProperty (EventPresentation.lua:634) |
| `StatueHitPresentation` | `ShrinePresentation.lua:789` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `StorePurchasePresentation` | `RoomPresentation.lua:2340` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `SuitMaxMissilesLockedPresentation` | `WeaponPresentation.lua:63` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `SuperGiftPointRefundPresentation` | `EventPresentation.lua:1946` | `-` | calls lua:AddResource (EventPresentation.lua:1946) |
| `SuperSacrificePresentation` | `EventPresentation.lua:1536` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `SurfacePenaltyPresentation` | `PresentationBiomeN.lua:237` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:Stop (PresentationBiomeN.lua:237) |
| `SurfaceShopItemPresentation` | `SurfaceShopPresentation.lua:15` | `-` | calls eng:SpawnObstacle (SurfaceShopPresentation.lua:15) |
| `SurfaceShopItemSameRoomPresentation` | `SurfaceShopPresentation.lua:5` | `-` | calls eng:SpawnObstacle (SurfaceShopPresentation.lua:5) |
| `SurpriseNPCPresentation` | `EventPresentation.lua:1427` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:ToggleCombatControl (EventPresentation.lua:1427) |
| `SurvivalEncounterStartPresentation` | `EncounterPresentation.lua:625` | `-` | calls eng:Destroy, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (EncounterPresentation.lua:625) |
| `TalentScreenCloseFinishedPresentation` | `RoomPresentation.lua:2126` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `TartarusChamberMoverPresentation` | `PresentationBiomeI.lua:274` | `NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetUnitProperty, eng:Stop, eng:UseableOff (PresentationBiomeI.lua:274) |
| `TavernaClearedRunPresentation` | `HubPresentation.lua:4559` | `-` | via PlayEmoteSimple: calls eng:AngleTowardTarget (EventPresentation.lua:2296) |
| `TavernaEndPresentation` | `HubPresentation.lua:1232` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AngleTowardTarget (HubPresentation.lua:1232) |
| `TavernaStartPresentation` | `HubPresentation.lua:1178` | `NotifyOnAnimationTimeRemaining,waitUntil` | calls eng:AngleTowardTarget, eng:Teleport (HubPresentation.lua:1178) |
| `TemporaryHealExpirationPresentation` | `EventPresentation.lua:1052` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `TentEnterPresentation` | `HubPresentation.lua:3298` | `-` | writes SessionMapState.InTent, SessionMapState.OnWestSide (HubPresentation.lua:3298) |
| `TentExitPresentation` | `HubPresentation.lua:3327` | `-` | writes SessionMapState.InTent (HubPresentation.lua:3327) |
| `TickBlockDeathPresentation` | `CombatPresentation.lua:1066` | `-` | writes SessionMapState.RemainingTolls (CombatPresentation.lua:1066) |
| `TimeMirrorPresentation` | `PresentationBiomeI.lua:1161` | `NotifyWithinDistance,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Destroy, eng:RemoveInputBlock, eng:SetThingProperty, eng:SetUnitProperty, eng:Stop, eng:UseableOff (PresentationBiomeI.lua:1161) |
| `TimePassesPresentation` | `HubPresentation.lua:1269` | `-` | writes CurrentRun.TimePassageOccurred (HubPresentation.lua:1269) |
| `TimedBuffExpiredPresentation` | `EventPresentation.lua:1047` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `ToolPickaxeUnlockedPresentation` | `WeaponShopPresentation.lua:463` | `-` | calls eng:Destroy, eng:SpawnObstacle (WeaponShopPresentation.lua:463) |
| `TradeScreenAcceptPresentation` | `TradePresentation.lua:1` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `TradeScreenDeclinePresentation` | `TradePresentation.lua:10` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `TraitLockedPresentation` | `EventPresentation.lua:746` | `-` | calls eng:AttachLua, eng:SetInteractProperty (EventPresentation.lua:746) |
| `TraitSacrificedPresentation` | `EventPresentation.lua:718` | `-` | calls eng:Attach, eng:Destroy, eng:SetScale, eng:Teleport (EventPresentation.lua:718) |
| `TrophyQuestUnlockedFirstPresentation` | `HubPresentation.lua:5074` | `-` | calls eng:AddInputBlock, eng:Move, eng:RemoveInputBlock (HubPresentation.lua:5074) |
| `TwinsEntrancePresentation` | `PresentationBiomeI.lua:2278` | `NotifyOnAnimationTimeRemaining,waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `TyphonFakeDeathKillPresentation` | `PresentationBiomeQ.lua:443` | `waitUntil` | writes CurrentRun.CurrentRoom, SessionMapState.DrinkDropId, SessionMapState.ManaDropId (PresentationBiomeQ.lua:443) |
| `TyphonHeadCannonPresentation` | `PresentationBiomeQ.lua:1996` | `-` | via LockCameraMotion: writes SessionMapState.LockCameraMotion (CombatPresentation.lua:1623) |
| `TyphonHeadHealthBarPresentation` | `PresentationBiomeQ.lua:1493` | `-` | calls eng:Destroy (PresentationBiomeQ.lua:1493) |
| `TyphonHeadKillPresentation` | `PresentationBiomeQ.lua:1` | `NotifyOnInteractOrControlPressed,waitUntil` | calls eng:Activate, eng:AddInputBlock, eng:ApplyUpwardForce, eng:Destroy, eng:IgnoreGravity, lua:Kill, eng:RemoveInputBlock, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:UseableOn (PresentationBiomeQ.lua:1) |
| `TyphonHeadSummonPresentation` | `PresentationBiomeQ.lua:2009` | `-` | writes CurrentRun.CurrentRoom (PresentationBiomeQ.lua:2009) |
| `TyphonHeadVolleyPresentation` | `PresentationBiomeQ.lua:1984` | `-` | via LockCameraMotion: writes SessionMapState.LockCameraMotion (CombatPresentation.lua:1623) |
| `TyphonSpecialKillPresentation` | `PresentationBiomeQ.lua:46` | `waitUntil` | writes CurrentRun.CurrentRoom, SessionMapState.TyphonSpecialKillPresentation (PresentationBiomeQ.lua:46) |
| `TyphonTremorPresentation` | `PresentationBiomeQ.lua:746` | `-` | writes GameState.TyphonTremorPresentation (PresentationBiomeQ.lua:746) |
| `UnblockableAttackPresentation` | `CombatPresentation.lua:1732` | `-` | via InCombatText: via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `UnequipFamiliarPresentation` | `FamiliarPresentation.lua:20` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UnfreezePlayerUnit` | `UILogic.lua:875` | `-` | via ClearCombatControlBlock: calls lua:ToggleCombatControl (InteractLogic.lua:1516) |
| `UnfrozenPresentation` | `EventPresentation.lua:675` | `-` | calls eng:SetThingProperty (EventPresentation.lua:675) |
| `UnitActivatePresentation` | `CombatPresentation.lua:3474` | `NotifyOnAnimationTimeRemaining,NotifyWithinDistance,waitUntil` | calls eng:ApplyUpwardForce, eng:Destroy, eng:Move, eng:SetScale, eng:SetThingProperty, eng:SetUnitProperty, eng:SpawnObstacle, eng:Stop, eng:Teleport (CombatPresentation.lua:3474) |
| `UnitInvulnerableHitPresentation` | `CombatPresentation.lua:1665` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `UnlockMetaUpgradeCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:108` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UnwrapLootPresentation` | `EventPresentation.lua:2552` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UpgradeAcquiredPresentation` | `RoomPresentation.lua:1995` | `-` | via PlayFirstEligibleVoiceLines: via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UpgradeBoonRarityPresentation` | `EventPresentation.lua:2775` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UpgradeChoiceScreenOpenStartPresentation` | `UIPresentation.lua:617` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UpgradeMetaUpgradeCardPresentation` | `MetaUpgradeCardScreenPresentation.lua:316` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UpgradeMetaUpgradeLimitPresentation` | `MetaUpgradeCardScreenPresentation.lua:82` | `-` | via GetMaxMetaUpgradeCost: writes GameState.MaxMetaUpgradeCostCache (MetaUpgradeCardScreenLogic.lua:800) |
| `UseAquariumPresentation` | `HubPresentation.lua:5806` | `-` | calls eng:AddInputBlock, lua:AddInteractBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveInteractBlock (HubPresentation.lua:5806) |
| `UseCauldronCookActivePresentation` | `GhostAdminPresentation.lua:523` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff, eng:UseableOn (GhostAdminPresentation.lua:523) |
| `UseCauldronCookCompletePresentation` | `GhostAdminPresentation.lua:541` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Move, eng:RemoveInputBlock (GhostAdminPresentation.lua:541) |
| `UseFieldsRewardFinderPresentation` | `PresentationBiomeH.lua:833` | `-` | writes GameState.FieldsRewardFindersActivated (PresentationBiomeH.lua:833) |
| `UseGodStatueTrapPresentation` | `PresentationBiomeP.lua:769` | `-` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `UseHadesSpearPresentation` | `PresentationBiomeI.lua:1144` | `waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Halt, eng:RemoveInputBlock, eng:Stop, eng:UseableOff (PresentationBiomeI.lua:1144) |
| `UseLockedSystemObjectPresentation` | `HubPresentation.lua:3843` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff, eng:UseableOn (HubPresentation.lua:3843) |
| `UseMailboxDeliveryPendingPresentation` | `MailboxPresentation.lua:80` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff, eng:UseableOn (MailboxPresentation.lua:80) |
| `UseMailboxDeliveryReadyPresentation` | `MailboxPresentation.lua:97` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:UseableOff, eng:UseableOn (MailboxPresentation.lua:97) |
| `UsedHarvestPointPresentation` | `HarvestPresentation.lua:51` | `-` | calls eng:SetScale, eng:SetScaleY, eng:SpawnObstacle (HarvestPresentation.lua:51) |
| `UsedWeaponShopPresentation` | `WeaponShopPresentation.lua:1` | `waitUntil` | calls eng:AddInputBlock, eng:RemoveInputBlock (WeaponShopPresentation.lua:1) |
| `ViewPortraitPresentation` | `HubPresentation.lua:4915` | `NotifyOnControlPressed,waitUntil` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:Attach, eng:RemoveInputBlock, eng:SetScale, eng:SpawnObstacle, eng:Teleport, eng:ToggleControl, eng:UseableOff (HubPresentation.lua:4915) |
| `WeaponChargeStageReachedPresentation` | `WeaponPresentation.lua:31` | `-` | via InCombatTextArgs: calls eng:Attach, eng:Destroy, eng:Move, eng:SpawnObstacle (CombatPresentation.lua:1910) |
| `WeaponChargeStageStartPresentation` | `WeaponPresentation.lua:5` | `-` | via SetManaIndicatorAllowed: calls eng:RunWeaponMethod (ManaPresentation.lua:135) |
| `WeaponFailedNoManaPresentation` | `ManaPresentation.lua:7` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `WeaponFiredGenericPresentation` | `EventPresentation.lua:2382` | `-` | via GenericPresentation: calls eng:Activate, eng:AddInputBlock, lua:AddInteractBlock, eng:AddToGroup, eng:AngleTowardTarget, eng:RemoveInputBlock, lua:RemoveInteractBlock, eng:SetAngle, eng:SetScale, eng:SetThingProperty, eng:SetUntargetable, eng:UseableOff, eng:UseableOn (EventPresentation.lua:2386) |
| `WeaponKitSpecialInteractPresentation` | `HubPresentation.lua:3706` | `-` | calls eng:AddInputBlock, eng:AngleTowardTarget, eng:RemoveInputBlock, eng:SetScaleX, eng:SetScaleY, eng:SpawnObstacle (HubPresentation.lua:3706) |
| `WeaponShopPurchaseNoEquipPresentation` | `WeaponShopPresentation.lua:77` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock, eng:UseableOff (WeaponShopPresentation.lua:77) |
| `WeaponShopPurchasePostActivatePresentation` | `WeaponShopPresentation.lua:159` | `-` | calls eng:FireWeaponFromUnit, eng:RemoveInputBlock, eng:SetGoalAngle, eng:SwapWeapon, lua:UnfreezePlayerUnit (WeaponShopPresentation.lua:159) |
| `WeaponShopPurchasePreActivatePresentation` | `WeaponShopPresentation.lua:112` | `-` | calls eng:AddInputBlock, lua:FreezePlayerUnit (WeaponShopPresentation.lua:112) |
| `WeaponShopRevealCategoryPresentation` | `WeaponShopPresentation.lua:405` | `-` | calls eng:AddInputBlock, eng:RemoveInputBlock (WeaponShopPresentation.lua:405) |
| `WeaponShopScreenOpenFinishedPresentation` | `WeaponShopPresentation.lua:27` | `waitUntil` | via PlayVoiceLines: via PlayVoiceLinesReal: via PlayVoiceLine: via TriggerCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:859) |
| `WebSlowedPresentation` | `CombatPresentation.lua:4438` | `-` | via CheckCooldown: writes SessionState.GlobalCooldowns (UtilityLogic.lua:807) |
| `ZagreusDeathDefiancePresentation` | `EventPresentation.lua:3869` | `-` | calls eng:AddInputBlock, lua:AddSimSpeedChange, lua:AddTimerBlock, eng:AddToGroup, eng:ExpireProjectiles, eng:RemoveFromGroup, eng:RemoveInputBlock, lua:RemoveSimSpeedChange, lua:RemoveTimerBlock, eng:SetGoalAngle, lua:SetPlayerInvulnerable, lua:SetPlayerVulnerable, eng:Stop (EventPresentation.lua:3869) |
| `ZagreusKillPresentation` | `CombatPresentation.lua:4596` | `NotifyOnControlPressed,NotifyOnInteract,waitUntil` | writes CurrentRun.CurrentRoom (CombatPresentation.lua:4596) |
| `ZagreusSpearEquipPresentation` | `PresentationBiomeI.lua:1301` | `-` | calls eng:Move, eng:SetGoalAngle, eng:SetScale (PresentationBiomeI.lua:1301) |
