-- P0 新档 (M0 §4.2): nothing beyond a cold boot. Used as
--   trio reset new F_Opening01 --preset P0
-- (same as without --preset; it exists so every area preset has a base).
return {
  doc = "new save: GameState as StartNewGame leaves it",
  GameState = {},
}
