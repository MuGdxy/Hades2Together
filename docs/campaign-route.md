# Campaign route policy

`tools/campaign/route.py` selects one stock action from the current Campaign
snapshot. It emits the authority's existing token verbatim. A new night or
generation starts with the options that actually exist there. The runner owns
process identity, fresh-world and four-player assertions, action receipts,
deadlines, and the independent acceptance report.

`next_action(view, target, history)` returns an action, wait, blocked or done.
`evaluate(view, target, history)` adds a `milestones` mapping whose entries have
`complete` and `evidence` fields. Both targets use the same decisions up through
the stock credits. The epilogue target also prepares its relationships during
earlier nights and continues after the credits. The history contains confirmed
requests in order, keyed by source generation and token, with before and after
world observations. Keep each observed action's kind, key and object ID when
available so the route can tell spent choices from independent plots and
reopened menus. Boot and retained encounter events are optional inputs to
`evaluate`.

## Retail requirements

References below point to symbols in the locally installed
`Hades II/Content/Scripts` for this build.

| Stage | Native gate and proof | Installed source |
| --- | --- | --- |
| Opening | `F_Opening01` has `GameStart`. The Campaign boot attests a fresh unseeded world and allows the stock default upgrades. The runner checks the four actors before advancing. | `RoomDataF.lua`, `F_Opening01` |
| Underworld guardians | Hecate in F, Scylla in G, Cerberus in H, Chronos in I. Record an active-to-complete stock encounter in the same non-dream room and night. Loot pickup is separate. Chronos uses stock phase transitions. | `RoomDataF/G/H/I.lua`, `EncounterData_Boss.lua`, `EnemyData_Chronos.lua` |
| Fields and Tartarus | Use offered Fields reward cages and collect the required rewards before the ordinary exit becomes usable. Tartarus supplies ordinary and alternate doors. Follow eligible exits and the final gate when offered. | `RoomLogic.lua`, `SpawnRewardCages`, `CheckRoomExitsReady`; `RoomDataI.lua` |
| Surface ward | `HecateAboutHermes01` or `HecateBossAboutHermes02` enables both the ward recipe and Shadow extraction. Extract Shadow with 3 Fate Fabric, 30 Ash and 30 Psyche. Complete the stock cook and claim it from the Cauldron. Use 3 Moly, 1 Cinder and 1 Shadow on `WorldUpgradeAltRunDoor`. | `WorldUpgradeData.lua`, `RequirementsData.lua` (AlchemyUnlocked), `GhostAdminLogic.lua` |
| Moros and the curse | Earn silver and unlock the tools and garden. Cast `WorldUpgradeQuestLog`, open the Fated List and actually view `QuestUnlockMoros`. Cast `WorldUpgradeMorosUnlock` using Nightshade and Fabric, then receive `MorosSecondAppearance`. On the cursed surface attempt, the stock death presentation can deliver `MorosGrantsSurfacePenaltyCure01`. Gather and cultivate 2 each of Lotus, Nightshade, Moss and Thalamus, then apply `WorldUpgradeSurfacePenaltyCure`. Nightshade seed is earned in Erebus and Thalamus seed in Chaos. | `WorldUpgradeData.lua`, `QuestPresentation.lua`, `NPCData_Moros.lua`, `RequirementsData.lua` (MorosFirstSurfaceAppearance), `HarvestData.lua` |
| Surface guardians | Ephyra requires six Soul Pylons for the boss gate. Use the actual side door offers. In the Rift of Thessaly use the stock steering options. Polyphemus in N, Eris in O, Prometheus in P, Typhon's head in Q use the same encounter proof as the Underworld. Typhon's arm, tail and eye are other Q encounter variants. Respect spawn, stagger and immunity transitions. | `RoomLogic.lua` (pylons and ship wheels), `RoomDataN/O/P/Q.lua`, `PresentationBiomeQ.lua` |
| Spear and Storm Stop | Return to Zagreus' post-Chronos room for the eligible meetings. Use the bed, take `HadesSpear01` when it becomes usable and then use the mirror. The spear's stock presentation grants `HadesSpearPoints`. Advance the Zeus palace scenes on the surface. After `ZagreusPastMeeting02`, `ZeusPalaceMeeting02`, the appropriate Hecate Typhon line and the qualifying last trip, Hecate can offer `HecateAboutStormStop01`. Pay 1 Zodiac Sand, 4 Void Lens and 1 spear essence for `WorldUpgradeStormStop`. | `NPCData.lua`, `RoomDataI.lua`, `PresentationBiomeI.lua`, `NPCData_Hecate.lua`, `WorldUpgradeData.lua` |
| Storm-stopped Typhon and Time Stop | Defeat Typhon again with Storm Stop applied, wait for the stock extra `MixerMythicDrop`, collect it and complete the palace scene. `CheckTyphonReward` records `TyphonDefeatedWithStormStop` and the pre-credits surface route then closes. `WorldUpgradeTimeStop` also needs the first Chronos victory dialogue, lifetime Zodiac Sand and payment of 7 Sand plus 1 Mythic. | `PresentationBiomeQ.lua`, `RoomDataQ.lua`, `RequirementsData.lua` (SurfaceRouteLockedByTyphonKill), `WorldUpgradeData.lua` |
| Finale and credits | Follow the final eligible Zagreus meetings, the Chronos flashback and restored House interactions. The finale and family conversations unlock stages of the passage. `EndCredits01` runs `Story_EndCredits`. `EndCreditsExitTimer` waits for the song and scroll, sets `PlayedTrueEnding` and `ReachedTrueEnding`, then executes the stock return. | `NPCData.lua`, `RoomDataI.lua`, `EncounterData_Story.lua`, `PresentationBiomeI.lua` |

