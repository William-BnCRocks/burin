(() => {
  "use strict";

  const HEADROOM_CEILING_DB = -0.3;
  const MIN_GAIN_DB = -36;
  const MAX_GAIN_DB = 24;
  const FADE_S = 0.012;

  function clamp(v, lo, hi) {
    return Math.min(hi, Math.max(lo, v));
  }

  function parseOptionalNumber(raw) {
    if (raw == null || raw === "") return null;
    const n = Number(raw);
    return Number.isFinite(n) ? n : null;
  }

  function formatDb(db) {
    const rounded = Math.round(db * 10) / 10;
    const sign = rounded >= 0 ? "+" : "";
    return sign + rounded.toFixed(1) + " dB";
  }

  function computeGroupGains(tracks, targetLufs, matchEnabled) {
    if (!Array.isArray(tracks) || tracks.length === 0) return [];
    if (!matchEnabled) {
      return tracks.map(() => ({ db: 0, gain: 1, matched: false }));
    }
    const finiteLufs = tracks
      .map((t) => (t && Number.isFinite(t.lufs) ? t.lufs : null))
      .filter((v) => v !== null);
    if (finiteLufs.length === 0) {
      return tracks.map(() => ({ db: 0, gain: 1, matched: false }));
    }
    const refLufs = Number.isFinite(targetLufs)
      ? targetLufs
      : Math.min.apply(null, finiteLufs);

    const rawDb = tracks.map((t) => {
      if (!t || !Number.isFinite(t.lufs)) return null;
      return clamp(refLufs - t.lufs, MIN_GAIN_DB, MAX_GAIN_DB);
    });

    let groupTrimDb = 0;
    for (let i = 0; i < tracks.length; i++) {
      const db = rawDb[i];
      const peak = tracks[i] && Number.isFinite(tracks[i].peak) ? tracks[i].peak : null;
      if (db === null || peak === null) continue;
      const excess = peak + db - HEADROOM_CEILING_DB;
      if (excess > groupTrimDb) groupTrimDb = excess;
    }

    return rawDb.map((db) => {
      if (db === null) return { db: 0, gain: 1, matched: false };
      const appliedDb = db - groupTrimDb;
      return { db: appliedDb, gain: Math.pow(10, appliedDb / 20), matched: true };
    });
  }

  function isEditableTarget(el) {
    if (!el) return false;
    const tag = (el.tagName || "").toUpperCase();
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true;
    if (el.isContentEditable) return true;
    if (typeof el.closest === "function") {
      return Boolean(el.closest("input, textarea, select, [contenteditable]"));
    }
    return false;
  }

  function isInteractiveTarget(el) {
    if (!el) return false;
    const tag = (el.tagName || "").toUpperCase();
    if (tag === "BUTTON" || tag === "A") return true;
    if (typeof el.closest === "function") {
      return Boolean(el.closest("button, a"));
    }
    return false;
  }

  function initAudioDecks(doc, win) {
    const rootDoc = doc || (typeof document !== "undefined" ? document : null);
    const rootWin = win || (typeof window !== "undefined" ? window : null);
    if (!rootDoc || !rootDoc.querySelectorAll) return { groups: [] };

    const AudioCtx = rootWin && (rootWin.AudioContext || rootWin.webkitAudioContext);
    let audioCtx = null;
    const nodeCache = typeof WeakMap !== "undefined" ? new WeakMap() : null;

    function ensureAudioNode(audioEl) {
      if (!AudioCtx || !nodeCache || !audioEl) return null;
      if (nodeCache.has(audioEl)) return nodeCache.get(audioEl);
      try {
        if (!audioCtx) audioCtx = new AudioCtx();
        const source = audioCtx.createMediaElementSource(audioEl);
        const gainNode = audioCtx.createGain();
        source.connect(gainNode);
        gainNode.connect(audioCtx.destination);
        const entry = { ctx: audioCtx, source, gainNode };
        nodeCache.set(audioEl, entry);
        return entry;
      } catch {
        return null;
      }
    }

    function applyGain(track, gain, ramp) {
      const audioEl = track.audio;
      const entry = ensureAudioNode(audioEl);
      if (entry && entry.gainNode && entry.gainNode.gain) {
        if (entry.ctx.state === "suspended" && typeof entry.ctx.resume === "function") {
          entry.ctx.resume().catch(() => {});
        }
        const param = entry.gainNode.gain;
        const now = Number.isFinite(entry.ctx.currentTime) ? entry.ctx.currentTime : 0;
        if (ramp && typeof param.cancelScheduledValues === "function" &&
            typeof param.setValueAtTime === "function" &&
            typeof param.linearRampToValueAtTime === "function") {
          param.cancelScheduledValues(now);
          param.setValueAtTime(param.value, now);
          param.linearRampToValueAtTime(gain, now + FADE_S);
        } else if (typeof param.setValueAtTime === "function") {
          param.setValueAtTime(gain, now);
        } else {
          param.value = gain;
        }
        audioEl.volume = 1;
      } else {
        audioEl.volume = clamp(gain, 0, 1);
      }
    }

    const deckEls = Array.from(rootDoc.querySelectorAll("[data-burin-audio-deck][data-burin-audio-group]"));
    const figureEls = Array.from(rootDoc.querySelectorAll("[data-burin-audio][data-burin-audio-group]"));
    const groupMap = new Map();

    for (const fig of figureEls) {
      const groupName = fig.getAttribute("data-burin-audio-group");
      if (!groupName) continue;
      const audioEl = fig.querySelector("audio");
      if (!audioEl) continue;
      let g = groupMap.get(groupName);
      if (!g) {
        g = { name: groupName, deck: null, tracks: [], activeIndex: 0, matchEnabled: true, hotkeys: false, targetLufs: null };
        groupMap.set(groupName, g);
      }
      g.tracks.push({
        fig,
        audio: audioEl,
        label: fig.getAttribute("data-burin-audio-label") || String(g.tracks.length + 1),
        hotkey: (fig.getAttribute("data-burin-audio-hotkey") || "").toUpperCase(),
        lufs: parseOptionalNumber(fig.getAttribute("data-burin-audio-lufs")),
        peak: parseOptionalNumber(fig.getAttribute("data-burin-audio-peak")),
        targetLufs: parseOptionalNumber(fig.getAttribute("data-burin-audio-target")),
        selectBtn: fig.querySelector("[data-burin-audio-select]"),
        gainEl: fig.querySelector("[data-burin-audio-gain]"),
        tabBtn: null,
        pauseTimer: null,
        currentGain: 1,
      });
    }

    for (const deck of deckEls) {
      const groupName = deck.getAttribute("data-burin-audio-group");
      if (!groupName) continue;
      let g = groupMap.get(groupName);
      if (!g) {
        g = { name: groupName, deck: null, tracks: [], activeIndex: 0, matchEnabled: true, hotkeys: false, targetLufs: null };
        groupMap.set(groupName, g);
      }
      g.deck = deck;
      g.matchEnabled = deck.getAttribute("data-burin-audio-match") !== "off";
      g.hotkeys = deck.getAttribute("data-burin-audio-hotkeys") === "on";
      g.targetLufs = parseOptionalNumber(deck.getAttribute("data-burin-audio-target"));
    }

    const groups = [];
    for (const g of groupMap.values()) {
      if (g.tracks.length === 0) continue;
      if (g.targetLufs === null) {
        for (const t of g.tracks) {
          if (t.targetLufs !== null) {
            g.targetLufs = t.targetLufs;
            break;
          }
        }
      }

      const toggleBtn = g.deck ? g.deck.querySelector("[data-burin-audio-toggle]") : null;
      const restartBtn = g.deck ? g.deck.querySelector("[data-burin-audio-restart]") : null;
      const matchBtn = g.deck ? g.deck.querySelector("[data-burin-audio-match-toggle]") : null;
      const statusEl = g.deck ? g.deck.querySelector("[data-burin-audio-status]") : null;
      const tabsEl = g.deck ? g.deck.querySelector("[data-burin-audio-tabs]") : null;

      function setStatus(text) {
        if (statusEl) statusEl.textContent = text;
      }

      function refreshGains(ramp) {
        const computed = computeGroupGains(g.tracks, g.targetLufs, g.matchEnabled);
        for (let i = 0; i < g.tracks.length; i++) {
          const t = g.tracks[i];
          const res = computed[i];
          t.currentGain = res.gain;
          if (t.gainEl) {
            if (!g.matchEnabled) {
              t.gainEl.textContent = "Bypass";
            } else if (res.matched) {
              t.gainEl.textContent = formatDb(res.db);
            } else {
              t.gainEl.textContent = "Unmatched";
            }
          }
          if (i === g.activeIndex) {
            applyGain(t, res.gain, ramp);
          }
        }
        if (matchBtn) {
          matchBtn.setAttribute("aria-pressed", g.matchEnabled ? "true" : "false");
          matchBtn.textContent = g.matchEnabled ? "LUFS Match: ON" : "LUFS Match: OFF";
        }
      }

      function refreshSelection() {
        const active = g.tracks[g.activeIndex];
        for (let i = 0; i < g.tracks.length; i++) {
          const t = g.tracks[i];
          const on = i === g.activeIndex;
          t.fig.setAttribute("data-burin-audio-active", on ? "true" : "false");
          if (t.selectBtn) t.selectBtn.setAttribute("aria-pressed", on ? "true" : "false");
          if (t.tabBtn) t.tabBtn.setAttribute("aria-pressed", on ? "true" : "false");
        }
        if (toggleBtn && active) {
          const playing = !active.audio.paused;
          toggleBtn.setAttribute("aria-pressed", playing ? "true" : "false");
          toggleBtn.textContent = playing ? "Pause" : "Play";
        }
      }

      function seekAudio(audioEl, targetTime) {
        if (!Number.isFinite(targetTime) || targetTime < 0) return;
        const dur = audioEl.duration;
        const apply = () => {
          const bounded = Number.isFinite(audioEl.duration) && audioEl.duration > 0
            ? clamp(targetTime, 0, audioEl.duration)
            : targetTime;
          try {
            audioEl.currentTime = bounded;
          } catch {}
        };
        if (Number.isFinite(dur) && dur > 0) {
          apply();
        } else if (typeof audioEl.addEventListener === "function") {
          const onMeta = () => {
            if (typeof audioEl.removeEventListener === "function") {
              audioEl.removeEventListener("loadedmetadata", onMeta);
            }
            apply();
          };
          audioEl.addEventListener("loadedmetadata", onMeta);
          apply();
        } else {
          apply();
        }
      }

      function clearPauseTimer(t) {
        if (t.pauseTimer !== null) {
          if (typeof clearTimeout === "function") clearTimeout(t.pauseTimer);
          t.pauseTimer = null;
        }
      }

      function switchTo(index, forcePlay) {
        if (index < 0 || index >= g.tracks.length) return;
        const prev = g.tracks[g.activeIndex];
        const next = g.tracks[index];
        const wasPlaying = prev && !prev.audio.paused;
        const pos = prev && Number.isFinite(prev.audio.currentTime) ? prev.audio.currentTime : 0;
        const shouldPlay = Boolean(forcePlay || wasPlaying);

        g.activeIndex = index;
        refreshGains(false);
        refreshSelection();

        if (prev !== next) {
          clearPauseTimer(next);
          seekAudio(next.audio, pos);
          if (prev) {
            clearPauseTimer(prev);
            applyGain(prev, 0, true);
            const stopPrev = () => {
              prev.pauseTimer = null;
              prev.audio.pause();
            };
            if (typeof setTimeout === "function" && !prev.audio.paused) {
              prev.pauseTimer = setTimeout(stopPrev, Math.round(FADE_S * 1000) + 4);
            } else {
              stopPrev();
            }
          }
          if (shouldPlay) {
            applyGain(next, 0, false);
            const playRes = next.audio.play();
            applyGain(next, next.currentGain, true);
            if (playRes && typeof playRes.catch === "function") {
              playRes.catch(() => {
                refreshSelection();
                setStatus("Press Play to start " + next.label);
              });
            }
          }
        } else if (forcePlay && next.audio.paused) {
          applyGain(next, next.currentGain, false);
          const playRes = next.audio.play();
          if (playRes && typeof playRes.catch === "function") {
            playRes.catch(() => {
              refreshSelection();
              setStatus("Press Play to start " + next.label);
            });
          }
        }
        setStatus((shouldPlay ? "Playing " : "Selected ") + next.label);
        refreshSelection();
      }

      function togglePlay() {
        const active = g.tracks[g.activeIndex];
        if (!active) return;
        if (active.audio.paused) {
          applyGain(active, active.currentGain, false);
          const playRes = active.audio.play();
          if (playRes && typeof playRes.catch === "function") {
            playRes.catch(() => {
              refreshSelection();
              setStatus("Press Play to start " + active.label);
            });
          }
          setStatus("Playing " + active.label);
        } else {
          active.audio.pause();
          setStatus("Paused " + active.label);
        }
        refreshSelection();
      }

      function restartActive() {
        const active = g.tracks[g.activeIndex];
        if (!active) return;
        seekAudio(active.audio, 0);
        setStatus("Restarted " + active.label);
      }

      function toggleMatch() {
        g.matchEnabled = !g.matchEnabled;
        refreshGains(true);
        setStatus(g.matchEnabled ? "LUFS match enabled" : "LUFS match bypassed");
      }

      if (tabsEl && typeof rootDoc.createElement === "function") {
        while (tabsEl.firstChild) tabsEl.removeChild(tabsEl.firstChild);
        for (let i = 0; i < g.tracks.length; i++) {
          const t = g.tracks[i];
          const btn = rootDoc.createElement("button");
          btn.type = "button";
          btn.setAttribute("data-burin-audio-tab", String(i));
          btn.setAttribute("aria-pressed", i === g.activeIndex ? "true" : "false");
          btn.textContent = t.hotkey ? t.label + " [" + t.hotkey + "]" : t.label;
          btn.addEventListener("click", () => switchTo(i, false));
          tabsEl.appendChild(btn);
          t.tabBtn = btn;
        }
      }

      for (let i = 0; i < g.tracks.length; i++) {
        const t = g.tracks[i];
        if (t.selectBtn) {
          t.selectBtn.addEventListener("click", () => switchTo(i, false));
        }
        if (typeof t.audio.addEventListener === "function") {
          t.audio.addEventListener("play", () => {
            if (g.activeIndex !== i) {
              const prev = g.tracks[g.activeIndex];
              g.activeIndex = i;
              if (prev && prev !== t) {
                clearPauseTimer(prev);
                prev.audio.pause();
              }
            }
            refreshGains(false);
            refreshSelection();
            setStatus("Playing " + t.label);
          });
          t.audio.addEventListener("pause", () => {
            if (g.activeIndex === i) refreshSelection();
          });
          t.audio.addEventListener("ended", () => {
            if (g.activeIndex === i) {
              refreshSelection();
              setStatus("Ended " + t.label);
            }
          });
        }
      }

      if (toggleBtn) toggleBtn.addEventListener("click", togglePlay);
      if (restartBtn) restartBtn.addEventListener("click", restartActive);
      if (matchBtn) matchBtn.addEventListener("click", toggleMatch);

      g.api = { switchTo, togglePlay, restartActive, toggleMatch };
      refreshGains(false);
      refreshSelection();
      setStatus("Ready (" + g.tracks.length + " tracks)");
      groups.push(g);
    }

    const hotkeyGroup = groups.find((g) => g.hotkeys);
    if (hotkeyGroup && typeof rootDoc.addEventListener === "function") {
      rootDoc.addEventListener("keydown", (event) => {
        if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey) return;
        if (isEditableTarget(event.target)) return;
        const key = event.key;
        if (typeof key !== "string" || key.length === 0) return;
        if (key === " ") {
          if (isInteractiveTarget(event.target)) return;
          event.preventDefault();
          hotkeyGroup.api.togglePlay();
          return;
        }
        const upper = key.toUpperCase();
        if (upper.length === 1 && upper >= "1" && upper <= "9") {
          const idx = Number(upper) - 1;
          if (idx < hotkeyGroup.tracks.length) {
            event.preventDefault();
            hotkeyGroup.api.switchTo(idx, false);
            return;
          }
        }
        if (upper.length === 1) {
          const idx = hotkeyGroup.tracks.findIndex((t) => t.hotkey === upper);
          if (idx >= 0) {
            event.preventDefault();
            hotkeyGroup.api.switchTo(idx, false);
            return;
          }
        }
        if (upper === "L") {
          event.preventDefault();
          hotkeyGroup.api.toggleMatch();
        } else if (upper === "R") {
          event.preventDefault();
          hotkeyGroup.api.restartActive();
        }
      });
    }

    return { groups };
  }

  if (typeof globalThis !== "undefined" && typeof globalThis.__burinAudioTestHook === "function") {
    globalThis.__burinAudioTestHook({ computeGroupGains, initAudioDecks, formatDb });
    return;
  }

  if (typeof document !== "undefined") {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", () => initAudioDecks(document, window), { once: true });
    } else {
      initAudioDecks(document, window);
    }
  }
})();
