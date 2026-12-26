(() => {
  "use strict";

  const HEADROOM_CEILING_DB = -0.3;
  const MIN_GAIN_DB = -36;
  const MAX_GAIN_DB = 24;
  const FADE_S = 0.012;
  const controllers = typeof WeakMap !== "undefined" ? new WeakMap() : null;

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

  function normalizeTrackHotkey(raw) {
    if (typeof raw !== "string") return "";
    const s = raw.trim().toUpperCase();
    if (s.length !== 1 || s < "A" || s > "Z" || s === "L" || s === "R") return "";
    return s;
  }

  function canUseWebAudio(audioEl, rootWin) {
    if (!audioEl) return false;
    const attrSrc = typeof audioEl.getAttribute === "function" ? audioEl.getAttribute("src") : "";
    const raw = audioEl.currentSrc || attrSrc || audioEl.src || "";
    const trimmed = typeof raw === "string" ? raw.trim() : "";
    if (!trimmed || /^(data|blob):/i.test(trimmed)) return true;

    const attrCors = typeof audioEl.getAttribute === "function" ? audioEl.getAttribute("crossorigin") : "";
    const cors = audioEl.crossOrigin || attrCors;
    const hasCors = typeof cors === "string" && cors.length > 0;

    if (rootWin && rootWin.location && typeof rootWin.location.href === "string" && typeof URL === "function") {
      try {
        const resolved = new URL(trimmed, rootWin.location.href);
        const pageOrigin = rootWin.location.origin || new URL(rootWin.location.href).origin;
        return resolved.origin === pageOrigin ? true : hasCors;
      } catch {
        return false;
      }
    }
    if (/^[a-z][a-z0-9+.-]*:/i.test(trimmed) || trimmed.startsWith("//")) {
      return hasCors;
    }
    return true;
  }

  function computeGroupGains(tracks, targetLufs, matchEnabled, options) {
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
    const maxGainDb = options && Number.isFinite(options.maxGainDb)
      ? options.maxGainDb
      : MAX_GAIN_DB;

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
    for (let i = 0; i < tracks.length; i++) {
      const db = rawDb[i];
      if (db === null) continue;
      const overMax = db - maxGainDb;
      if (overMax > groupTrimDb) groupTrimDb = overMax;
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

  function isConnectedNode(el) {
    return Boolean(el && el.isConnected !== false);
  }

  function containsNode(root, target) {
    if (!root || !target) return false;
    if (root === target) return true;
    return typeof root.contains === "function" && Boolean(root.contains(target));
  }

  function isTabsMutation(target) {
    if (!target) return false;
    if (typeof target.getAttribute === "function" && target.getAttribute("data-burin-audio-tabs") !== null) {
      return true;
    }
    if (typeof target.closest === "function" && target.closest("[data-burin-audio-tabs]")) {
      return true;
    }
    return false;
  }

  function nodeMentionsAudio(node) {
    if (!node) return false;
    if (typeof node.matches === "function" &&
        (node.matches("[data-burin-audio-deck]") || node.matches("[data-burin-audio]") || node.matches("audio"))) {
      return true;
    }
    if (typeof node.querySelector === "function" &&
        (node.querySelector("[data-burin-audio-deck]") || node.querySelector("[data-burin-audio]") || node.querySelector("audio"))) {
      return true;
    }
    if (typeof node.matches !== "function" && typeof node.querySelector !== "function") {
      return true;
    }
    return false;
  }

  function mutationTouchesAudio(records) {
    if (!Array.isArray(records) && typeof records[Symbol.iterator] !== "function") return true;
    for (const rec of records) {
      if (!rec) continue;
      if (isTabsMutation(rec.target)) continue;
      const added = rec.addedNodes || [];
      for (let i = 0; i < added.length; i++) {
        if (nodeMentionsAudio(added[i])) return true;
      }
      const removed = rec.removedNodes || [];
      for (let i = 0; i < removed.length; i++) {
        if (nodeMentionsAudio(removed[i])) return true;
      }
    }
    return false;
  }

  function initAudioDecks(doc, win) {
    const rootDoc = doc || (typeof document !== "undefined" ? document : null);
    const rootWin = win || (typeof window !== "undefined" ? window : null);
    if (!rootDoc || !rootDoc.querySelectorAll) {
      return { groups: [], sync() {}, destroy() {} };
    }

    if (controllers && controllers.has(rootDoc)) {
      const existing = controllers.get(rootDoc);
      if (rootWin && !existing.rootWin) existing.rootWin = rootWin;
      existing.sync();
      return existing.handle;
    }

    const AudioCtx = rootWin && (rootWin.AudioContext || rootWin.webkitAudioContext);
    const ObserverCtor = (rootWin && rootWin.MutationObserver) ||
      (typeof MutationObserver !== "undefined" ? MutationObserver : null);
    const nodeCache = typeof WeakMap !== "undefined" ? new WeakMap() : null;
    const groupMap = new Map();
    const groups = [];

    const controller = {
      rootWin,
      audioCtx: null,
      activeHotkeyGroup: null,
      keydownAttached: false,
      observer: null,
      syncing: false,
      groups,
      sync,
      destroy,
      handle: { groups, sync, destroy },
    };

    function ensureAudioNode(audioEl) {
      if (!AudioCtx || !nodeCache || !audioEl) return null;
      if (nodeCache.has(audioEl)) return nodeCache.get(audioEl);
      try {
        if (!controller.audioCtx) controller.audioCtx = new AudioCtx();
        const source = controller.audioCtx.createMediaElementSource(audioEl);
        const gainNode = controller.audioCtx.createGain();
        source.connect(gainNode);
        gainNode.connect(controller.audioCtx.destination);
        const entry = { ctx: controller.audioCtx, source, gainNode };
        nodeCache.set(audioEl, entry);
        return entry;
      } catch {
        return null;
      }
    }

    function clearRamp(track) {
      track.rampStartCtx = 0;
      track.rampUntilCtx = 0;
      track.rampUntilMs = 0;
    }

    function currentAutomatedGain(track, param, now) {
      if (track.rampUntilCtx > track.rampStartCtx &&
          now >= track.rampStartCtx &&
          now < track.rampUntilCtx) {
        const ratio = (now - track.rampStartCtx) / (track.rampUntilCtx - track.rampStartCtx);
        return track.rampStartVal + (track.rampEndVal - track.rampStartVal) * ratio;
      }
      if (Number.isFinite(param.value)) return param.value;
      return track.currentGain;
    }

    function isRamping(track) {
      if (track.rampUntilCtx > 0 && nodeCache && nodeCache.has(track.audio)) {
        const entry = nodeCache.get(track.audio);
        const now = entry && entry.ctx && Number.isFinite(entry.ctx.currentTime) ? entry.ctx.currentTime : 0;
        if (now < track.rampUntilCtx) return true;
        track.rampStartCtx = 0;
        track.rampUntilCtx = 0;
      }
      if (track.rampUntilMs > 0) {
        if (Date.now() < track.rampUntilMs) return true;
        track.rampUntilMs = 0;
      }
      return false;
    }

    function applyGain(track, gain, ramp, allowWebAudio, fromGain) {
      const audioEl = track.audio;
      let entry = nodeCache && nodeCache.has(audioEl) ? nodeCache.get(audioEl) : null;
      if (!entry && allowWebAudio) {
        entry = ensureAudioNode(audioEl);
        if (!entry) {
          audioEl.volume = clamp(gain, 0, 1);
          clearRamp(track);
          return false;
        }
      }
      if (entry && entry.gainNode && entry.gainNode.gain) {
        if (entry.ctx.state === "suspended" && typeof entry.ctx.resume === "function") {
          entry.ctx.resume().catch(() => {});
        }
        const param = entry.gainNode.gain;
        const hasCtxTime = Number.isFinite(entry.ctx.currentTime);
        const now = hasCtxTime ? entry.ctx.currentTime : 0;
        const canLinearRamp = ramp &&
          typeof param.setValueAtTime === "function" &&
          typeof param.linearRampToValueAtTime === "function" &&
          (typeof param.cancelScheduledValues === "function" || typeof param.cancelAndHoldAtTime === "function");
        if (canLinearRamp) {
          let startVal;
          if (Number.isFinite(fromGain)) {
            startVal = fromGain;
            if (typeof param.cancelScheduledValues === "function") param.cancelScheduledValues(now);
            param.setValueAtTime(startVal, now);
            param.linearRampToValueAtTime(gain, now + FADE_S);
          } else {
            startVal = currentAutomatedGain(track, param, now);
            const hasActiveRamp = hasCtxTime
              ? track.rampUntilCtx > now
              : track.rampUntilMs > Date.now();
            if (hasActiveRamp && typeof param.cancelAndHoldAtTime === "function") {
              param.cancelAndHoldAtTime(now);
              param.linearRampToValueAtTime(gain, now + FADE_S);
            } else {
              if (typeof param.cancelScheduledValues === "function") param.cancelScheduledValues(now);
              param.setValueAtTime(startVal, now);
              param.linearRampToValueAtTime(gain, now + FADE_S);
            }
          }
          track.rampStartVal = startVal;
          track.rampEndVal = gain;
          if (hasCtxTime) {
            track.rampStartCtx = now;
            track.rampUntilCtx = now + FADE_S;
            track.rampUntilMs = 0;
          } else {
            track.rampStartCtx = 0;
            track.rampUntilCtx = 0;
            track.rampUntilMs = Date.now() + Math.round(FADE_S * 1000) + 20;
          }
        } else {
          if (typeof param.cancelScheduledValues === "function") param.cancelScheduledValues(now);
          if (typeof param.setValueAtTime === "function") param.setValueAtTime(gain, now);
          param.value = gain;
          clearRamp(track);
        }
        audioEl.volume = 1;
        return true;
      }
      audioEl.volume = clamp(gain, 0, 1);
      clearRamp(track);
      return true;
    }

    function groupCanUseWebAudio(g) {
      return Boolean(AudioCtx) && !g.forceNative &&
        g.tracks.every((t) => canUseWebAudio(t.audio, controller.rootWin));
    }

    function bindGroup(name, spec, preserved) {
      const seenHotkeys = new Set();
      const tracks = spec.figures.map(({ fig, audio }, idx) => {
        const rawHk = normalizeTrackHotkey(fig.getAttribute("data-burin-audio-hotkey"));
        const hotkey = rawHk && !seenHotkeys.has(rawHk) ? rawHk : "";
        if (hotkey) seenHotkeys.add(hotkey);
        return {
          fig,
          audio,
          label: fig.getAttribute("data-burin-audio-label") || String(idx + 1),
          hotkey,
          lufs: parseOptionalNumber(fig.getAttribute("data-burin-audio-lufs")),
          peak: parseOptionalNumber(fig.getAttribute("data-burin-audio-peak")),
          targetLufs: parseOptionalNumber(fig.getAttribute("data-burin-audio-target")),
          selectBtn: fig.querySelector("[data-burin-audio-select]"),
          gainEl: fig.querySelector("[data-burin-audio-gain]"),
          tabBtn: null,
          pauseTimer: null,
          currentGain: 1,
          rampStartVal: 1,
          rampEndVal: 1,
          rampStartCtx: 0,
          rampUntilCtx: 0,
          rampUntilMs: 0,
        };
      });

      let initialActive = 0;
      if (preserved && preserved.activeAudio) {
        const found = tracks.findIndex((t) => t.audio === preserved.activeAudio);
        if (found >= 0) initialActive = found;
      }
      for (let i = 0; i < tracks.length; i++) {
        if (i !== initialActive && !tracks[i].audio.paused) {
          tracks[i].audio.pause();
        }
      }

      const deck = spec.deck;
      let targetLufs = deck ? parseOptionalNumber(deck.getAttribute("data-burin-audio-target")) : null;
      if (targetLufs === null) {
        for (const t of tracks) {
          if (t.targetLufs !== null) {
            targetLufs = t.targetLufs;
            break;
          }
        }
      }

      const cleanups = [];
      const g = {
        name,
        deck,
        tracks,
        activeIndex: initialActive,
        matchEnabled: preserved && preserved.matchEnabled !== undefined
          ? preserved.matchEnabled
          : (deck ? deck.getAttribute("data-burin-audio-match") !== "off" : true),
        hotkeys: deck ? deck.getAttribute("data-burin-audio-hotkeys") === "on" : false,
        targetLufs,
        forceNative: false,
        playSeq: 0,
        api: null,
        teardown,
      };

      function on(el, type, fn) {
        if (!el || typeof el.addEventListener !== "function") return;
        el.addEventListener(type, fn);
        cleanups.push(() => {
          if (typeof el.removeEventListener === "function") el.removeEventListener(type, fn);
        });
      }

      function markActiveHotkey() {
        if (g.hotkeys) controller.activeHotkeyGroup = g;
      }

      function clearPauseTimer(t) {
        if (t.pauseTimer !== null) {
          if (typeof clearTimeout === "function") clearTimeout(t.pauseTimer);
          t.pauseTimer = null;
        }
      }

      function teardown(keepAudio) {
        g.playSeq += 1;
        for (const t of g.tracks) {
          clearPauseTimer(t);
          clearRamp(t);
          if (!t.audio.paused && t.audio !== keepAudio) {
            t.audio.pause();
          }
        }
        while (cleanups.length > 0) {
          const fn = cleanups.pop();
          fn();
        }
        if (controller.activeHotkeyGroup === g) {
          controller.activeHotkeyGroup = null;
        }
      }

      const toggleBtn = deck ? deck.querySelector("[data-burin-audio-toggle]") : null;
      const restartBtn = deck ? deck.querySelector("[data-burin-audio-restart]") : null;
      const matchBtn = deck ? deck.querySelector("[data-burin-audio-match-toggle]") : null;
      const statusEl = deck ? deck.querySelector("[data-burin-audio-status]") : null;
      const tabsEl = deck ? deck.querySelector("[data-burin-audio-tabs]") : null;

      function setStatus(text) {
        if (statusEl) statusEl.textContent = text;
      }

      function refreshGains(ramp, opts) {
        const useWebAudio = groupCanUseWebAudio(g);
        const computed = computeGroupGains(
          g.tracks,
          g.targetLufs,
          g.matchEnabled,
          useWebAudio ? undefined : { maxGainDb: 0 },
        );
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
          if (i === g.activeIndex && !(opts && opts.skipActiveApply)) {
            const ok = applyGain(t, res.gain, ramp, useWebAudio);
            if (!ok && useWebAudio) {
              g.forceNative = true;
              refreshGains(ramp, opts);
              return;
            }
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
          const onActive = i === g.activeIndex;
          t.fig.setAttribute("data-burin-audio-active", onActive ? "true" : "false");
          if (t.selectBtn) t.selectBtn.setAttribute("aria-pressed", onActive ? "true" : "false");
          if (t.tabBtn) t.tabBtn.setAttribute("aria-pressed", onActive ? "true" : "false");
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
          cleanups.push(() => {
            if (typeof audioEl.removeEventListener === "function") {
              audioEl.removeEventListener("loadedmetadata", onMeta);
            }
          });
          apply();
        } else {
          apply();
        }
      }

      function startPlay(track) {
        const seq = ++g.playSeq;
        const playRes = track.audio.play();
        if (playRes && typeof playRes.catch === "function") {
          playRes.catch((err) => {
            if (seq !== g.playSeq || g.tracks[g.activeIndex] !== track) return;
            if (err && err.name === "AbortError") return;
            refreshSelection();
            if (err && err.name === "NotAllowedError") {
              setStatus("Press Play to start " + track.label);
            } else {
              setStatus("Unable to play " + track.label);
            }
          });
        }
      }

      function switchTo(index, forcePlay) {
        if (index < 0 || index >= g.tracks.length) return;
        markActiveHotkey();
        const prev = g.tracks[g.activeIndex];
        const next = g.tracks[index];
        const wasPlaying = prev && !prev.audio.paused;
        const pos = prev && Number.isFinite(prev.audio.currentTime) ? prev.audio.currentTime : 0;
        const shouldPlay = Boolean(forcePlay || wasPlaying);

        g.playSeq += 1;
        g.activeIndex = index;
        refreshGains(false, { skipActiveApply: true });
        refreshSelection();

        let useWebAudio = groupCanUseWebAudio(g);
        if (prev !== next) {
          clearPauseTimer(next);
          seekAudio(next.audio, pos);
          if (prev) {
            clearPauseTimer(prev);
            const prevOk = applyGain(prev, 0, true, useWebAudio);
            if (!prevOk && useWebAudio) {
              g.forceNative = true;
              useWebAudio = false;
              refreshGains(false, { skipActiveApply: true });
            }
            const stopPrev = () => {
              prev.pauseTimer = null;
              clearRamp(prev);
              prev.audio.pause();
            };
            if (typeof setTimeout === "function" && !prev.audio.paused) {
              prev.pauseTimer = setTimeout(stopPrev, Math.round(FADE_S * 1000) + 4);
            } else {
              stopPrev();
            }
          }
          if (shouldPlay) {
            const nextOk = isRamping(next)
              ? applyGain(next, next.currentGain, true, useWebAudio)
              : applyGain(next, next.currentGain, true, useWebAudio, 0);
            if (!nextOk && useWebAudio) {
              g.forceNative = true;
              refreshGains(false);
            }
            startPlay(next);
          } else {
            const nextOk = applyGain(next, next.currentGain, false, useWebAudio);
            if (!nextOk && useWebAudio) {
              g.forceNative = true;
              refreshGains(false);
            }
          }
        } else if (forcePlay && next.audio.paused) {
          const nextOk = applyGain(next, next.currentGain, false, useWebAudio);
          if (!nextOk && useWebAudio) {
            g.forceNative = true;
            refreshGains(false);
          }
          startPlay(next);
        } else {
          const nextOk = applyGain(next, next.currentGain, false, useWebAudio);
          if (!nextOk && useWebAudio) {
            g.forceNative = true;
            refreshGains(false);
          }
        }
        setStatus((shouldPlay ? "Playing " : "Selected ") + next.label);
        refreshSelection();
      }

      function togglePlay() {
        const active = g.tracks[g.activeIndex];
        if (!active) return;
        markActiveHotkey();
        if (active.audio.paused) {
          const useWebAudio = groupCanUseWebAudio(g);
          const ok = applyGain(active, active.currentGain, false, useWebAudio);
          if (!ok && useWebAudio) {
            g.forceNative = true;
            refreshGains(false);
          }
          startPlay(active);
          setStatus("Playing " + active.label);
        } else {
          g.playSeq += 1;
          clearPauseTimer(active);
          clearRamp(active);
          active.audio.pause();
          setStatus("Paused " + active.label);
        }
        refreshSelection();
      }

      function restartActive() {
        const active = g.tracks[g.activeIndex];
        if (!active) return;
        markActiveHotkey();
        seekAudio(active.audio, 0);
        setStatus("Restarted " + active.label);
      }

      function toggleMatch() {
        markActiveHotkey();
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
          on(btn, "click", () => switchTo(i, false));
          tabsEl.appendChild(btn);
          t.tabBtn = btn;
        }
      }

      if (deck) {
        on(deck, "pointerdown", markActiveHotkey);
        on(deck, "click", markActiveHotkey);
        on(deck, "focusin", markActiveHotkey);
      }

      for (let i = 0; i < g.tracks.length; i++) {
        const t = g.tracks[i];
        on(t.fig, "pointerdown", markActiveHotkey);
        on(t.fig, "click", markActiveHotkey);
        on(t.fig, "focusin", markActiveHotkey);
        if (t.selectBtn) {
          t.selectBtn.textContent = t.hotkey ? t.label + " [" + t.hotkey + "]" : t.label;
          on(t.selectBtn, "click", () => switchTo(i, false));
        }
        on(t.audio, "play", () => {
          markActiveHotkey();
          if (g.activeIndex !== i) {
            const prev = g.tracks[g.activeIndex];
            g.playSeq += 1;
            g.activeIndex = i;
            if (prev && prev !== t) {
              clearPauseTimer(prev);
              clearRamp(prev);
              prev.audio.pause();
            }
            refreshGains(false);
          } else if (!isRamping(t)) {
            refreshGains(false);
          }
          refreshSelection();
          setStatus("Playing " + t.label);
        });
        on(t.audio, "pause", () => {
          clearRamp(t);
          if (g.activeIndex === i) {
            g.playSeq += 1;
            refreshSelection();
            setStatus("Paused " + t.label);
          }
        });
        on(t.audio, "ended", () => {
          clearRamp(t);
          if (g.activeIndex === i) {
            refreshSelection();
            setStatus("Ended " + t.label);
          }
        });
      }

      if (toggleBtn) on(toggleBtn, "click", togglePlay);
      if (restartBtn) on(restartBtn, "click", restartActive);
      if (matchBtn) on(matchBtn, "click", toggleMatch);

      g.api = { switchTo, togglePlay, restartActive, toggleMatch };
      refreshGains(false);
      refreshSelection();
      if (!g.tracks[g.activeIndex].audio.paused) {
        setStatus("Playing " + g.tracks[g.activeIndex].label);
      } else {
        setStatus("Ready (" + g.tracks.length + " tracks)");
      }
      return g;
    }

    function resolveHotkeyGroup(target) {
      for (const g of groups) {
        if (!g.hotkeys) continue;
        if (containsNode(g.deck, target) || g.tracks.some((t) => containsNode(t.fig, target))) {
          return g;
        }
      }
      if (controller.activeHotkeyGroup &&
          controller.activeHotkeyGroup.hotkeys &&
          groups.includes(controller.activeHotkeyGroup)) {
        return controller.activeHotkeyGroup;
      }
      return groups.find((g) => g.hotkeys) || null;
    }

    function onKeydown(event) {
      if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey) return;
      if (isEditableTarget(event.target)) return;
      const hotkeyGroup = resolveHotkeyGroup(event.target);
      if (!hotkeyGroup) return;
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
      if (upper === "L") {
        event.preventDefault();
        hotkeyGroup.api.toggleMatch();
        return;
      }
      if (upper === "R") {
        event.preventDefault();
        hotkeyGroup.api.restartActive();
        return;
      }
      if (upper.length === 1 && upper >= "A" && upper <= "Z") {
        const idx = hotkeyGroup.tracks.findIndex((t) => t.hotkey === upper);
        if (idx >= 0) {
          event.preventDefault();
          hotkeyGroup.api.switchTo(idx, false);
        }
      }
    }

    function sameSpec(existing, spec) {
      if (!spec || existing.deck !== spec.deck) return false;
      if (existing.tracks.length !== spec.figures.length) return false;
      for (let i = 0; i < existing.tracks.length; i++) {
        if (existing.tracks[i].fig !== spec.figures[i].fig ||
            existing.tracks[i].audio !== spec.figures[i].audio) {
          return false;
        }
      }
      return true;
    }

    function sync() {
      if (controller.syncing) return;
      controller.syncing = true;
      try {
        const deckEls = Array.from(rootDoc.querySelectorAll("[data-burin-audio-deck][data-burin-audio-group]"));
        const figureEls = Array.from(rootDoc.querySelectorAll("[data-burin-audio][data-burin-audio-group]"));
        const desired = new Map();

        for (const fig of figureEls) {
          if (!isConnectedNode(fig)) continue;
          const groupName = fig.getAttribute("data-burin-audio-group");
          if (!groupName) continue;
          const audio = fig.querySelector("audio");
          if (!audio) continue;
          let spec = desired.get(groupName);
          if (!spec) {
            spec = { deck: null, figures: [] };
            desired.set(groupName, spec);
          }
          spec.figures.push({ fig, audio });
        }

        for (const deck of deckEls) {
          if (!isConnectedNode(deck)) continue;
          const groupName = deck.getAttribute("data-burin-audio-group");
          if (!groupName) continue;
          let spec = desired.get(groupName);
          if (!spec) {
            spec = { deck: null, figures: [] };
            desired.set(groupName, spec);
          }
          spec.deck = deck;
        }

        const preservedMap = new Map();
        for (const [name, existing] of Array.from(groupMap.entries())) {
          const spec = desired.get(name);
          if (spec && spec.figures.length > 0 && sameSpec(existing, spec)) {
            continue;
          }
          let keepAudio = null;
          if (spec && spec.figures.length > 0) {
            const activeAudio = existing.tracks[existing.activeIndex]
              ? existing.tracks[existing.activeIndex].audio
              : null;
            const survives = Boolean(activeAudio && spec.figures.some((f) => f.audio === activeAudio));
            keepAudio = survives ? activeAudio : null;
            preservedMap.set(name, {
              matchEnabled: spec.deck && spec.deck === existing.deck ? existing.matchEnabled : undefined,
              wasActiveHotkey: controller.activeHotkeyGroup === existing,
              activeAudio: keepAudio,
            });
          }
          existing.teardown(keepAudio);
          groupMap.delete(name);
        }

        for (const [name, spec] of desired.entries()) {
          if (spec.figures.length === 0 || groupMap.has(name)) continue;
          const preserved = preservedMap.get(name) || null;
          const bound = bindGroup(name, spec, preserved);
          groupMap.set(name, bound);
          if (preserved && preserved.wasActiveHotkey && bound.hotkeys) {
            controller.activeHotkeyGroup = bound;
          }
        }

        groups.length = 0;
        for (const g of groupMap.values()) groups.push(g);

        if (controller.activeHotkeyGroup &&
            (!controller.activeHotkeyGroup.hotkeys || !groups.includes(controller.activeHotkeyGroup))) {
          controller.activeHotkeyGroup = null;
        }

        const needsKeydown = groups.some((g) => g.hotkeys);
        if (needsKeydown && !controller.keydownAttached && typeof rootDoc.addEventListener === "function") {
          rootDoc.addEventListener("keydown", onKeydown);
          controller.keydownAttached = true;
        } else if (!needsKeydown && controller.keydownAttached && typeof rootDoc.removeEventListener === "function") {
          rootDoc.removeEventListener("keydown", onKeydown);
          controller.keydownAttached = false;
        }
      } finally {
        controller.syncing = false;
      }
    }

    function destroy() {
      if (controller.observer && typeof controller.observer.disconnect === "function") {
        controller.observer.disconnect();
        controller.observer = null;
      }
      for (const existing of Array.from(groupMap.values())) {
        existing.teardown(null);
      }
      groupMap.clear();
      groups.length = 0;
      controller.activeHotkeyGroup = null;
      if (controller.keydownAttached && typeof rootDoc.removeEventListener === "function") {
        rootDoc.removeEventListener("keydown", onKeydown);
        controller.keydownAttached = false;
      }
      if (controllers) controllers.delete(rootDoc);
    }

    if (ObserverCtor) {
      const target = rootDoc.documentElement || rootDoc.body || rootDoc;
      if (target) {
        controller.observer = new ObserverCtor((records) => {
          if (controller.syncing) return;
          if (mutationTouchesAudio(records)) sync();
        });
        if (typeof controller.observer.observe === "function") {
          controller.observer.observe(target, { childList: true, subtree: true });
        }
      }
    }

    if (controllers) controllers.set(rootDoc, controller);
    sync();
    return controller.handle;
  }

  if (typeof globalThis !== "undefined" && typeof globalThis.__burinAudioTestHook === "function") {
    globalThis.__burinAudioTestHook({
      computeGroupGains,
      initAudioDecks,
      formatDb,
      canUseWebAudio,
      normalizeTrackHotkey,
    });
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
