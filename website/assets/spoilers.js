const consentKey = "h2t-story-media-spoilers";

export function hasSpoilerConsent() {
  try {
    return sessionStorage.getItem(consentKey) === "accepted";
  } catch {
    return false;
  }
}

export function acceptSpoilers() {
  try {
    sessionStorage.setItem(consentKey, "accepted");
  } catch {
    // A visitor with disabled storage can still approve the gallery on its own page.
  }
}

export function clearSpoilerConsent() {
  try {
    sessionStorage.removeItem(consentKey);
  } catch {
    // Storage is optional for the confirmation dialog.
  }
}
