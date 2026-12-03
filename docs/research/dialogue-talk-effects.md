# 对白句中函数分类（D075，生成文件，勿手改）

由 `tools/research/talk_effects.py` 扫本机原版脚本生成（`--check` 防漂移）。私聊在该席访客本地播放；句中函数按它改什么分四类：**L** 本地（演出或只写本席记录）、**A** 权威（房间/英雄/世界，`talkEffect`）、**exit** NPC 离场（每个在线席都聊过才执行）、**menu** 交互界面（字段 NPC 的选项菜单，本段不支持，访客拒绝并计数）。

合计：L 128，A 35，exit 14，menu 6（共 183 个函数名）。

| 函数 | 类 | 依据 | 引用次数 |
| --- | --- | --- | --- |
| `ActivateApollo` | L | presentation only (PresentationBiomeQ.lua:2775) | 14 |
| `ActivatePalaceExitPoint` | A | activates an interactive room object's dialogue (PresentationBiomeQ.lua:2749) | 12 |
| `AltTavernaStartPresentation` | L | presentation only (HubPresentation.lua:1213) | 1 |
| `AmbientCatsSmallReaction` | L | presentation only (EventPresentation.lua:2273) | 2 |
| `AngleNPCToHero` | L | presentation only (EncounterPresentation.lua:567) | 210 |
| `ApplyErisCurse` | A | adds a trait to the hero (ShrineLogic.lua:788) | 12 |
| `ArachneCostumeChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:961) | 111 |
| `ArachneExit` | exit | the NPC leaves (EncounterPresentation.lua:1936) | 2 |
| `ArtemisExitPresentation` | exit | the NPC leaves (EncounterPresentation.lua:383) | 3 |
| `ArtemisStartSingingPresentation` | L | presentation only (AudioPresentation.lua:68) | 24 |
| `ArtemisStopSingingForNarrative` | L | presentation only (AudioLogic.lua:244) | 24 |
| `AttemptPetCerberusThread` | L | presentation only (PresentationBiomeI.lua:2559) | 1 |
| `BadgeSellerReaction` | L | presentation only (HubPresentation.lua:5353) | 1 |
| `BathHouseEndPresentation` | L | presentation only (HubPresentation.lua:1115) | 48 |
| `BathHouseQuipPresentation` | L | presentation only (HubPresentation.lua:1103) | 55 |
| `BathHouseStartPresentation` | L | presentation only (HubPresentation.lua:1044) | 31 |
| `BecomingCloserPresentation` | A | via CookTimeTick: writes world GameState.CookStatus (through cookStatus) (GhostAdminLogic.lua:702) | 29 |
| `BedroomToChronosSanctumPresentation` | L | presentation only (PresentationBiomeI.lua:1323) | 2 |
| `BoonInteractPresentation` | L | presentation only (RoomPresentation.lua:1942) | 2142 |
| `CatFamiliarReaction` | L | presentation only (EventPresentation.lua:2247) | 1 |
| `CauldronAssistCompletePresentation` | L | presentation only (HubPresentation.lua:3950) | 2 |
| `CauldronPresentationBurst` | L | presentation only (HubPresentation.lua:3933) | 2 |
| `CauldronPresentationRing` | L | presentation only (HubPresentation.lua:3940) | 2 |
| `CerberusReaction` | L | presentation only (EventPresentation.lua:3481) | 4 |
| `ChaosInteractPresentation` | L | presentation only (RoomPresentation.lua:2863) | 136 |
| `ChariotDeparturePresentation` | L | presentation only (PresentationBiomeI.lua:2191) | 1 |
| `CharybdisRevealPresentation` | L | presentation only (PresentationBiomeG.lua:578) | 2 |
| `CheckConversations` | L | presentation only (RoomLogic.lua:3715) | 2 |
| `CheckPriorityConversations` | A | via ActivateForPriorityConversation: via SetupUnit: writes world GameState.SpawnRecord (RoomLogic.lua:3214) | 2 |
| `ChronosCrouchPresentation` | L | presentation only (FlashbackPresentation.lua:453) | 1 |
| `ChronosExit` | exit | the NPC leaves (RoomPresentation.lua:2567) | 48 |
| `ChronosSanctumExitPresentation` | exit | the NPC leaves (PresentationBiomeI.lua:1550) | 2 |
| `CirceBlessingChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:1115) | 106 |
| `ConcludeFlashback` | A | loads a map (FlashbackPresentation.lua:788) | 2 |
| `CreditsSecretMusicOff` | L | presentation only (PresentationBiomeI.lua:2303) | 1 |
| `CrowdReactionPresentationEventSource` | L | presentation only (EncounterPresentation.lua:479) | 42 |
| `DeathAreaRestorationPresentation` | A | destroys a pre-placed map obstacle (PresentationBiomeI.lua:1952) | 1 |
| `DeathAreaRestoredToCreditsPresentation` | A | loads a map (PresentationBiomeI.lua:2198) | 1 |
| `DeathAreaRestoredUpdateHallwayBlocks` | A | destroys a pre-placed map obstacle (firstImpassabilityId=800606) (PresentationBiomeI.lua:2073) | 6 |
| `DieHardShadeRevealPresentation` | L | presentation only (RoomPresentation.lua:3747) | 1 |
| `DionysusBathHouseEndPresentation` | L | presentation only (PresentationBiomeP.lua:936) | 8 |
| `DionysusBathHouseStartPresentation` | L | presentation only (PresentationBiomeP.lua:885) | 8 |
| `DisplayInfoToast` | L | presentation only (UIPresentation.lua:404) | 33 |
| `DisplayTrueEndingInfoBanner` | L | presentation only (EventPresentation.lua:3781) | 1 |
| `DoomContextArtPresentation` | L | presentation only (RoomPresentation.lua:1729) | 21 |
| `DoraStartDissipate` | L | presentation only (HubPresentation.lua:5143) | 1 |
| `DoraStopDissipate` | A | unblocks an NPC interaction (RemoveInteractBlock) (HubPresentation.lua:5154) | 1 |
| `DoraTeleportExit` | exit | the NPC leaves (HubPresentation.lua:5272) | 7 |
| `DreamSpeechPresentation` | L | presentation only (PresentationBiomeI.lua:1297) | 17 |
| `EchoChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:906) | 70 |
| `EnableCodex` | L | presentation only (CodexLogic.lua:9) | 1 |
| `EnsembleFamilyEnterPresentation` | L | presentation only (PresentationBiomeI.lua:2123) | 1 |
| `EnsembleRidersEnterPresentation` | L | presentation only (PresentationBiomeI.lua:2148) | 1 |
| `ErisExitPresentation` | exit | the NPC leaves (HubPresentation.lua:5392) | 14 |
| `ExorcismPointChosenPresentation` | L | presentation only (HarvestPresentation.lua:419) | 1 |
| `FatesEntranceSFX` | L | presentation only (RoomPresentation.lua:1738) | 1 |
| `FishingPierEndPresentation` | L | presentation only (HubPresentation.lua:1159) | 35 |
| `FishingPierStartPresentation` | A | via GiftActivityFishing: via FishingSequence: heals the hero (HarvestLogic.lua:1044) | 38 |
| `FlashQuestLog` | L | presentation only (QuestPresentation.lua:200) | 2 |
| `Flashback03MemoryPresentation` | A | via MelBackToBedroomPresentation: sets the session flag SessionState.InFlashback (PresentationBiomeI.lua:1597) | 1 |
| `FlashbackExpandClamps` | L | presentation only (FlashbackPresentation.lua:781) | 1 |
| `FrogFamiliarReaction` | L | presentation only (EventPresentation.lua:2237) | 14 |
| `GenericPresentation` | L | presentation only (EventPresentation.lua:2386) | 403 |
| `GiftActivityFishing` | A | via FishingSequence: heals the hero (HarvestLogic.lua:1044) | 9 |
| `GiftPointEpicRefundPresentation` | L | presentation only (EventPresentation.lua:1938) | 7 |
| `GiftPointRareRefundPresentation` | L | presentation only (EventPresentation.lua:1930) | 9 |
| `GiftPointRefundPresentation` | L | presentation only (EventPresentation.lua:1922) | 8 |
| `GigarosSpellPresentation` | L | presentation only (PresentationBiomeI.lua:1317) | 2 |
| `GoSomeplaceStartPresentation` | L | presentation only (HubPresentation.lua:1671) | 2 |
| `HadesOfficialDecree` | L | presentation only (PresentationBiomeI.lua:1908) | 1 |
| `HecateFlashback02Exit` | exit | the NPC leaves (FlashbackPresentation.lua:163) | 2 |
| `HecateHideAndSeekExit` | exit | the NPC leaves (FlashbackPresentation.lua:129) | 4 |
| `HecateHideAndSeekHint` | L | presentation only (FlashbackPresentation.lua:188) | 1 |
| `HeraclesExit` | exit | the NPC leaves (EncounterPresentation.lua:1293) | 39 |
| `HideDoomContextArtPresentation` | L | presentation only (RoomPresentation.lua:1744) | 17 |
| `HoundFamiliarReaction` | L | presentation only (FamiliarPresentation.lua:755) | 3 |
| `HugPersephone` | L | presentation only (InteractPresentation.lua:362) | 1 |
| `HugZagreus` | L | presentation only (InteractPresentation.lua:290) | 1 |
| `HypnosDream01EndPresentation` | A | sets the session flag SessionState.InDreamSequence (HubPresentation.lua:3137) | 3 |
| `HypnosDream01StartPresentation` | A | sets up a gameplay unit (HubPresentation.lua:2888) | 3 |
| `HypnosDream02StartPresentation` | A | sets up a gameplay unit (HubPresentation.lua:3003) | 2 |
| `HypnosDream03StartPresentation` | A | sets up a gameplay unit (HubPresentation.lua:3088) | 1 |
| `HypnosExitPresentation` | exit | the NPC leaves (HubPresentation.lua:5744) | 1 |
| `IcarusBenefitChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:1198) | 86 |
| `IcarusHubExitPresentation` | exit | the NPC leaves (HubPresentation.lua:5426) | 24 |
| `InCombatTextEvent` | L | presentation only (CombatPresentation.lua:1906) | 148 |
| `KillHero` | A | loads a map (DeathLoopLogic.lua:2) | 22 |
| `LearnedSageReaction` | L | presentation only (HubPresentation.lua:5343) | 2 |
| `LegendaryAspectPresentation` | L | presentation only (RoomPresentation.lua:2148) | 12 |
| `LightRangedSalute` | L | presentation only (InteractPresentation.lua:251) | 11 |
| `LoungeRevelryPresentation` | A | via CookTimeTick: writes world GameState.CookStatus (through cookStatus) (GhostAdminLogic.lua:702) | 31 |
| `MagicWordPresentation` | L | presentation only (EventPresentation.lua:2180) | 4 |
| `MajorQuestCompletedPresentation` | A | via CheckQuestStatus: writes world GameState.QuestStatus (QuestLogLogic.lua:586) | 4 |
| `MaxedRelationshipPresentation` | L | presentation only (GiftPresentation.lua:105) | 33 |
| `MedeaCurseChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:1062) | 99 |
| `MusicMakerReaction` | L | presentation only (HubPresentation.lua:5358) | 4 |
| `MuteSpeaker` | L | presentation only (PresentationBiomeO.lua:387) | 13 |
| `MuteSpeakerPermanent` | L | presentation only (PresentationBiomeO.lua:391) | 1 |
| `NPCRewardDrop` | A | creates a consumable (InteractLogic.lua:455) | 26 |
| `NPCRewardDropPostIntermission` | A | via NPCRewardDrop: creates a consumable (InteractLogic.lua:455) | 7 |
| `NPCRewardDropPreProcess` | A | writes its line data that a later line function reads: via NPCRewardDropPreProcessArgs: consumables.SelectedIndex (InteractLogic.lua:381) | 32 |
| `NarcissusBenefitChoice` | menu | opens a choice screen (OpenUpgradeChoiceMenu) (EventLogic.lua:1012) | 98 |
| `NemesisTeleportExitPresentation` | exit | the NPC leaves (EncounterPresentation.lua:1882) | 2 |
| `NemesisTradeChoice` | L | presentation only (EventLogic.lua:1252) | 40 |
| `NyxExitPresentation` | exit | the NPC leaves (HubPresentation.lua:5455) | 3 |
| `NyxFarewellPresentation` | L | presentation only (PresentationBiomeI.lua:2109) | 2 |
| `OlympianSaluteResponse` | L | presentation only (PresentationBiomeQ.lua:2808) | 3 |
| `OverwriteSelf` | L | presentation only (UtilityLogic.lua:232) | 2 |
| `PauseApolloSinging` | L | presentation only (PresentationBiomeQ.lua:2727) | 1 |
| `PauseMusicianMusic` | L | presentation only (AudioLogic.lua:290) | 4 |
| `PetCerberus` | L | presentation only (PresentationBiomeI.lua:2580) | 3 |
| `PlayCharacterAnim` | L | presentation only (EventPresentation.lua:1464) | 184 |
| `PlayEmoteAnimFromSource` | L | presentation only (EventPresentation.lua:2012) | 193 |
| `PlayEmoteSimple` | L | presentation only (EventPresentation.lua:2296) | 3 |
| `PlayErisTauntAnim` | L | presentation only (PresentationBiomeO.lua:342) | 93 |
| `PlayHecateTauntAnim` | L | presentation only (EventPresentation.lua:1478) | 156 |
| `PlayPolyphemusTauntAnim` | L | presentation only (PresentationBiomeN.lua:52) | 133 |
| `PlayPrometheusTauntAnim` | L | presentation only (PresentationBiomeP.lua:242) | 128 |
| `PlayScyllaTauntAnim` | L | presentation only (PresentationBiomeG.lua:160) | 97 |
| `PlayZagreusTauntAnim` | L | presentation only (PresentationBiomeI.lua:2545) | 68 |
| `PolecatFamiliarReaction` | L | presentation only (EventPresentation.lua:2257) | 1 |
| `PostEpiloguePresentation` | A | writes world GameState.PlayedQuestInterstitials (EventPresentation.lua:3837) | 1 |
| `PowerWordPresentation` | L | presentation only (EventPresentation.lua:2123) | 88 |
| `QueueQuestProgressUpdate` | A | writes world GameState.QuestsUpdated (QuestLogLogic.lua:738) | 27 |
| `RavenFamiliarReaction` | L | presentation only (EventPresentation.lua:2242) | 1 |
| `RecordKeeperReaction` | L | presentation only (HubPresentation.lua:5348) | 3 |
| `RelationshipAdvancedPresentation` | L | presentation only (GiftPresentation.lua:1) | 28 |
| `RemoveHermesInPerson` | A | creates loot (EventPresentation.lua:3585) | 17 |
| `ResourceGiftedInEventPresentation` | L | presentation only (EventPresentation.lua:1972) | 62 |
| `RestoreAchillesInteraction` | A | unblocks an NPC interaction (RemoveInteractBlock) (PresentationBiomeI.lua:2038) | 1 |
| `RestoreDemeterInteraction` | A | unblocks an NPC interaction (RemoveInteractBlock) (PresentationBiomeQ.lua:2798) | 1 |
| `RestoreMusicianMusic` | L | presentation only (AudioLogic.lua:260) | 1 |
| `ResumeApolloSinging` | L | presentation only (PresentationBiomeQ.lua:2733) | 15 |
| `ResumeMusicianMusic` | L | presentation only (AudioLogic.lua:296) | 3 |
| `ScyllaNewSongPresentation` | L | presentation only (PresentationBiomeG.lua:1038) | 1 |
| `SeleneExitPresentation` | exit | the NPC leaves (RoomPresentation.lua:2254) | 2 |
| `SetPathValue` | L | presentation only (UtilityLogic.lua:1184) | 1 |
| `SetupEndSceneZoom` | L | presentation only (PresentationBiomeI.lua:2093) | 2 |
| `SetupFamilyRescueCamera` | L | presentation only (PresentationBiomeI.lua:1833) | 1 |
| `SetupStoryResetObject` | L | presentation only (HubPresentation.lua:5842) | 1 |
| `ShowDreamRunMessage` | L | presentation only (DreamRunPresentation.lua:79) | 1 |
| `SkellyBackstoryPresentationEnd` | L | presentation only (HubPresentation.lua:5785) | 1 |
| `SkellyBackstoryPresentationStart` | L | presentation only (HubPresentation.lua:5770) | 1 |
| `SkellyStatueUnveil` | L | presentation only (ShrinePresentation.lua:712) | 3 |
| `SpecialInteractSirenFan` | L | presentation only (InteractPresentation.lua:277) | 1 |
| `SpellDropInteractPresentation` | L | presentation only (RoomPresentation.lua:2019) | 208 |
| `StartBossRoomMusic` | L | not a script function (engine or missing) | 619 |
| `StartChronosFakeBossMusic` | L | presentation only (RoomPresentation.lua:2547) | 2 |
| `StartChronosFakeBossPresentation` | L | presentation only (RoomPresentation.lua:2552) | 2 |
| `StartFinalBossChronos` | L | presentation only (PresentationBiomeI.lua:667) | 72 |
| `StartFinalBossRoomIntroMusic` | L | not a script function (engine or missing) | 1 |
| `StartHeraclesEncounterMusic` | L | presentation only (AudioPresentation.lua:7) | 49 |
| `StartNemesisDamageContest` | L | presentation only (EventLogic.lua:742) | 12 |
| `StartSkellyCastQuest` | L | presentation only (EventLogic.lua:726) | 1 |
| `StartSkellyHitQuest` | L | presentation only (EventLogic.lua:706) | 1 |
| `StartSkellyInventoryQuest` | L | presentation only (EventLogic.lua:738) | 1 |
| `StartSkellyKillQuest` | L | presentation only (EventLogic.lua:723) | 1 |
| `StartSkellyShadeMercQuest` | L | presentation only (EventLogic.lua:732) | 1 |
| `StartSkellySprintQuest` | L | presentation only (EventLogic.lua:729) | 1 |
| `StartZagreusBossFight` | L | presentation only (PresentationBiomeI.lua:2553) | 68 |
| `StartedEndVoiceLines` | L | presentation only (InteractLogic.lua:172) | 1 |
| `StopHadesFlashbackSpeech` | L | presentation only (FlashbackPresentation.lua:758) | 1 |
| `StopSecretMusic` | L | presentation only (AudioLogic.lua:130) | 1 |
| `SummonAthena` | A | sets up a gameplay unit (PresentationBiomeF.lua:499) | 1 |
| `SummonFamilyMembers` | L | presentation only (PresentationBiomeI.lua:1801) | 1 |
| `SummonNeoChronos` | A | sets up a gameplay unit (PresentationBiomeI.lua:2504) | 2 |
| `SummonOdysseus` | A | sets up a gameplay unit (PresentationBiomeG.lua:805) | 4 |
| `SuperGiftPointRefundPresentation` | L | presentation only (EventPresentation.lua:1946) | 6 |
| `SwapAnimations` | L | presentation only (EventPresentation.lua:3765) | 1 |
| `TavernaEndPresentation` | L | presentation only (HubPresentation.lua:1232) | 34 |
| `TavernaStartPresentation` | A | via OdysseusAtTaverna: via CheckDistanceTriggerThread: via CheckDistanceTrigger: writes world GameState.TriggerRecord (RoomLogic.lua:4556) | 29 |
| `TimePassesPresentation` | A | via CookTimeTick: writes world GameState.CookStatus (through cookStatus) (GhostAdminLogic.lua:702) | 93 |
| `TwinsEntrancePresentation` | L | presentation only (PresentationBiomeI.lua:2278) | 1 |
| `UnSummonAthena` | L | presentation only (PresentationBiomeF.lua:548) | 1 |
| `UnSummonNeoChronos` | L | presentation only (PresentationBiomeI.lua:2528) | 2 |
| `UnSummonOdysseus` | L | presentation only (PresentationBiomeG.lua:841) | 4 |
| `UnblockHubExitForNarrative` | A | changes a map obstacle state (MapState.ActiveObstacles) (HubPresentation.lua:5546) | 7 |
| `UnlockCosmeticsShop` | L | presentation only (EventPresentation.lua:3390) | 1 |
| `UnmuteSpeakerPermanent` | L | presentation only (PresentationBiomeO.lua:395) | 2 |
| `UpdateChronosFlashback` | A | destroys a pre-placed map obstacle (FlashbackPresentation.lua:446) | 1 |
| `UpdateHubMainFlashback` | A | destroys a pre-placed map obstacle (FlashbackPresentation.lua:78) | 3 |
| `WretchedBrokerReaction` | L | presentation only (HubPresentation.lua:5320) | 4 |
| `ZagreusSpearEquipPresentation` | L | presentation only (PresentationBiomeI.lua:1301) | 2 |
