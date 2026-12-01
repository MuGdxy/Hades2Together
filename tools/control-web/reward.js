"use strict";

// Reward panel: the same backend as h2t.ps1 reward list|take|choose (D037/D024).
const rewardPanel = document.getElementById("rewardPanel");
const rewardStatus = document.getElementById("rewardStatus");

rewardPanel?.addEventListener("click", async (event) => {
  const button = event.target.closest("button[data-op]");
  if (!button) return;
  const op = button.dataset.op;
  const params = new URLSearchParams({ op, seat: document.getElementById("rewardSeat").value });
  const arg = document.getElementById("rewardArg").value.trim();
  if (op !== "list") params.set("arg", arg);
  rewardStatus.hidden = false;
  rewardStatus.textContent = `${op} …`;
  try {
    const response = await fetch(`/api/reward?${params}`, { method: "POST" });
    rewardStatus.textContent = await response.text();
  } catch (error) {
    rewardStatus.textContent = String(error);
  }
});
