"use strict";

const profileForm = document.getElementById("profileForm");
const profileStatus = document.getElementById("profileStatus");

function renderProfile(result) {
  const lines = [
    `${result.privateProfile} · authority=${result.authority}${result.listener ? ` · ${result.listener}` : ""}`,
    `checkpoint=${result.checkpoint ?? "—"} · ${result.checkpointState}`,
  ];
  if (result.endpoint) lines.push(`TCP ${result.endpoint}`);
  if (result.reason) lines.push(result.reason);
  if (result.warning) lines.push(result.warning);
  for (const player of result.roster ?? []) {
    const role = player.primary ? " 原版英雄" : "";
    const connection = player.connected == null ? "状态未知" : player.connected ? "在线" : "离线";
    lines.push(`席位 ${player.seat} · ${player.name}${role} · ${connection}`);
  }
  if (result.progress?.length) lines.push("", "已提交进度", ...result.progress);
  if (result.current?.length) lines.push("", "当前游戏状态", ...result.current);
  return lines.join("\n");
}

profileForm.addEventListener("submit", async (event) => {
  event.preventDefault();
  const action = event.submitter?.value ?? "status";
  const fields = new FormData(profileForm);
  const query = new URLSearchParams({ name: fields.get("profile") });
  if (action !== "status") query.set("action", action);
  if (action === "create") {
    for (const seat of ["seat1", "seat2", "seat3", "seat4"]) query.set(seat, fields.get(seat));
  }
  const route = action === "status" ? "/api/profile" : "/api/profile/action";
  const buttons = [...profileForm.querySelectorAll("button")];
  buttons.forEach((button) => { button.disabled = true; });
  profileStatus.hidden = false;
  profileStatus.textContent = "正在读取私有进度档…";
  try {
    const response = await fetch(`${route}?${query}`, { method: action === "status" ? "GET" : "POST" });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error ?? "请求失败");
    profileStatus.textContent = renderProfile(result);
  } catch (error) {
    profileStatus.textContent = error.message;
  } finally {
    buttons.forEach((button) => { button.disabled = false; });
  }
});
