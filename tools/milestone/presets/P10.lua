-- P10 (M0 §4.2, S10.3, S11.1-11.3): True Ending reached (ReachedTrueEnding,
-- final sequence lines, sculpture unlocked). SurfaceRouteLockedByTyphonKill is
-- now false (RequirementsData.lua:3256) so the surface door unlocks again.
return {
  base = "P9",
  doc = "S10/S11: True Ending reached; surface door unlocked, ready for NeoChronos & epilogue",
  GameState = {
    ReachedTrueEnding = true,
    TextLinesRecord = {
      ZagreusPastMeeting06 = true,
      HadesHideAndSeek01 = true,
      MelinoeHideAndSeek01 = true,
      TrueEnding01 = true,
      TrueEnding02 = true,
      ZagreusTrueEnding01 = true,
      AchillesTrueEnding01 = true,
      CerberusTrueEnding01 = true,
      PersephoneTrueEnding01 = true,
      HadesTrueEnding01 = true,
      SeleneTrueEnding01 = true,
      TrueEndingFinale01 = true,
    },
    WorldUpgrades = { Cosmetic_SunMoonTimeSculpture01 = true },
    WorldUpgradesAdded = { Cosmetic_SunMoonTimeSculpture01 = true },
    WorldUpgradesViewed = { Cosmetic_SunMoonTimeSculpture01 = true },
    WorldUpgradesRevealed = { Cosmetic_SunMoonTimeSculpture01 = true },
  },
}
