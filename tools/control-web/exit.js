"use strict";

// Exit vote panel (D039): the same backend as h2t.ps1 exit start|confirm|cancel|status (D024).
const exitPanel = document.getElementById("exitPanel");
const exitStatus = document.getElementById("exitStatus");

exitPanel?.addEventListener("click", async (event) => {
  const button = event.target.closest("button[data-op]");
  if (!button) return;
  const op = button.dataset.op;
  const params = new URLSearchParams({ op });
  if (op !== "status") params.set("seat", document.getElementById("exitSeat").value);
  const door = document.getElementById("exitDoor").value.trim();
  if (op === "start" && door) params.set("door", door);
  exitStatus.hidden = false;
  exitStatus.textContent = `${op} …`;
  try {
    const response = await fetch(`/api/exit?${params}`, { method: "POST" });
    const text = await response.text();
    try { exitStatus.textContent = JSON.stringify(JSON.parse(text), null, 2); } catch { exitStatus.textContent = text; }
  } catch (error) {
    exitStatus.textContent = String(error);
  }
});
