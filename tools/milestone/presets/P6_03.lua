-- P6_03 (M0 §4.2, S6 6.2): after ZagreusPastMeeting02_2 and I_Story01 entered
-- (NPCData.lua:8088: ZagreusPastMeeting03 requires GameState.RoomsEntered.I_Story01).
return {
  base = "P6_02_2",
  doc = "S6: 02_2 heard and I_Story01 visited; ready for ZagreusPastMeeting03",
  GameState = {
    TextLinesRecord = { ZagreusPastMeeting02_2 = true },
    RoomsEntered = { I_Story01 = 1 },
    RoomCountCache = { I_Story01 = 1 },
  },
}