Cost and text requirements can overlap across nights. In particular, the two
ending incantations collectively spend eight Zodiac Sand. Even with the right
materials the policy waits for a live eligible recipe. It uses the set of
offered branches, balances, dialogue and conditions to choose the next
opportunity. Stock schedules, generation and narrative priority determine when
a desired opportunity appears.

An active encounter can briefly have zero visible hostiles. During that
interval the policy waits for a live clear, required pickup, proximity trigger
or combat objective. Optional gathering resumes once the encounter completes.

In `Q_Story01`, Zeus or Chronos, Demeter when present, and Apollo advance the
stock palace return. Lifetime dialogue records can coexist with a required
repeatable line on the current visit. The original `EndRunBoon` at ID 792347
uses `UseDummyLoot` once live. The selected `PalaceBoonExit` dialogue then
triggers the normal return via `KillHero`. This is separate from the guardian
clear. `RoomDataQ.lua`, `NPCData.lua`, `PresentationBiomeQ.lua`

## Three Fates

- Prep both Hecate and Moros gift tracks. The fishing and tavern incantations
  require 12 lifetime Nectar spent. The fishing pier also needs the rod,
  while the tavern requires the Hecate hide-and-seek conversation. The
  bathhouse, fishing and tavern use earned materials and paid stock gifts.
  The Broker's gift assortment has its own incantation and new-night restock.
  The time-consuming gift activities share a per-night stock restriction.
  `WorldUpgradeData.lua`, `WeaponShopData.lua`, `MarketData.lua`
- `HecateFishing02` needs `HecateGift08` and `HecateBathHouse02`.
  `HecateGift08` needs `HecateTaverna02` and the true ending.
  `MorosTaverna02` needs `MorosGift09`. The stock gift tracks govern
  intermediate steps. `NPCData_Hecate.lua`, `NPCData_Moros.lua`
- After credits, the route needs Moros' `MorosPostTrueEnding02` and the
  subsequent `MorosAboutEpilogueProgress01`. The latter depends on the two
  relationship activities, Chaos' Chronos nightmare line or its alternate,
  Neo Chronos' Fates line, Prometheus' second Fates conversation and Heracles'
  Fates conversation. Heracles needs `HeraclesGift03`. Neo Chronos first
  appears on post-ending journeys to both Tartarus and Olympus. His Fates
  conversation is offered in `F_PostBoss01`. The actual discovery requirement
  also includes `PrometheusAboutMortals01`. `RequirementsData.lua`
  (TrueFatesQuestUnlocked, TrueFatesQuestCanBeCompleted,
  NeoChronosCanSpawnInErebus), `NPCData_Moros.lua`,
  `NPCData_Chronos.lua`, `EnemyData_Prometheus.lua`, `NPCData_Heracles.lua`
