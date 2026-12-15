// Shared router leg state presentation for Overview and Routes.

import { el } from "./dom";
import type { RouteLeg } from "./types";

export type StateKey = "ok" | "cooling" | "quota" | "unknown" | "skipped";

export function stateKey(leg: RouteLeg): StateKey {
  if (leg.state === "ok") return "ok";
  if (leg.state === "unknown") return "unknown";
  if (leg.state === "skipped") return "skipped";
  return leg.last_failure_class === "quota_429" ? "quota" : "cooling";
}

export function stateGlyph(leg: RouteLeg): string {
  const key = stateKey(leg);
  if (key === "ok") return "\u25CF";
  if (key === "quota") return "\u2298";
  if (key === "cooling") return "\u25D0";
  if (key === "skipped") return "\u25CB";
  return "?";
}

export function stateWord(leg: RouteLeg, nowMs: number): string {
  const key = stateKey(leg);
  if (key === "ok") return "ok";
  if (key === "unknown") return "unknown";
  if (key === "skipped") return "skipped";
  if (key === "quota") {
    const left = Math.max(0, Math.round((Date.parse(leg.cooling_until || "") - nowMs) / 60000));
    return "quota, " + (left > 0 ? left + "m left" : "ending");
  }
  return "cooling";
}

export function stateNode(leg: RouteLeg, nowMs: number): HTMLElement {
  const key = stateKey(leg);
  const span = el("span", "state " + key);
  span.appendChild(el("span", "dot"));
  span.appendChild(document.createTextNode(stateGlyph(leg) + " " + stateWord(leg, nowMs)));
  span.title = "state " + key;
  return span;
}
