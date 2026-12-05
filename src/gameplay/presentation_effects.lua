-- Authority presentation sink policy (B12 / D078 / D079).
--
-- Replaces the retired 93KB static per-function fixedWait table (950 entries)
-- with two small declarative tables verified against installed Content/Scripts
-- by `tools/research/authlean_audit.py --check`:
--   1. `sinks`: pure-visual engine primitives sunk on the headless authority
--      at Hooks priority 55 (after roomIntro=45, presMirror=48, worldView=50
--      have captured events for guests). Retail *Presentation Lua runs intact
--      so all gameplay state writes, callbacks, and real wait() pacing execute
--      naturally with zero static fixedWait approximations.
--   2. `waitPolicies`: the minimal set of retail presentations that block on
--      local UI/input without a gameplay event (3 root entries cover all 5
--      WaitEvent presentations in Content/Scripts).
return {
  -- Pure-visual engine primitives safe to sink globally when
  -- config.authorityPresentation == false.
  -- Intentionally excluded from global sinking:
  --   * PlaySpeech / PauseSpeech / ResumeSpeech / StopSpeech
  --     (world_view.lua suppresses authority subtitles while keeping speechId/timing)
  --   * SetAnimation / StopAnimation / SetAlpha
  --     (world_view.lua recording, combat NotifyOnAnimationTimeRemaining,
  --      and flashback/credits hero hiding)
  --   * LockCamera / AdjustZoom / SetCameraClamp / ClearCameraClamp /
  --     CreateCameraWalls / DestroyCameraWalls (D101 authority framing camera)
  --   * CreateScreenObstacle / SpawnScreenObstacle
  --     (Thing constructors whose numeric .Id is indexed as a table key by
  --      retail HUDLogic.lua:1068 & UILogic.lua; only sunk inside scoped
  --      AuthSink.runHeadless with syntheticScreenIds = true)
  sinks = {
    -- Audio playback & DSP
    "PlaySound",
    "StopSound",
    "PauseSound",
    "ResumeSound",
    "SwapSound",
    "SetSoundCueValue",
    "SetVolume",
    "SetAudioEffectState",
    "SetSoundPosition",
    "SetSoundSource",
    "StopAmbientSound",
    "LoadVoiceBank",
    "UnloadVoiceBanks",
    -- VFX, hit-flash, outline, shake, post-process, rumble, lightbar
    "CreateAnimation",
    "CreateAnimations",
    "CreateAnimationsBetween",
    "StopUnattachedAnimation",
    "BlockVfx",
    "Flash",
    "StopFlashing",
    "AddOutline",
    "RemoveOutline",
    "Shake",
    "ShakeScreen",
    "FadeIn",
    "FadeOut",
    "AdjustColorGrading",
    "AdjustFullscreenBloom",
    "AdjustRadialBlurStrength",
    "AdjustRadialBlurDistance",
    "Rumble",
    "SetLightBarColor",
    "ModifySubtitles",
    "HideTopMenuScreenTooltips",
    "TeleportCursor",
    -- Presentation-only camera pan/focus
    "PanCamera",
    "FocusCamera",
    -- Screen-space UI text (no retail text boxes on headless authority;
    -- CreateScreenObstacle / SpawnScreenObstacle stay scoped in AuthSink.UI_SCREEN_SINKS)
    "CreateTextBox",
    "ModifyTextBox",
    "DestroyTextBox",
    "CreateFormatContainer",
    "ModifyFormatContainer",
  },

  -- Explicit bounded policies for root WaitEvent presentations that block on
  -- local UI/input events. Transitive callers (AltTavernaStartPresentation,
  -- DionysusBathHouseEndPresentation) only wait via FullScreenFadeOutAnimation
  -- and therefore run their retail Lua directly without entries here.
  waitPolicies = {
    FullScreenFadeOutAnimation = {
      kind = "noop",
      reason = "D136 S6: pure-visual screen wipe (RoomPresentation.lua:635-655) with zero gameplay writes; headless authority never blocks state on visual fade buffer",
    },
    SpellHintPresentation = {
      kind = "noop",
      reason = "blocks on local Shout input solely to flash a HUD icon",
    },
    WaitForEndOverlookAdvancedInput = {
      kind = "overlook_wait",
      timeoutKey = "authleanOverlookTimeoutSec",
      reason = "D122/D136 S6 closed-source necessity: retail HubPresentation.lua:4824 blocks on local NotifyOnControlPressed before calling returnFunction (which clears MapState.InOverlookAdvanced and releases Overlook input blocks); headless authority has no local keyboard/gamepad and requires event wake + Config.SCHEMA.authleanOverlookTimeoutSec D079 guard",
    },
  },
}