- Equip Moros' Engraved Pin, `BlockDeathKeepsake`, earned from his first
  gift. Take lethal damage from ordinary gameplay in three consecutive rooms.
  On rooms one and two, clear promptly when the pin triggers so its ten-second
  timer cancels. In the third, which must be in biome G, keep the encounter
  alive and allow the stock pin death to play the `FatesEpilogue01` death
  presentation. Proof is the stock `UsedBlockDeath` chain and the resulting
  text record. `CombatLogic.lua` (CheckLastStand), `KeepsakeLogic.lua`
  (DamageAfterInterval), `RequirementsLogic.lua` (SumPrevRooms),
  `RequirementsData.lua` (FatesDiscovered), `NPCData_Moros.lua`
- The narrative epilogue is `ReachedTrueEnding` plus `FatesEpilogue01`.
  Returning to the Fated List for the actual `QuestRescueFatesTrue` button
  adds a separate `CashedOut` proof. The runner verifies reserved seat
  rewards and replay independently. Hecate's post-epilogue bathhouse
  dialogue is an optional follow-up. `RequirementsData.lua`
  (ReachedEpilogue), `QuestData.lua`, `QuestLogLogic.lua`

## Arachne cocoon rooms

In `ArachneCombatF` and `ArachneCombatG`, the route clears any eligible
stock enemies first. While the stock `ArachneRewardFound` waiter is active,
the CLI and control page offer `objective` tokens for the live registered
cocoons. The route prefers a cocoon with line of sight, then the nearest
cocoon. In the disposable Campaign, the `directCocoon` objective sends
one accepted neutral sample to the bound primary or survivor and calls the
stock obstacle `Kill` once. The stock encounter supplies the cocoon's
contents and handles its progression.

`stock_cocoon_direct_broken` records the exact object, seat and actor after
the stock call returns and the room records destruction. Existing Attack1
receipts retain their original evidence. An observed break without weapon
attribution remains separate from confirmed actions. The report also
tracks the stock room reward appearing, native encounter completion and
arrival through an assigned exit as separate evidence.

## Verification

`python -B -m unittest discover -s tests -p test_campaign_route.py -v` runs
the isolated policy checks. These synthetic snapshots cover choice and
evidence handling. Native evidence comes from the integrated Campaign runner
on one isolated authority. Inspect live offers on the stalled generation
when the runner reports a missing action or an unmet stock condition.

Run `python -B -m unittest discover -s tests -p test_campaign_arachne.py -v`
for cocoon policy and proof fixtures. Run `texlua tests/campaign_arachne.lua
"<Hades II>/Content/Scripts"` to check the adapter against the installed
stock script anchors.

## Continuous clear of an ordinary encounter

In a disposable Campaign stage, choose the live `clear` quote with
`method=encounter`, using the usual request ID, generation and offer token.
The control page labels the quote **持续清场**, and the Campaign driver
prefers it during ordinary combat. The adjacent single-batch quote can still
be selected. The continuous quote covers registered generated combat rooms in
Erebus, Oceanus, Tartarus, Ephyra and the Summit. It also covers the recurring
Artemis field fights in Erebus, Oceanus and Ephyra while the original ally's
reward interaction is locked. The equipped Engraved Pin, other scripted
encounters and interactive objectives use their existing routes.

The authority binds the request to the original room, native encounter,
four connections and living attacker. Each native batch drains before the
next batch can use the newly activated roster. The receipt reports batches,
native calls started and returned, kills and shield or armor progress. A
completed receipt also requires the original encounter's native completion
flag. The driver verifies the corresponding stock completion readback
before the route can independently select rewards or a door.
